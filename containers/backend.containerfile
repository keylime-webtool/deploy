# Multi-stage build: Rust toolchain for compilation, minimal Fedora runtime image.
# The final image contains only the compiled binary — no compiler.
#
# FEDORA_VERSION selects the Fedora release of both base images. It defaults
# to "latest" (the newest stable Fedora release); pin it to a number (e.g. 45)
# for reproducible builds:
#   podman build --build-arg FEDORA_VERSION=45 -f containers/backend.containerfile

# ---------------------------------------------------------------------------
# Stage 1: Build the Rust backend
# ---------------------------------------------------------------------------
ARG FEDORA_VERSION=latest
FROM registry.fedoraproject.org/fedora:${FEDORA_VERSION} AS builder

RUN dnf install -y --setopt=install_weak_deps=False \
        rust cargo pkg-config openssl-devel git ca-certificates \
    && dnf clean all

ARG BACKEND_REPO=https://github.com/keylime-webtool/backend.git
ARG BACKEND_REF=main
# Live HEAD commit of BACKEND_REF, resolved by scripts/build.sh via
# `git ls-remote`. Referencing it in the clone RUN busts Podman's layer
# cache whenever the branch moves.
ARG BACKEND_COMMIT=unknown

WORKDIR /build

# Support both cloned and bind-mounted sources (same pattern as frontend).
RUN echo "Building backend from ${BACKEND_REPO} at ${BACKEND_COMMIT}" && \
    if [ "${BACKEND_REPO}" = "." ]; then \
        echo "Using bind-mounted source"; \
    else \
        git clone --depth 1 --branch "${BACKEND_REF}" "${BACKEND_REPO}" . ; \
    fi

RUN cargo build --release && \
    strip target/release/keylime-webtool-backend

# ---------------------------------------------------------------------------
# Stage 2: Minimal runtime
# ---------------------------------------------------------------------------
FROM registry.fedoraproject.org/fedora-minimal:${FEDORA_VERSION}

RUN microdnf install -y --setopt=install_weak_deps=0 \
        ca-certificates openssl-libs curl shadow-utils \
    && microdnf clean all

RUN groupadd --system app && useradd --system --gid app --create-home app

COPY --from=builder /build/target/release/keylime-webtool-backend /usr/local/bin/

ENV RUST_LOG=info
ENV LISTEN_ADDR=0.0.0.0:8080

EXPOSE 8080

HEALTHCHECK --interval=30s --timeout=5s --start-period=15s --retries=3 \
    CMD curl -so /dev/null -w '' http://127.0.0.1:8080/ || exit 1

USER app

ENTRYPOINT ["keylime-webtool-backend"]
