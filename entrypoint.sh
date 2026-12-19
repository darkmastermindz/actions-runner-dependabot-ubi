#!/usr/bin/env bash
# One image, three roles: runner | podman-api | preload (plus storage-conf, a debug helper)
set -euo pipefail

role="${1:-runner}"
shift || true

PODMAN_SOCKET="${PODMAN_SOCKET:-/var/run/docker.sock}"
export XDG_RUNTIME_DIR="${XDG_RUNTIME_DIR:-/tmp/xdg-run-$(id -u)}"
mkdir -p -m 0700 "${XDG_RUNTIME_DIR}"

write_storage_conf() {
  # PODMAN_STORAGE_DRIVER:
  #   vfs      (default) slow and disk hungry, but needs nothing from the pod.
  #   overlay  native rootless overlay (needs a recent kernel). With PODMAN_FUSE_OVERLAYFS=1 it
  #            uses fuse-overlayfs instead, which needs /dev/fuse in the container.
  #   auto     overlay with fuse-overlayfs when /dev/fuse is usable and fuse-overlayfs is
  #            installed, otherwise vfs. One image setting for clusters with and without /dev/fuse.
  # Every container that shares the storage volume (preload, podman-api) must resolve to the
  # same driver, so give them all the same device and the same setting.
  # PODMAN_FUSE_DEVICE and PODMAN_FUSE_OVERLAYFS_BIN exist so the selection can be tested.
  local driver="${PODMAN_STORAGE_DRIVER:-vfs}"
  local fuse="${PODMAN_FUSE_OVERLAYFS:-0}"
  local fuse_dev="${PODMAN_FUSE_DEVICE:-/dev/fuse}"
  local fuse_bin="${PODMAN_FUSE_OVERLAYFS_BIN:-/usr/bin/fuse-overlayfs}"
  local conf="${HOME}/.config/containers/storage.conf"
  local fuse_ok=0
  if [[ -c "${fuse_dev}" && -r "${fuse_dev}" && -w "${fuse_dev}" && -x "${fuse_bin}" ]]; then
    fuse_ok=1
  fi
  if [[ "${driver}" == "auto" ]]; then
    if [[ "${fuse_ok}" == "1" ]]; then
      driver=overlay; fuse=1
    else
      driver=vfs; fuse=0
      echo "storage: auto chose vfs (${fuse_dev} not usable or ${fuse_bin} missing)" >&2
    fi
  elif [[ "${driver}" == "overlay" && "${fuse}" == "1" && "${fuse_ok}" != "1" ]]; then
    echo "storage: warning: fuse-overlayfs requested but ${fuse_dev} or ${fuse_bin} is not usable" >&2
  fi
  echo "storage: driver=${driver} fuse-overlayfs=${fuse}" >&2
  mkdir -p "$(dirname "${conf}")"
  {
    echo "[storage]"
    echo "driver = \"${driver}\""
    echo "graphroot = \"${HOME}/.local/share/containers/storage\""
    echo "runroot = \"${XDG_RUNTIME_DIR}/containers\""
    if [[ "${driver}" == "overlay" && "${fuse}" == "1" ]]; then
      echo "[storage.options.overlay]"
      echo "mount_program = \"${fuse_bin}\""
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

  storage-conf)
    # Debug and test helper: write the storage config, print it and exit.
    write_storage_conf
    cat "${HOME}/.config/containers/storage.conf"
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
