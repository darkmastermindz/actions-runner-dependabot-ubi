# Dependabot runner image on UBI (8 / 9 / 10)

A GitHub Actions runner image for the ARC scale set that runs Dependabot, built on Red Hat UBI,
with podman, buildah and skopeo. One image, three roles chosen by the first argument:

| Role | Where it runs | What it does |
|------|---------------|--------------|
| `runner` | main container | Runs the Actions runner. `DOCKER_HOST` points at the sidecar's socket. |
| `podman-api` | native sidecar (init container with `restartPolicy: Always`) | `podman system service` on `/var/run/docker.sock`, a Docker-compatible API. |
| `preload` | regular init container | `skopeo copy` of the pinned Dependabot proxy and updater images into local storage. |

## Build

```sh
# Pick the runner release, then take its tarball checksum from the release page.
RUNNER_VERSION=<x.y.z>
RUNNER_SHA256=<sha256 of actions-runner-linux-x64-$RUNNER_VERSION.tar.gz>
for ubi in 8 9 10; do
  podman build --build-arg UBI=$ubi \
    --build-arg RUNNER_VERSION=$RUNNER_VERSION --build-arg RUNNER_SHA256=$RUNNER_SHA256 \
    -t ghcr.io/darkmastermindz/actions-runner-dependabot-ubi:ubi$ubi-$RUNNER_VERSION .
done
```

Rebuild on every runner release and on every Container Tools advisory. Promote by digest with
`skopeo copy` after scanning.

## Deploy

1. Create the PAT secret and the image-list ConfigMap (copy `images.txt.example` to `images.txt` and
   fill in real `VERSION@SHA` values from the `containers.json` of your `dependabot-action` release).
   If you do not need preloading, delete the `preload` init container and the `image-list` volume.
2. `helm install dependabot ... -f values.yaml` in namespace `arc-runners`.
   The release name must be `dependabot`.
3. Enable "Dependabot on self-hosted runners" under Settings > Advanced Security > Dependabot.

## Storage drivers and subuid/subgid

`PODMAN_STORAGE_DRIVER` selects the storage driver. The image default is `vfs`.

| Value | Behavior |
|-------|----------|
| `vfs` | Works anywhere, but copies every layer, so it is slow and uses a lot of disk. |
| `overlay` | Native rootless overlay (needs a recent kernel). With `PODMAN_FUSE_OVERLAYFS=1` it uses `fuse-overlayfs`, which needs `/dev/fuse` in the container. |
| `auto` | `overlay` with `fuse-overlayfs` when `/dev/fuse` is a usable device and `fuse-overlayfs` is installed, otherwise `vfs` (logged to stderr). |

- `preload` and `podman-api` share the storage volume, so give both the same setting and the same
  `/dev/fuse` access. A mismatch makes the second container see storage it cannot read.
- A pod only gets `/dev/fuse` if the cluster provides it, for example through a device plugin or a
  runtime-level device allowlist. Check what your cluster supports; the image cannot add the device.
- `entrypoint.sh storage-conf` prints the config that would be used, and `test/storage-conf.sh`
  tests the selection logic without containers.
- The `runner` user gets a subuid/subgid range of `SUBID_COUNT` IDs (default 50000) starting at
  `SUBID_START` (default 10000). The build fails unless `SUBID_START` is above 1001 and the range ends
  at or below 65536, so it also fits a pod user namespace (`hostUsers: false`). Confirm inside a
  running container with `podman unshare cat /proc/self/uid_map`.

## Test order (nothing here has been run on a cluster yet)

1. Start without `hostUsers: false`. Confirm the sidecar passes its startup probe and
   `curl --unix-socket /var/run/docker.sock http://d/info` works from the runner container.
2. Trigger a Dependabot run for one npm or github-actions repo.
3. Then enable `hostUsers: false` and repeat.
4. Then try `PODMAN_STORAGE_DRIVER=auto` on a cluster that provides `/dev/fuse`, and check the sidecar
   log for `storage: driver=overlay fuse-overlayfs=1`.

## Automated tests

`.github/workflows/test.yml` runs on a self-hosted RHEL runner (`[self-hosted, rhel]`, override with the
`RHEL_RUNS_ON` variable). Set the repository variables `RUNNER_VERSION` and `RUNNER_SHA256` first.

- `build`: builds UBI 8, 9 and 10, smoke-tests the tools and pushes to GHCR.
- `api-compat`: starts the `podman-api` role with dropped capabilities, then runs `test/api-compat.sh`,
  which makes the Docker API calls `dependabot-action` makes. Runs with and without `/dev/net/tun`.
- `cluster` (manual, `run_cluster`): starts OpenShift Local (CRC) and runs `test/cluster-pod.yaml`, which
  uses `podman-api` as a native sidecar. Needs a KVM runner and the `CRC_PULL_SECRET` secret.
  Minishift is not used: it runs OpenShift 3.x (Kubernetes about 1.11), which has no native sidecars.

## Known risks and findings

Findings come from reading `dependabot-action` source and vendor docs. None has been run yet.

- **Docker API surface used by `dependabot-action`:** network list (name filter) and create (`Internal`),
  container create (`NetworkMode`, 8 GiB `Memory`, no bind mounts), network connect, attach, inspect,
  exec, putArchive, getArchive, start, stop, remove, and image inspect then pull. It only pulls when
  the error text contains the lowercase string `no such image`. Podman returns HTTP 404 with a capital
  "No such image"; whether dockerode's lowercase text covers this is unverified.
  Name-filtered network list on podman is unconfirmed. `test/api-compat.sh` checks both.
  GitHub's ARC tutorial requires `containerMode.type: dind`. If podman fails, use the stock
  `docker:dind` sidecar and keep the rest.
- **Result (Actions run on GitHub-hosted Ubuntu, podman-in-podman, commit 0f0a314):** on UBI 9 (podman 5.8)
  and UBI 10 (podman 6.1) all 20 API checks pass, including the 8 GiB `Memory` setting being accepted,
  but only in the `tun-unmasked` variant: `/dev/net/tun` passed through and `/proc/sys` unmasked.
  Without the tun device, container start fails (pasta: "Failed to open() /dev/net/tun"). With tun but
  masked `/proc/sys`, it fails in netavark ("set sysctl ... Read-only file system"). In a pod the
  equivalent is a tun device plus `procMount: Unmasked` (which needs `hostUsers: false`).
  The name-filtered network list and the 404 for a missing image both pass. Whether the 8 GiB limit is
  enforced, rather than accepted, was not checked.
- **UBI 8 (podman 4.9): not working.** With runc, container create fails ("runtime runc is not compatible
  with NoCgroups"). With crun (installed and selected by the image) create passes but start fails
  ("crun: mount_setattr `/sys`: Function not implemented"). Setting the inner seccomp profile to
  unconfined did not change this. Use UBI 9 or 10 for the Dependabot runner; Dependabot only needs the
  Docker API, so the runner image does not have to match your build targets.
- **Missing-image check is fine:** podman's text is "No such image", but dockerode's `inspect` maps a 404
  to "no such image", which is what `dependabot-action` matches, so it will pull.
- **Package availability:** podman, buildah and skopeo install on UBI 8, 9 and 10. fuse-overlayfs is on
  all three; passt is on 9 and 10 only.
- **Untested:** nested rootless podman under `hostUsers: false`, and whether the 50,000-ID subuid range
  is enough.
- **The updater images stay GitHub's.** This image does not rebuild `dependabot-updater-*`.
- **Limits from GitHub:** x64 only; no Dependabot updates on public repositories when using
  self-hosted runners; allow outbound traffic to `dependabot-actions.githubapp.com`.
- `vfs` storage copies every layer and uses a lot of disk. Set ephemeral-storage requests and limits.

## Sources

- GitHub Docs. "Setting up Dependabot to run on self-hosted action runners using the Actions Runner Controller." https://docs.github.com/en/enterprise-cloud@latest/code-security/tutorials/secure-your-dependencies/setting-dependabot-to-run-on-self-hosted-runners-using-arc
- GitHub Docs. "About Dependabot on GitHub Actions self-hosted runners." https://docs.github.com/en/code-security/how-tos/secure-your-supply-chain/manage-your-dependency-security/managing-dependabot-on-self-hosted-runners
- GitHub Docs (GHES). "Dependabot on GitHub Actions" (system requirements). https://docs.github.com/en/enterprise-server@3.17/code-security/reference/supply-chain-security/dependabot-on-actions
- GitHub Docs (GHES). "Configuring Dependabot to work with limited internet access." https://docs.github.com/en/enterprise-server@3.18/code-security/how-tos/secure-at-scale/configure-enterprise-security/configure-specific-tools/configuring-dependabot-to-work-with-limited-internet-access
- dependabot-action source (dockerode, proxy and updater containers). https://github.internet2.edu/github/dependabot-action/blob/v2.4.1/src/updater.ts
- Muse, K. "Using Kubernetes Native Sidecars with GitHub ARC." https://www.kenmuse.com/blog/using-kubernetes-native-sidecars-with-github-arc/
- Red Hat. "How to use Podman inside of a container." https://www.redhat.com/en/blog/podman-inside-container
- Kubernetes. "Kubernetes v1.36: User Namespaces in Kubernetes are finally GA." https://kubernetes.io/blog/2026/04/23/kubernetes-v1-36-userns-ga/
- Red Hat. "OpenShift Local (CodeReady Containers) getting started and requirements." https://developers.redhat.com/products/openshift-local/overview
