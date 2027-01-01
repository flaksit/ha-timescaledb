ARG BUILD_FROM

# pgBackRest, built from its release source on top of the TimescaleDB image.
# WHY from source: this must still build long after a version was pinned, and the
# backup tool must not change unless its version here does. Alpine's repositories
# keep only the current version of a package, so a pinned `apk add` breaks when
# Alpine moves on; its stable releases are also older than the version that wrote
# the existing backups, and a client older than the writer is not guaranteed to
# read them. GitHub keeps every release.
# WHY from the same image: the binary then links to the libraries that the
# runtime has, so PostgreSQL's own libraries stay as TimescaleDB ships them.
FROM ${BUILD_FROM} AS pgbackrest-build

ARG PGBACKREST_VERSION

# curl-dev: the image's libpq.pc refers to it.
RUN set -eux; \
    find /lib /usr/lib /usr/local/lib -name '*.so*' -exec basename {} \; | sort -u > /tmp/runtime-libs; \
    apk add --no-cache build-base meson pkgconf curl \
      bzip2-dev curl-dev libssh2-dev libxml2-dev lz4-dev openssl-dev zlib-dev zstd-dev

# WHY the release's own tarball and not GitHub's archive of the tag: it holds the
# generated code, without which the build needs more tools.
# WHY libssh2 and libzstd are enabled by name: with the default (`auto`), a build
# without SFTP or zstd succeeds, and only the backups fail.
RUN set -eux; \
    mkdir /tmp/src; \
    curl -fsSL "https://github.com/pgbackrest/pgbackrest/releases/download/release/${PGBACKREST_VERSION}/pgbackrest-${PGBACKREST_VERSION}.tar.gz" \
      | tar -xzf - --strip-components=1 -C /tmp/src; \
    meson setup --prefix=/usr --buildtype=release \
      -Dlibssh2=enabled -Dlibzstd=enabled -Dlibsystemd=disabled /tmp/build /tmp/src; \
    ninja -C /tmp/build; \
    install -D -s /tmp/build/src/pgbackrest /export/usr/bin/pgbackrest

# Add the libraries that the runtime lacks (libssh2, libbz2). The others are left
# out: copying them would replace libraries that PostgreSQL runs on.
RUN set -eux; \
    for L in $(ldd /export/usr/bin/pgbackrest | awk '$2 == "=>" {print $3}'); do \
      grep -qxF "$(basename "$L")" /tmp/runtime-libs && continue; \
      install -D "$L" "/export$L"; \
    done

# The TimescaleDB image with pgBackRest. A stage of its own, as verify-restore.sh
# restores with it.
FROM ${BUILD_FROM} AS timescaledb-pgbackrest

ARG PGBACKREST_VERSION

COPY --from=pgbackrest-build /export/ /

# ldd fails the build on a missing library, and prints an error for a missing symbol.
RUN set -eux; \
    ! ldd /usr/bin/pgbackrest 2>&1 | grep -E 'not found|Error'; \
    test "$(pgbackrest version)" = "pgBackRest ${PGBACKREST_VERSION}"

FROM timescaledb-pgbackrest

ARG S6_OVERLAY_VERSION
ARG BASHIO_VERSION
ARG TEMPIO_VERSION
ARG TARGETARCH

# WHY /command on PATH: scripts with a `#!/command/with-contenv` shebang (e.g.
# run-verify.sh) exec execline tools like `ifelse` by name. s6 services get
# /command on PATH, but `docker exec` shells only see the image ENV, so the
# documented manual retry `docker exec <ctr> run-verify.sh` failed with
# "unable to exec ifelse".
ENV \
    PATH=/command:$PATH \
    S6_BEHAVIOUR_IF_STAGE2_FAILS=2 \
    S6_CMD_WAIT_FOR_SERVICES_MAXTIME=0

# Install build dependencies (Alpine base image has wget but not curl or xz)
RUN apk add --no-cache curl xz jq openssh-client

# Install s6-overlay (MUST use -p flag to preserve permissions)
RUN set -eux; \
    case "${TARGETARCH}" in \
      "amd64") S6_ARCH="x86_64" ;; \
      "arm64") S6_ARCH="aarch64" ;; \
      *) echo "Unsupported arch: ${TARGETARCH}"; exit 1 ;; \
    esac; \
    curl -L -f -o /tmp/s6-overlay-noarch.tar.xz \
      "https://github.com/just-containers/s6-overlay/releases/download/v${S6_OVERLAY_VERSION}/s6-overlay-noarch.tar.xz"; \
    curl -L -f -o /tmp/s6-overlay-arch.tar.xz \
      "https://github.com/just-containers/s6-overlay/releases/download/v${S6_OVERLAY_VERSION}/s6-overlay-${S6_ARCH}.tar.xz"; \
    tar -C / -Jxpf /tmp/s6-overlay-noarch.tar.xz; \
    tar -C / -Jxpf /tmp/s6-overlay-arch.tar.xz; \
    rm -f /tmp/s6-overlay-*.tar.xz

# Install bashio
RUN set -eux; \
    mkdir -p /usr/src/bashio; \
    curl -L -f -s "https://github.com/hassio-addons/bashio/archive/v${BASHIO_VERSION}.tar.gz" \
      | tar -xzf - --strip 1 -C /usr/src/bashio; \
    mv /usr/src/bashio/lib /usr/lib/bashio; \
    ln -s /usr/lib/bashio/bashio /usr/bin/bashio; \
    rm -rf /usr/src/bashio

# Install tempio
RUN set -eux; \
    case "${TARGETARCH}" in \
      "amd64") TEMPIO_ARCH="amd64" ;; \
      "arm64") TEMPIO_ARCH="aarch64" ;; \
    esac; \
    curl -L -f -o /usr/bin/tempio \
      "https://github.com/home-assistant/tempio/releases/download/${TEMPIO_VERSION}/tempio_${TEMPIO_ARCH}"; \
    chmod +x /usr/bin/tempio

# Create data directory for persistent storage
RUN mkdir -p /data

# Copy rootfs (s6 service definitions, scripts)
COPY rootfs /

ENTRYPOINT ["/init"]
