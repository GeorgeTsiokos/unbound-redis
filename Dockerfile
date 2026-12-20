# syntax=docker/dockerfile:1
#
# Unbound with the Redis cachedb backend, built from NLnet Labs' PGP-signed
# source release as static-PIE binaries, shipped on scratch.
#
# Trust anchor: the NLnet Labs release signing key G2, committed in this repo as
# keys/releases-g2.asc. The build fails unless that file holds exactly one key
# with the pinned fingerprint, and gpgv, using a keyring with only that key,
# reports a valid signature (VALIDSIG) from that fingerprint without any
# expired, revoked, or bad key/signature status lines on the tarball.

FROM alpine:3.25@sha256:69447917796609cfd4bc55d0e4989e311549510ca3c5ee4eb768e25dce5f78bc AS build
ARG BUILDKIT_SBOM_SCAN_STAGE=true
SHELL ["/bin/ash", "-eo", "pipefail", "-c"]

# renovate: datasource=github-tags depName=NLnetLabs/unbound extractVersion=^release-(?<version>.+)$
ARG UNBOUND_VERSION=1.26.3

RUN apk upgrade --no-cache && \
    apk add --no-cache \
      build-base curl gnupg ca-certificates \
      openssl-dev openssl-libs-static \
      libevent-dev libevent-static \
      expat-dev expat-static \
      hiredis-dev

WORKDIR /src
COPY keys/releases-g2.asc /src/releases-g2.asc
RUN set -eux; \
    curl --proto '=https' --tlsv1.2 -fsSLO "https://nlnetlabs.nl/downloads/unbound/unbound-${UNBOUND_VERSION}.tar.gz"; \
    curl --proto '=https' --tlsv1.2 -fsSLO "https://nlnetlabs.nl/downloads/unbound/unbound-${UNBOUND_VERSION}.tar.gz.asc"; \
    # The pinned NLnet Labs G2 fingerprint (a literal, so a build argument cannot change it).
    fpr=231018690C4D903EF419146AA144323DEAACDF45; \
    GNUPGHOME="$(mktemp -d)"; export GNUPGHOME; \
    # The committed key file must hold exactly one key: the pinned G2 key, with no subkeys.
    fprs="$(gpg --batch --with-colons --import-options show-only --import releases-g2.asc | awk -F: '$1 == "fpr" { print $10 }')"; \
    if [ "$fprs" != "${fpr}" ]; then \
      echo "keys/releases-g2.asc fingerprints: '${fprs}', expected only ${fpr}" >&2; exit 1; \
    fi; \
    gpg --batch --dearmor -o g2.gpg releases-g2.asc; \
    # Stop gpg-agent and friends, or a lingering daemon keeps this build step from finishing.
    gpgconf --kill all; rm -rf "$GNUPGHOME"; \
    # gpgv trusts every key in its keyring, and this keyring holds only the G2 key.
    status="$(gpgv --status-fd 1 --keyring ./g2.gpg \
      "unbound-${UNBOUND_VERSION}.tar.gz.asc" "unbound-${UNBOUND_VERSION}.tar.gz")"; \
    if ! printf '%s\n' "$status" | grep -q "^\[GNUPG:\] VALIDSIG ${fpr} "; then \
      echo "no valid signature from ${fpr}" >&2; exit 1; \
    fi; \
    if printf '%s\n' "$status" | grep -Eq '^\[GNUPG:\] (EXPKEYSIG|REVKEYSIG|EXPSIG|BADSIG|ERRSIG)([[:space:]]|$)'; then \
      echo "signature check reported expired, revoked, or bad key/signature" >&2; exit 1; \
    fi; \
    tar -xzf "unbound-${UNBOUND_VERSION}.tar.gz"

WORKDIR /src/unbound-${UNBOUND_VERSION}
RUN set -eux; \
    arch_cflags=""; \
    case "$(uname -m)" in \
      x86_64) arch_cflags="-fcf-protection" ;; \
      aarch64) arch_cflags="-mbranch-protection=standard" ;; \
    esac; \
    CFLAGS="-O2 -fPIE -fstack-protector-strong -fstack-clash-protection -D_FORTIFY_SOURCE=2${arch_cflags:+ $arch_cflags}" \
    LDFLAGS="-static-pie -Wl,-z,relro,-z,now -Wl,-z,noexecstack" \
    ./configure \
      --prefix=/usr --sysconfdir=/etc \
      --enable-fully-static \
      --enable-cachedb --with-libhiredis=/usr \
      --with-libevent=/usr --with-ssl=/usr --with-libexpat=/usr \
      --disable-flto --disable-shared --enable-static \
      --with-pidfile= --with-chroot-dir= --with-username= \
      --with-rootkey-file= --without-pythonmodule --without-pyunbound; \
    make -j"$(nproc)"; \
    make install DESTDIR=/out; \
    strip /out/usr/sbin/unbound /out/usr/sbin/unbound-control /out/usr/sbin/unbound-checkconf; \
    # Refuse to ship anything that is not static-PIE (no interpreter, no shared libraries, ET_DYN).
    for b in unbound unbound-control unbound-checkconf; do \
      dyn="$(readelf -d "/out/usr/sbin/$b")"; hdr="$(readelf -l "/out/usr/sbin/$b")"; ehdr="$(readelf -h "/out/usr/sbin/$b")"; \
      if printf '%s\n' "$dyn" | grep -q NEEDED; then echo "$b is dynamically linked" >&2; exit 1; fi; \
      if printf '%s\n' "$hdr" | grep -q INTERP; then echo "$b has a program interpreter" >&2; exit 1; fi; \
      if ! printf '%s\n' "$ehdr" | grep -Eq '^[[:space:]]*Type:[[:space:]]+DYN '; then echo "$b is not PIE (Type != DYN)" >&2; exit 1; fi; \
    done; \
    version="$(/out/usr/sbin/unbound -V)"; \
    if ! printf '%s\n' "$version" | grep -q "^Version ${UNBOUND_VERSION}\$"; then echo "unexpected unbound version" >&2; exit 1; fi; \
    if ! printf '%s\n' "$version" | grep -q -- '--enable-cachedb'; then echo "cachedb not configured" >&2; exit 1; fi; \
    if ! printf '%s\n' "$version" | grep -q '^Linked modules:.*cachedb'; then echo "cachedb module not linked" >&2; exit 1; fi

# Minimal root filesystem: three binaries, CA bundle, licenses, nonroot user, and default config.
RUN set -eux; \
    mkdir -p /rootfs/usr/sbin /rootfs/etc/ssl/certs /rootfs/etc/unbound/secret /rootfs/tmp \
      /rootfs/usr/share/licenses/unbound-redis /rootfs/usr/share/licenses/unbound; \
    cp /out/usr/sbin/unbound /out/usr/sbin/unbound-control /out/usr/sbin/unbound-checkconf /rootfs/usr/sbin/; \
    cp /etc/ssl/certs/ca-certificates.crt /rootfs/etc/ssl/certs/; \
    cp "/src/unbound-${UNBOUND_VERSION}/LICENSE" /rootfs/usr/share/licenses/unbound/LICENSE; \
    echo 'nonroot:x:65532:65532:nonroot:/nonexistent:/sbin/nologin' > /rootfs/etc/passwd; \
    echo 'nonroot:x:65532:' > /rootfs/etc/group; \
    chmod 1777 /rootfs/tmp
COPY LICENSE NOTICE /rootfs/usr/share/licenses/unbound-redis/
COPY licenses/ /rootfs/usr/share/licenses/
COPY unbound.conf /rootfs/etc/unbound/unbound.conf

FROM scratch
ARG UNBOUND_VERSION=1.26.3
LABEL org.opencontainers.image.title="unbound-redis" \
      org.opencontainers.image.description="Unbound with a Redis cache backend, built from NLnet Labs' signed source as static-PIE binaries on scratch" \
      org.opencontainers.image.url="https://george.tsiokos.com/unbound-redis/" \
      org.opencontainers.image.source="https://github.com/GeorgeTsiokos/unbound-redis" \
      org.opencontainers.image.documentation="https://github.com/GeorgeTsiokos/unbound-redis/blob/main/SECURITY.md#verifying-an-image" \
      org.opencontainers.image.licenses="Apache-2.0 AND BSD-3-Clause AND MIT AND MPL-2.0" \
      org.opencontainers.image.version="${UNBOUND_VERSION}" \
      com.tsiokos.unbound-redis.cosign-repository="ghcr.io/georgetsiokos/unbound-redis-signatures" \
      com.tsiokos.unbound-redis.attestations="https://github.com/GeorgeTsiokos/unbound-redis/attestations"
COPY --from=build /rootfs/ /
USER 65532:65532
EXPOSE 5353/udp 5353/tcp
HEALTHCHECK --interval=10s --timeout=3s --retries=3 \
  CMD ["/usr/sbin/unbound-control", "-c", "/etc/unbound/unbound.conf", "status"]
ENTRYPOINT ["/usr/sbin/unbound", "-d", "-c", "/etc/unbound/unbound.conf"]
