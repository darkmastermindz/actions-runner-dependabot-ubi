#!/usr/bin/env bash
# Exercises the Docker Engine API calls that dependabot-action makes against whatever
# answers on $SOCK (here: rootless podman's compatibility API) and prints PASS/FAIL per call.
#
# Mirrors, in order: network create (internal + external), network list by name filter,
# image inspect (missing -> 404), image pull, container create (8 GiB memory limit, network
# mode), network connect, putArchive, start, inspect (network IP), exec, getArchive,
# egress from the external network, and cleanup.
set -uo pipefail

SOCK="${SOCK:-/var/run/docker.sock}"
IMG="${TEST_IMAGE:-registry.access.redhat.com/ubi9/ubi-micro:latest}"
MEM=8589934592                      # dependabot-action sets HostConfig.Memory to 8 GiB
SUF="$$"
INT="dbtest-int-${SUF}"
EXT="dbtest-ext-${SUF}"
CTR="dbtest-ctr-${SUF}"
EGRESS_HOST="${EGRESS_HOST:-registry.access.redhat.com}"
WORK="$(mktemp -d)"
trap 'rm -rf "${WORK}"' EXIT

fail=0
results=()
CODE=""
BODY=""

record() { # name ok(1|0) [detail]
  if [[ "$2" == 1 ]]; then
    results+=("PASS  $1")
  else
    results+=("FAIL  $1  -- ${3:-}")
    fail=1
  fi
}

api() { # method path [json-body]  -> CODE, BODY
  local out
  if [[ -n "${3:-}" ]]; then
    out="$(curl -sS -m 300 --unix-socket "${SOCK}" -X "$1" -H 'Content-Type: application/json' \
      -d "$3" -w $'\n%{http_code}' "http://d$2" 2>&1)"
  else
    out="$(curl -sS -m 300 --unix-socket "${SOCK}" -X "$1" -w $'\n%{http_code}' "http://d$2" 2>&1)"
  fi
  CODE="${out##*$'\n'}"
  BODY="${out%$'\n'*}"
}

expect_code() { # name regex
  if [[ "${CODE}" =~ $2 ]]; then
    record "$1" 1
  else
    record "$1" 0 "HTTP ${CODE}: ${BODY:0:300}"
  fi
}

exec_in() { # json-array-of-cmd [user]  -> EXEC_OUT, EXEC_RC
  local body eid
  body="$(jq -nc --argjson c "$1" --arg u "${2:-root}" \
    '{Cmd:$c,User:$u,AttachStdout:true,AttachStderr:true}')"
  api POST "/containers/${CID}/exec" "${body}"
  eid="$(jq -r '.Id // empty' <<<"${BODY}")"
  if [[ -z "${eid}" ]]; then
    EXEC_OUT="exec create failed: HTTP ${CODE} ${BODY:0:200}"
    EXEC_RC=255
    return
  fi
  EXEC_OUT="$(curl -sS -m 120 --unix-socket "${SOCK}" -X POST -H 'Content-Type: application/json' \
    -d '{"Detach":false,"Tty":false}' "http://d/exec/${eid}/start" 2>&1 | tr -cd '[:print:]\n')"
  api GET "/exec/${eid}/json"
  EXEC_RC="$(jq -r '.ExitCode // 255' <<<"${BODY}")"
}

echo "== API compatibility test against ${SOCK} using ${IMG} =="

# 1. Daemon answers.
api GET /_ping
expect_code "ping" '^200$'
api GET /version
echo "server: $(jq -rc '[.Platform.Name // .Components[0].Name, .Version, .ApiVersion]' <<<"${BODY}" 2>/dev/null)"

# 2. Networks: one internal, one external (proxy.ts ensureNetwork).
api POST /networks/create "$(jq -nc --arg n "${INT}" '{Name:$n,Internal:true}')"
expect_code "network create (internal)" '^(200|201)$'
api POST /networks/create "$(jq -nc --arg n "${EXT}" '{Name:$n,Internal:false}')"
expect_code "network create (external)" '^(200|201)$'
api GET "/networks/${INT}"
if [[ "$(jq -r '.Internal' <<<"${BODY}" 2>/dev/null)" == "true" ]]; then
  record "internal flag honored" 1
else
  record "internal flag honored" 0 "inspect said: $(jq -rc '.Internal' <<<"${BODY}" 2>/dev/null)"
fi

# 3. List by name filter must return exactly the one network (proxy.ts takes networks[0]).
filters="$(jq -rn --arg n "${INT}" '{name:[$n]}|@json|@uri')"
api GET "/networks?filters=${filters}"
if jq -e --arg n "${INT}" 'length==1 and .[0].Name==$n' <<<"${BODY}" >/dev/null 2>&1; then
  record "network list name filter" 1
else
  record "network list name filter" 0 "got $(jq -rc '[.[].Name]' <<<"${BODY}" 2>/dev/null)"
fi

# 4. Missing image must be a 404 (image-service.ts then falls through to a pull).
api GET "/images/ghcr.io/dbtest/none:0/json"
expect_code "image inspect missing -> 404" '^404$'
echo "missing-image message: $(jq -r '.message // empty' <<<"${BODY}" 2>/dev/null)"

# 5. Pull, then inspect.
name_part="${IMG%:*}"
tag_part="${IMG##*:}"
api POST "/images/create?fromImage=${name_part}&tag=${tag_part}"
expect_code "image pull" '^200$'
api GET "/images/${IMG}/json"
expect_code "image inspect after pull" '^200$'

# 6. Container create with the same options as updater-builder.ts.
body="$(jq -nc --arg i "${IMG}" --arg n "${INT}" --argjson m "${MEM}" \
  '{Image:$i,Cmd:["/bin/sh"],Tty:true,AttachStdout:true,AttachStderr:true,HostConfig:{Memory:$m,NetworkMode:$n}}')"
api POST "/containers/create?name=${CTR}" "${body}"
expect_code "container create (8 GiB memory limit, internal network)" '^201$'
CID="$(jq -r '.Id // empty' <<<"${BODY}")"
if [[ -z "${CID}" ]]; then
  echo "no container id; skipping the remaining container steps"
  printf '%s\n' "${results[@]}"
  exit 1
fi

# 7. Connect the container to the external network (proxy.ts externalNetwork.connect).
api POST "/networks/${EXT}/connect" "$(jq -nc --arg c "${CID}" '{Container:$c}')"
expect_code "network connect" '^200$'

# 8. putArchive before start (container-service.ts storeInput).
echo '{"job":"test"}' > "${WORK}/job.json"
tar -C "${WORK}" -cf "${WORK}/in.tar" job.json
code="$(curl -sS -m 60 --unix-socket "${SOCK}" -X PUT -H 'Content-Type: application/x-tar' \
  --data-binary @"${WORK}/in.tar" -o "${WORK}/put.out" -w '%{http_code}' \
  "http://d/containers/${CID}/archive?path=/tmp")"
CODE="${code}"; BODY="$(head -c 300 "${WORK}/put.out")"
expect_code "putArchive" '^200$'

# 9. Start. A cgroup problem with the memory limit shows up here.
api POST "/containers/${CID}/start"
expect_code "container start" '^(204|304)$'

# 10. Inspect: running, and an IP on the internal network (proxy.ts url()).
api GET "/containers/${CID}/json"
running="$(jq -r '.State.Running' <<<"${BODY}" 2>/dev/null)"
ip="$(jq -r --arg n "${INT}" '.NetworkSettings.Networks[$n].IPAddress // ""' <<<"${BODY}" 2>/dev/null)"
echo "reported HostConfig.Memory: $(jq -r '.HostConfig.Memory' <<<"${BODY}" 2>/dev/null)"
[[ "${running}" == "true" ]] && record "container running" 1 || record "container running" 0 "State.Running=${running}"
[[ -n "${ip}" ]] && record "internal network IP reported" 1 || record "internal network IP reported" 0 "empty"

# 11. exec as root and read the exit code (container-service.ts execCommand).
exec_in '["/bin/sh","-c","echo hello-from-exec; test -f /tmp/job.json"]'
if [[ "${EXEC_RC}" == "0" && "${EXEC_OUT}" == *hello-from-exec* ]]; then
  record "exec + putArchive file visible" 1
else
  record "exec + putArchive file visible" 0 "rc=${EXEC_RC} out=${EXEC_OUT:0:200}"
fi

# 12. getArchive (extractJobSummary).
code="$(curl -sS -m 60 --unix-socket "${SOCK}" -o "${WORK}/out.tar" -w '%{http_code}' \
  "http://d/containers/${CID}/archive?path=/tmp/job.json")"
if [[ "${code}" == "200" ]] && tar -tf "${WORK}/out.tar" 2>/dev/null | grep -q job.json; then
  record "getArchive" 1
else
  record "getArchive" 0 "HTTP ${code}"
fi

# 13. Outbound from the external network. Needs working rootless networking (tun device).
exec_in "$(jq -nc --arg h "${EGRESS_HOST}" '["/bin/bash","-c",("exec 3<>/dev/tcp/"+$h+"/443")]')"
if [[ "${EXEC_RC}" == "0" ]]; then
  record "egress to ${EGRESS_HOST}:443 from external network" 1
else
  record "egress to ${EGRESS_HOST}:443 from external network" 0 "rc=${EXEC_RC} ${EXEC_OUT:0:200}"
fi

# 14. Cleanup, in the order dependabot-action shuts down.
api POST "/containers/${CID}/stop?t=2"
api DELETE "/containers/${CID}?force=true&v=true"
expect_code "container remove" '^(204|200)$'
api DELETE "/networks/${EXT}"
expect_code "network remove (external)" '^(204|200)$'
api DELETE "/networks/${INT}"
expect_code "network remove (internal)" '^(204|200)$'

echo
echo "== results =="
printf '%s\n' "${results[@]}"
exit "${fail}"
