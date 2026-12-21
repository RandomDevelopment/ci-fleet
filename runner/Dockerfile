# syntax=docker/dockerfile:1.29.0@sha256:572cebbc2b15e6f84c077742952674889cb63cd5e9b80abdffcbe587b6f19183
FROM debian:13.8-slim@sha256:8aa5a7bf5a1955bddbe7d74fcdd0b91ab30e74362a8b73af672b0481b35b44a0

ARG TARGETARCH
ARG SOURCE_DATE_EPOCH=1786752000
ARG DEBIAN_SNAPSHOT=20261012T000000Z
ARG CI_FLEET_COMMIT=unknown
ARG RUNNER_VERSION=2.339.1
ARG RUNNER_SHA256_AMD64=54f810059f43463d2caf9d57fec2fc04fab8f57fd207c6d77be57ff7f07ba11f
ARG RUNNER_SHA256_ARM64=e281e58381a03c67a5f4387b0323ac57c879e24872a46e14570b1ef0690f49d0
ARG DOCKER_CLI_VERSION=29.10.2-1~debian.13~trixie
ARG DOCKER_CLI_SHA256_AMD64=30db99b3dd3b948e9c18749307fdcaf55724c26f5b7a6a7a029dc0eb1ec95f67
ARG DOCKER_CLI_SHA256_ARM64=3e06b164e51ed3cb233f21de5a875f99b9222cb872198c6a0cd70860d224bb1b
ARG COMPOSE_VERSION=5.8.1-1~debian.13~trixie
ARG COMPOSE_SHA256_AMD64=94ba7becf78e18a02ce29f1d6d33a9baef0b71de040865130c5a37202387cf31
ARG COMPOSE_SHA256_ARM64=9a1f6fa6c63624a88f0e4eee40ed727e9e31de934e98462f4ece68b37ab4f016
ARG BUILDX_VERSION=0.39.1-1~debian.13~trixie
ARG BUILDX_SHA256_AMD64=23ce9f5e567db2c482c4d62d9e3816d6adc27776b1459905ecfef89bbee52008
ARG BUILDX_SHA256_ARM64=bb17bfd58460c201fd37cf3db51f05934d29397b120e380c076be41457d48522
LABEL org.opencontainers.image.revision="${CI_FLEET_COMMIT}" \
      io.randomdevelopment.ci-fleet.managed="true"

SHELL ["/bin/bash", "-o", "pipefail", "-c"]
RUN --mount=type=secret,id=ci_fleet_apt,target=/etc/apt/apt.conf.d/99-ci-fleet-cache \
    rm -f /etc/apt/sources.list.d/debian.sources \
    && printf 'deb http://snapshot.debian.org/archive/debian/%s trixie main\n' "$DEBIAN_SNAPSHOT" >/etc/apt/sources.list \
    && printf 'Acquire::Check-Valid-Until "false";\n' >/etc/apt/apt.conf.d/99-ci-fleet-snapshot \
    && apt-get update \
    && apt-get install -y --no-install-recommends ca-certificates curl git jq sudo \
    && case "$TARGETARCH" in \
      amd64) docker_sha="$DOCKER_CLI_SHA256_AMD64"; compose_sha="$COMPOSE_SHA256_AMD64"; buildx_sha="$BUILDX_SHA256_AMD64" ;; \
      arm64) docker_sha="$DOCKER_CLI_SHA256_ARM64"; compose_sha="$COMPOSE_SHA256_ARM64"; buildx_sha="$BUILDX_SHA256_ARM64" ;; \
      *) echo "unsupported TARGETARCH: $TARGETARCH" >&2; exit 1 ;; \
    esac \
    && curl -fsSLo docker-cli.deb "https://download.docker.com/linux/debian/dists/trixie/pool/stable/${TARGETARCH}/docker-ce-cli_${DOCKER_CLI_VERSION#*:}_${TARGETARCH}.deb" \
    && curl -fsSLo compose.deb "https://download.docker.com/linux/debian/dists/trixie/pool/stable/${TARGETARCH}/docker-compose-plugin_${COMPOSE_VERSION#*:}_${TARGETARCH}.deb" \
    && curl -fsSLo buildx.deb "https://download.docker.com/linux/debian/dists/trixie/pool/stable/${TARGETARCH}/docker-buildx-plugin_${BUILDX_VERSION#*:}_${TARGETARCH}.deb" \
    && printf '%s  docker-cli.deb\n%s  compose.deb\n%s  buildx.deb\n' "$docker_sha" "$compose_sha" "$buildx_sha" | sha256sum -c - \
    && apt-get install -y --no-install-recommends ./docker-cli.deb ./compose.deb ./buildx.deb \
    && rm docker-cli.deb compose.deb buildx.deb \
    && rm -rf /var/lib/apt/lists/* /var/log/apt/* /var/log/dpkg.log /var/cache/ldconfig/aux-cache \
    && find /etc /home /run /usr /var -xdev ! -path /etc/hostname ! -path /etc/hosts ! -path /etc/resolv.conf -newermt "@${SOURCE_DATE_EPOCH}" ! -path /etc/apt/apt.conf.d/99-ci-fleet-cache -exec touch -h -d "@${SOURCE_DATE_EPOCH}" {} +

RUN useradd --create-home --no-log-init --uid 1001 --shell /bin/bash runner \
    && chage -d "$((SOURCE_DATE_EPOCH / 86400))" runner \
    && rm -f /etc/shadow- \
    && install -d -o runner -g runner /home/runner/_work \
    && find /etc /home /run /usr /var -xdev ! -path /etc/hostname ! -path /etc/hosts ! -path /etc/resolv.conf -newermt "@${SOURCE_DATE_EPOCH}" ! -path /etc/apt/apt.conf.d/99-ci-fleet-cache -exec touch -h -d "@${SOURCE_DATE_EPOCH}" {} +

WORKDIR /home/runner
RUN --mount=type=secret,id=ci_fleet_apt,target=/etc/apt/apt.conf.d/99-ci-fleet-cache \
    case "${TARGETARCH}" in \
      amd64) archive_arch=x64; expected="${RUNNER_SHA256_AMD64}" ;; \
      arm64) archive_arch=arm64; expected="${RUNNER_SHA256_ARM64}" ;; \
      *) echo "unsupported TARGETARCH: ${TARGETARCH}" >&2; exit 1 ;; \
    esac \
    && curl -fsSLo actions-runner.tar.gz "https://github.com/actions/runner/releases/download/v${RUNNER_VERSION}/actions-runner-linux-${archive_arch}-${RUNNER_VERSION}.tar.gz" \
    && echo "${expected}  actions-runner.tar.gz" | sha256sum -c - \
    && tar xzf actions-runner.tar.gz \
    && rm actions-runner.tar.gz \
    && ./bin/installdependencies.sh \
    && chown -R runner:runner /home/runner \
    && rm -rf /var/log/apt/* /var/log/dpkg.log /var/cache/ldconfig/aux-cache \
    && find /etc /home /run /usr /var -xdev ! -path /etc/hostname ! -path /etc/hosts ! -path /etc/resolv.conf -newermt "@${SOURCE_DATE_EPOCH}" ! -path /etc/apt/apt.conf.d/99-ci-fleet-cache -exec touch -h -d "@${SOURCE_DATE_EPOCH}" {} +

ENV RUNNER_ALLOW_RUNASROOT=0
USER runner
ENTRYPOINT ["/home/runner/run.sh"]
