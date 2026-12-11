# syntax=docker/dockerfile:1.7
#
# Builds the dane-tasks server image.
#
# The build context is the repository root:
#
#   docker build -f deploy/Dockerfile -t dane-tasks:latest .
#
# Multi-arch (Intel/AMD and ARM Synology models):
#
#   docker buildx build -f deploy/Dockerfile \
#     --platform linux/amd64,linux/arm64 -t <registry>/dane-tasks:latest --push .
#
# The builder always runs on the machine's own platform and cross-compiles to the
# target platform, so an arm64 image builds at full speed on an amd64 machine without
# QEMU. The final stage only copies files and runs no commands, so it needs no emulation
# either.

ARG RUST_VERSION=1.100.0
ARG DEBIAN_RELEASE=bookworm

# ---------------------------------------------------------------------------------------
# Builder: compiles `dane-tasks-server` for TARGETARCH.
# ---------------------------------------------------------------------------------------
FROM --platform=$BUILDPLATFORM rust:${RUST_VERSION}-${DEBIAN_RELEASE} AS builder

ARG BUILDARCH
ARG TARGETARCH

# Writes /env.sh, which maps the Docker arch to the Rust target and the C cross compiler.
# `sqlite-bundled` compiles SQLite from C, so a cross build needs a C compiler and libc
# for the target too. Later RUN steps source this file because ENV cannot hold computed
# values.
RUN set -eu; \
    case "$TARGETARCH" in \
      amd64) rust_target=x86_64-unknown-linux-gnu;  gnu=x86_64-linux-gnu;  pkg_arch=amd64 ;; \
      arm64) rust_target=aarch64-unknown-linux-gnu; gnu=aarch64-linux-gnu; pkg_arch=arm64 ;; \
      *) echo "unsupported TARGETARCH: $TARGETARCH" >&2; exit 1 ;; \
    esac; \
    env_name="$(echo "$rust_target" | tr '[:lower:]-' '[:upper:]_')"; \
    cc_name="$(echo "$rust_target" | tr '-' '_')"; \
    { \
      echo "export RUST_TARGET=$rust_target"; \
      if [ "$TARGETARCH" != "$BUILDARCH" ]; then \
        echo "export CROSS_PACKAGES='gcc-$(echo "$gnu" | tr _ -) libc6-dev-$pkg_arch-cross'"; \
        echo "export CC_$cc_name=$gnu-gcc"; \
        echo "export AR_$cc_name=$gnu-ar"; \
        echo "export CARGO_TARGET_${env_name}_LINKER=$gnu-gcc"; \
      else \
        echo "export CROSS_PACKAGES="; \
      fi; \
    } > /env.sh; \
    cat /env.sh

RUN --mount=type=cache,target=/var/cache/apt,sharing=locked \
    --mount=type=cache,target=/var/lib/apt/lists,sharing=locked \
    set -eu; . /env.sh; \
    rm -f /etc/apt/apt.conf.d/docker-clean; \
    if [ -n "$CROSS_PACKAGES" ]; then \
      apt-get update; \
      apt-get install -y --no-install-recommends $CROSS_PACKAGES; \
    fi

WORKDIR /src/server

# Install the toolchain pinned in rust-toolchain.toml before copying the source, so this
# layer stays cached until the pin changes. The base image already has the same Rust
# version, so this normally only adds the listed components and the target.
COPY server/rust-toolchain.toml ./
RUN set -eu; . /env.sh; \
    rustup toolchain install --no-self-update; \
    rustup target add "$RUST_TARGET"; \
    rustc --version

# Copy the whole workspace so new crates are picked up without editing this file.
COPY server/ ./

# The commit shown by `GET /version`. Declared here, after the slow layers, so a new
# commit only rebuilds from this step on.
ARG GIT_COMMIT=unknown

# Cache mounts keep downloaded crates and compiled dependencies between builds. The
# target directory lives in a cache mount, so the binary is copied out to /out.
RUN --mount=type=cache,target=/usr/local/cargo/registry,sharing=locked \
    --mount=type=cache,target=/usr/local/cargo/git,sharing=locked \
    --mount=type=cache,target=/src/server/target,sharing=locked,id=dane-tasks-target \
    set -eu; . /env.sh; \
    DANE_TASKS_COMMIT="$GIT_COMMIT" CARGO_PROFILE_RELEASE_STRIP=symbols \
      cargo build --locked --release \
        -p dane-tasks-api --bin dane-tasks-server --target "$RUST_TARGET"; \
    mkdir -p /out/data; \
    cp "target/$RUST_TARGET/release/dane-tasks-server" /out/

# ---------------------------------------------------------------------------------------
# Health probe: a static busybox (about 1.2 MB) for its `wget`, because distroless has no
# shell, curl, or wget. Pulled for the target platform; nothing runs in this stage.
# ---------------------------------------------------------------------------------------
FROM busybox:1.37-musl AS probe

# ---------------------------------------------------------------------------------------
# Runtime: distroless "cc" has glibc, libgcc, OpenSSL, CA certificates, and tzdata, and
# runs as the `nonroot` user (UID/GID 65532). It uses the same Debian release as the
# builder, so the binary's glibc version matches.
# ---------------------------------------------------------------------------------------
FROM gcr.io/distroless/cc-debian12:nonroot

COPY --from=probe /bin/busybox /usr/local/bin/busybox
COPY --from=builder /out/dane-tasks-server /usr/local/bin/dane-tasks-server

# An empty /data owned by the app user, so a new named volume starts with the right
# owner. A bind mount (the Synology setup) keeps the host folder's owner instead, so
# that folder must be owned by 65532:65532.
COPY --from=builder --chown=65532:65532 /out/data /data

ENV BIND_ADDR=0.0.0.0:8080 \
    DATABASE_URL=sqlite:///data/tasks.db?mode=rwc

USER 65532:65532
VOLUME ["/data"]
EXPOSE 8080

# Assumes the server listens on port 8080. Change this if BIND_ADDR uses another port.
HEALTHCHECK --interval=30s --timeout=5s --start-period=10s --retries=3 \
    CMD ["/usr/local/bin/busybox", "wget", "-q", "-O", "/dev/null", "-T", "3", "http://127.0.0.1:8080/healthz"]

ENTRYPOINT ["/usr/local/bin/dane-tasks-server"]
