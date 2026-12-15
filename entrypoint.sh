#!/usr/bin/env bash
# One image, three roles: runner | podman-api | preload
set -euo pipefail

role="${1:-runner}"
shift || true

PODMAN_SOCKET="${PODMAN_SOCKET:-/var/run/docker.sock}"
export XDG_RUNTIME_DIR="${XDG_RUNTIME_DIR:-/tmp/xdg-run-$(id -u)}"
mkdir -p -m 0700 "${XDG_RUNTIME_DIR}"

write_storage_conf() {
  # PODMAN_STORAGE_DRIVER=vfs (default, slow but needs nothing) or overlay.
  # For overlay, set PODMAN_FUSE_OVERLAYFS=1 when /dev/fuse is available; leave it unset to
  # try native rootless overlay (needs a recent kernel).
  local driver="${PODMAN_STORAGE_DRIVER:-vfs}"
  local conf="${HOME}/.config/containers/storage.conf"
  mkdir -p "$(dirname "${conf}")"
  {
    echo "[storage]"
    echo "driver = \"${driver}\""
    echo "graphroot = \"${HOME}/.local/share/containers/storage\""
    echo "runroot = \"${XDG_RUNTIME_DIR}/containers\""
    if [[ "${driver}" == "overlay" && "${PODMAN_FUSE_OVERLAYFS:-0}" == "1" ]]; then
      echo "[storage.options.overlay]"
      echo "mount_program = \"/usr/bin/fuse-overlayfs\""
    fi
  } > "${conf}"
}

case "${role}" in
  podman-api)
    write_storage_conf
    rm -f "${PODMAN_SOCKET}"
    exec podman system service --time=0 "unix://${PODMAN_SOCKET}"
    ;;

  preload)
    write_storage_conf
    exec /usr/local/bin/preload-images.sh "$@"
    ;;

  runner)
    # The podman-api native sidecar passes its startup probe before this container starts.
    # This loop is only a safety net for local runs.
    for _ in $(seq 1 60); do
      [[ -S "${PODMAN_SOCKET}" ]] && break
      sleep 1
    done
    if [[ ! -S "${PODMAN_SOCKET}" ]]; then
      echo "container API socket ${PODMAN_SOCKET} not found" >&2
      exit 1
    fi
    exec /home/runner/run.sh "$@"
    ;;

  *)
    exec "${role}" "$@"
    ;;
esac
