#!/usr/bin/env bash
# Copy the Dependabot proxy and updater images into the local containers-storage with skopeo,
# so jobs do not pull from ghcr.io at run time (limited-internet setups).
#
# Usage: preload-images.sh /etc/dependabot/images.txt
# File format: one image reference per line, ideally pinned by digest. Blank lines and
# lines starting with # are ignored. Set REGISTRY_AUTH_FILE if the registry needs credentials.
set -euo pipefail

list="${1:-/etc/dependabot/images.txt}"
if [[ ! -r "${list}" ]]; then
  echo "image list ${list} not readable" >&2
  exit 1
fi

failed=0
while IFS= read -r ref || [[ -n "${ref}" ]]; do
  ref="${ref%%#*}"
  ref="$(echo "${ref}" | xargs)"
  [[ -z "${ref}" ]] && continue
  echo "preloading ${ref}"
  if ! skopeo copy --retry-times 3 "docker://${ref}" "containers-storage:${ref}"; then
    echo "FAILED: ${ref}" >&2
    failed=1
  fi
done < "${list}"

exit "${failed}"
