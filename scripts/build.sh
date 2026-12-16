#!/bin/sh
# Build (or rebuild) OCI images for the Keylime Monitoring Dashboard.
# Uses Podman's layer cache for incremental builds.
set -eu

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
PROJECT_DIR="$(cd "${SCRIPT_DIR}/.." && pwd)"

cd "${PROJECT_DIR}"

# Load .env if present
if [ -f .env ]; then
    set -a
    . ./.env
    set +a
fi

# Resolve the live HEAD commit of an upstream repository so builds can bust
# Podman's clone-layer cache when the branch has moved. Prints "unknown"
# when the repository is unreachable (offline builds then keep whatever
# the cache holds, matching the previous behaviour).
upstream_commit() {
    repository_url="$1"
    repository_ref="$2"
    commit="$(git ls-remote "${repository_url}" "${repository_ref}" 2>/dev/null | cut -f1)"
    printf '%s\n' "${commit:-unknown}"
}

printf "[INFO]  Building frontend image...\n"
FRONTEND_REPO_URL="${FRONTEND_REPO:-https://github.com/keylime-webtool/frontend.git}"
FRONTEND_COMMIT="$(upstream_commit "${FRONTEND_REPO_URL}" "${FRONTEND_REF:-main}")"
printf "[INFO]  Frontend upstream %s@%s: %s\n" "${FRONTEND_REPO_URL}" "${FRONTEND_REF:-main}" "${FRONTEND_COMMIT}"
podman build \
    -f containers/frontend.containerfile \
    -t "keylime-webtool-frontend:${FRONTEND_IMAGE_TAG:-latest}" \
    --build-arg "BACKEND_HOST=${BACKEND_HOST:-backend}" \
    --build-arg "BACKEND_PORT=${BACKEND_PORT:-8080}" \
    --build-arg "FRONTEND_COMMIT=${FRONTEND_COMMIT}" \
    .

printf "[INFO]  Building backend image...\n"
BACKEND_REPO_URL="${BACKEND_REPO:-https://github.com/keylime-webtool/backend.git}"
BACKEND_COMMIT="$(upstream_commit "${BACKEND_REPO_URL}" "${BACKEND_REF:-main}")"
printf "[INFO]  Backend upstream %s@%s: %s\n" "${BACKEND_REPO_URL}" "${BACKEND_REF:-main}" "${BACKEND_COMMIT}"
# --pull refreshes the Fedora base image from the registry so that
# FEDORA_VERSION=latest tracks the newest stable release instead of sticking
# to whatever copy was pulled first.
podman build \
    --pull \
    -f containers/backend.containerfile \
    -t "keylime-webtool-backend:${BACKEND_IMAGE_TAG:-latest}" \
    --build-arg "FEDORA_VERSION=${FEDORA_VERSION:-latest}" \
    --build-arg "BACKEND_COMMIT=${BACKEND_COMMIT}" \
    .

printf "[INFO]  Build complete.\n"
podman images --filter "reference=keylime-webtool-*" --format "table {{.Repository}}:{{.Tag}}\t{{.Size}}\t{{.Created}}"
