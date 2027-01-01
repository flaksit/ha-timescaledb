ARG BUILD_FROM

# pgbackrest staging image — discarded after binary + .so extraction.
# WHY multi-stage: Direct `apk add pgbackrest` in the runtime stage pulls the
# Alpine `postgresql18` server (~180 MiB) as a transitive dep, which collides
# with the source-built PG18 in /usr/local/bin and creates /etc/postgresql as
# a symlink that breaks `COPY rootfs /` later. Multi-stage takes only the
# pgbackrest binary plus missing .so libs (libssh2, libbz2) into the runtime.
# WHY the stage is FROM alpine:edge: pgbackrest comes from edge, and can need
# newer libs than those of the TimescaleDB image's Alpine release. Installed on
# top of that image, apk then refuses, as both versions of such a lib can't be
# installed together (pgbackrest 2.60.2 needs libxml2.so.16, PostgreSQL there
# libxml2.so.2).
# WHY only libs the runtime lacks are copied: copying every linked lib would
# overwrite the runtime's musl/openssl with edge's builds, on which PostgreSQL
# then runs too.
# WHAT ldd guard catches: a pgbackrest build that needs newer versions of the
# libs that the runtime does have. The RUN step in the runtime stage fails the
# build if any library or symbol is unresolved.
# VERSION note: pgbackrest is pulled from alpine:edge community because Alpine
# stable lags behind upstream releases. The pinned version is subject to an
# upstream pgbackrest bug in storageSftpPathCreate (path-create infinite
# recursion when SFTP returns NO_SUCH_FILE walking up to `/`; no upstream issue
# filed yet). The bug is avoided by configuring pgBackRest against Hetzner
# *sub-account* chroots at repo-path `/`, not against the main account with
# subpaths. See DOCS.md section "Backup (pgBackRest to Hetzner Storage Box)".
FROM ${BUILD_FROM} AS runtime-libs
# By name, not by path: the image has libpq in /usr/local/lib.
RUN find /lib /usr/lib /usr/local/lib -name '*.so*' -exec basename {} \; | sort -u > /tmp/runtime-libs

FROM alpine:edge AS pgbackrest-stage
COPY --from=runtime-libs /tmp/runtime-libs /tmp/runtime-libs

# renovate: datasource=apk depName=pgbackrest
RUN apk add --no-cache "pgbackrest=2.60.2-r0"

# Export the pgbackrest binary plus only the .so files the runtime image lacks
# (currently libssh2.so.1, libbz2.so.1, libxml2.so.16; ldd parsing picks up future additions).
RUN set -eux; \
    mkdir -p /export/usr/bin; \
    cp /usr/bin/pgbackrest /export/usr/bin/pgbackrest; \
    LIBS=$(ldd /usr/bin/pgbackrest | awk '/=>/ {print $3}' | grep -E '^/(usr/)?lib/' || true); \
    for L in $LIBS; do \
      grep -qxF "$(basename $L)" /tmp/runtime-libs && continue; \
      mkdir -p "/export$(dirname $L)"; \
      cp -aL "$L" "/export$L"; \
    done

FROM ${BUILD_FROM}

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

# Install pgbackrest from staging image — see top-of-file comment block for rationale.
# Copies binary + delta .so libs (libssh2, libbz2, libxml2) from /export/ into the runtime
# filesystem, then fails the build immediately if any symbol is unresolved.
COPY --from=pgbackrest-stage /export/ /

RUN set -eux; \
    UNRESOLVED=$(ldd /usr/bin/pgbackrest | grep 'not found' || true); \
    if [ -n "$UNRESOLVED" ]; then \
      echo "ERROR: pgbackrest has unresolved .so dependencies:"; \
      echo "$UNRESOLVED"; \
      exit 1; \
    fi; \
    /usr/bin/pgbackrest version | grep -E '^pgBackRest 2\.[0-9]+\.[0-9]+'

# Create data directory for persistent storage
RUN mkdir -p /data

# Copy rootfs (s6 service definitions, scripts)
COPY rootfs /

ENTRYPOINT ["/init"]
