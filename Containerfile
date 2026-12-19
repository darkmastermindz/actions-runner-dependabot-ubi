# Dependabot runner image on Red Hat UBI (8, 9 or 10) with podman, buildah and skopeo.
#
#   podman build --build-arg UBI=9 \
#     --build-arg RUNNER_VERSION=<x.y.z> --build-arg RUNNER_SHA256=<sha256 of the tarball> \
#     -t ghcr.io/darkmastermindz/actions-runner-dependabot-ubi:ubi9-<x.y.z> .
#
# Dependabot on ARC needs a Docker-compatible API for dependabot-action. This one image
# plays three roles, chosen by the first argument of entrypoint.sh:
#   runner       the GitHub Actions runner (main container)
#   podman-api   `podman system service` on /var/run/docker.sock (native sidecar)
#   preload      skopeo copies the pinned Dependabot images into local storage (init container)
ARG UBI=9
FROM registry.access.redhat.com/ubi${UBI}/ubi:latest

ARG UBI
ARG RUNNER_VERSION
ARG RUNNER_SHA256
# Subordinate ID range for rootless podman (see the runner user below).
ARG SUBID_START=10000
ARG SUBID_COUNT=50000

LABEL org.opencontainers.image.title="dependabot-runner-ubi${UBI}" \
      org.opencontainers.image.description="GitHub Actions runner for Dependabot on ARC, with podman/buildah/skopeo" \
      org.opencontainers.image.source="https://github.com/darkmastermindz/actions-runner-dependabot-ubi"

# Runner payload is x64 only: Dependabot runners must be Linux x64.
RUN test -n "${RUNNER_VERSION}" && test -n "${RUNNER_SHA256}" \
 || { echo "RUNNER_VERSION and RUNNER_SHA256 build args are required" >&2; exit 1; }

# Runner prerequisites (.NET deps), git/jq for actions, and the container tools.
# The optional packages differ between UBI majors (for example fuse-overlayfs, slirp4netns, passt).
RUN dnf -y install --setopt=install_weak_deps=0 --nodocs \
      ca-certificates git-core jq tar gzip findutils which procps-ng shadow-utils \
      krb5-libs libicu openssl-libs zlib \
      podman buildah skopeo \
 && for p in fuse-overlayfs slirp4netns passt; do \
      dnf -y install --setopt=install_weak_deps=0 --nodocs "$p" || echo "optional package $p not available on UBI${UBI}"; \
    done \
 && (dnf -y install --setopt=install_weak_deps=0 --nodocs crun || echo "crun not available on UBI${UBI}") \
 && if command -v crun >/dev/null; then mkdir -p /etc/containers/containers.conf.d && printf '[engine]\nruntime = "crun"\n' > /etc/containers/containers.conf.d/10-runtime.conf; fi \
 && dnf -y reinstall shadow-utils \
 && dnf clean all && rm -rf /var/cache/dnf /var/cache/yum

# Unprivileged runner user plus a subuid/subgid range for rootless podman. The range must end
# at or below 65536 so it also fits inside a pod user namespace (hostUsers: false), and it must
# not overlap the runner's own uid 1001. The build fails if either rule is broken.
RUN test "${SUBID_START}" -gt 1001 \
 && test $((SUBID_START + SUBID_COUNT)) -le 65536 \
 || { echo "SUBID_START must be above 1001 and SUBID_START+SUBID_COUNT at most 65536" >&2; exit 1; }
RUN useradd --uid 1001 --create-home --home-dir /home/runner --shell /bin/bash runner \
 && sed -i '/^runner:/d' /etc/subuid /etc/subgid \
 && echo "runner:${SUBID_START}:${SUBID_COUNT}" >> /etc/subuid \
 && echo "runner:${SUBID_START}:${SUBID_COUNT}" >> /etc/subgid \
 && mkdir -p /home/runner/_work /home/runner/.config/containers /home/runner/.local/share/containers /etc/dependabot \
 && chown -R runner:runner /home/runner

# Runner binaries, checksum verified.
RUN curl -fsSL -o /tmp/runner.tgz \
      "https://github.com/actions/runner/releases/download/v${RUNNER_VERSION}/actions-runner-linux-x64-${RUNNER_VERSION}.tar.gz" \
 && echo "${RUNNER_SHA256}  /tmp/runner.tgz" | sha256sum -c - \
 && tar -xzf /tmp/runner.tgz -C /home/runner \
 && rm -f /tmp/runner.tgz \
 && chown -R runner:runner /home/runner

COPY containers.conf /etc/containers/containers.conf
COPY --chmod=0755 entrypoint.sh /usr/local/bin/entrypoint.sh
COPY --chmod=0755 preload-images.sh /usr/local/bin/preload-images.sh

ENV HOME=/home/runner \
    RUNNER_MANUALLY_TRAP_SIG=1 \
    ACTIONS_RUNNER_PRINT_LOG_TO_STDOUT=1 \
    DOCKER_HOST=unix:///var/run/docker.sock \
    PODMAN_SOCKET=/var/run/docker.sock \
    PODMAN_STORAGE_DRIVER=vfs

USER runner
WORKDIR /home/runner
ENTRYPOINT ["/usr/local/bin/entrypoint.sh"]
CMD ["runner"]
