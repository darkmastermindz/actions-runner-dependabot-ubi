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

## Test order (nothing here has been run on a cluster yet)

1. Start without `hostUsers: false`. Confirm the sidecar passes its startup probe and
   `curl --unix-socket /var/run/docker.sock http://d/info` works from the runner container.
2. Trigger a Dependabot run for one npm or github-actions repo.
3. Then enable `hostUsers: false` and repeat.
4. Then try `PODMAN_STORAGE_DRIVER=overlay` (with `PODMAN_FUSE_OVERLAYFS=1` only if `/dev/fuse` exists).

## Known risks

- **Podman API compatibility is unverified.** `dependabot-action` talks to the Docker API with
  dockerode and, per job, creates a proxy container and an updater container. I have not confirmed
  that rootless podman's compatibility API handles its network, container and archive calls. GitHub's
  ARC tutorial requires `containerMode.type: dind`. If podman fails, replace the `podman-api`
  sidecar with the stock `docker:dind` sidecar from the ARC dind template and keep the rest.
- **Rootless networking inside a pod** (netavark, slirp4netns or pasta) may need extra settings.
- **The updater images stay GitHub's.** This image does not rebuild `dependabot-updater-*`; those are
  pulled (or preloaded) as published.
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
