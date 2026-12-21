#!/usr/bin/env bash
# Unit test for the storage driver selection in entrypoint.sh. Needs only bash: it runs the
# `storage-conf` role against a scratch HOME, using /dev/null as a stand-in character device
# and /bin/sh as a stand-in fuse-overlayfs binary.
set -uo pipefail

here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
entry="${here}/../entrypoint.sh"
fail=0
tmp="$(mktemp -d)"
trap 'rm -rf "${tmp}"' EXIT

run() { # run <env assignments...>; prints the storage.conf and stderr
  env -i PATH="${PATH}" HOME="${tmp}/home" XDG_RUNTIME_DIR="${tmp}/xdg" "$@" bash "${entry}" storage-conf 2>&1
}

check() { # check <name> <expect-present|expect-absent> <pattern> <output>
  local name="$1" mode="$2" pattern="$3" out="$4"
  if grep -qE "${pattern}" <<<"${out}"; then
    [[ "${mode}" == present ]] && { echo "ok   ${name}"; return; }
  else
    [[ "${mode}" == absent ]] && { echo "ok   ${name}"; return; }
  fi
  echo "FAIL ${name} (${mode} /${pattern}/)"; echo "${out}" | sed 's/^/     | /'; fail=1
}

out="$(run)"
check "default is vfs"                present 'driver = "vfs"' "${out}"
check "default has no mount_program"  absent  'mount_program' "${out}"

out="$(run PODMAN_STORAGE_DRIVER=auto PODMAN_FUSE_DEVICE=/dev/null PODMAN_FUSE_OVERLAYFS_BIN=/bin/sh)"
check "auto with device -> overlay"   present 'driver = "overlay"' "${out}"
check "auto with device -> fuse"      present 'mount_program = "/bin/sh"' "${out}"

out="$(run PODMAN_STORAGE_DRIVER=auto PODMAN_FUSE_DEVICE=/nonexistent PODMAN_FUSE_OVERLAYFS_BIN=/bin/sh)"
check "auto without device -> vfs"    present 'driver = "vfs"' "${out}"
check "auto without device explains"  present 'auto chose vfs' "${out}"
check "auto without device no fuse"   absent  'mount_program' "${out}"

out="$(run PODMAN_STORAGE_DRIVER=auto PODMAN_FUSE_DEVICE=/dev/null PODMAN_FUSE_OVERLAYFS_BIN=/nonexistent)"
check "auto without binary -> vfs"    present 'driver = "vfs"' "${out}"

out="$(run PODMAN_STORAGE_DRIVER=overlay)"
check "overlay is native by default"  present 'driver = "overlay"' "${out}"
check "native overlay no mount_prog"  absent  'mount_program' "${out}"

out="$(run PODMAN_STORAGE_DRIVER=overlay PODMAN_FUSE_OVERLAYFS=1 PODMAN_FUSE_DEVICE=/dev/null PODMAN_FUSE_OVERLAYFS_BIN=/bin/sh)"
check "overlay + FUSE=1 -> fuse"      present 'mount_program = "/bin/sh"' "${out}"
check "overlay + FUSE=1 no warning"   absent  'warning' "${out}"

out="$(run PODMAN_STORAGE_DRIVER=overlay PODMAN_FUSE_OVERLAYFS=1 PODMAN_FUSE_DEVICE=/nonexistent)"
check "FUSE=1 without device warns"   present 'warning: fuse-overlayfs requested' "${out}"

exit "${fail}"
