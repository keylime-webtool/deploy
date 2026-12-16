#!/bin/sh
# Stop and clean up Keylime Monitoring Dashboard services.
# Usage:
#   scripts/teardown.sh             # stop containers, keep volumes
#   scripts/teardown.sh --volumes   # stop containers AND remove volumes
set -eu

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
PROJECT_DIR="$(cd "${SCRIPT_DIR}/.." && pwd)"

cd "${PROJECT_DIR}"

# Load .env if present (for HOST_HTTPS_PORT / KEYCLOAK_HTTP_PORT)
if [ -f .env ]; then
    set -a
    . ./.env
    set +a
fi

# --- Leaked port forwarders (rootless Podman) ---
# Rootless Podman containers do not survive host reboots or user-session
# teardown, but their rootlessport port forwarders can linger and keep the
# project's published ports bound, breaking the next `make up` with
# "address already in use". The same happens when another Podman instance
# with a different storage root (e.g. an agent sandbox with its own
# XDG_DATA_HOME, or a concurrent compose project) holds the port with a
# container this Podman cannot see. Once our containers are gone, a
# rootlessport still listening on one of our ports is not serving any
# container we know about — kill it so the next `make up` can bind.
# It is killed ONLY when no live container publishes that port, so
# forwarders of this Podman's own live containers are never touched.
kill_leaked_port_forwarders() {
    for port in "${HOST_HTTPS_PORT:-8443}" "${KEYCLOAK_HTTP_PORT:-8081}"; do
        line=$(ss -tlnpH "sport = :$port" 2>/dev/null | grep rootlessport | head -1)
        [ -n "${line}" ] || continue
        pid=$(printf '%s\n' "${line}" | sed -n 's/.*pid=\([0-9][0-9]*\).*/\1/p')
        [ -n "${pid}" ] || continue
        if podman ps --format '{{.Ports}}' 2>/dev/null | grep -q ":$port->"; then
            printf "[WARN]  Port %s is published by a running container — leaving its forwarder (pid %s) alone.\n" \
                "${port}" "${pid}"
            continue
        fi
        printf "[WARN]  Killing leaked rootlessport (pid %s) still bound to port %s.\n" \
            "${pid}" "${port}"
        kill "${pid}" 2>/dev/null || true
    done
}

REMOVE_VOLUMES=""

for arg in "$@"; do
    case "$arg" in
        --volumes|-v)
            REMOVE_VOLUMES="yes"
            ;;
        *)
            printf "[WARN]  Unknown argument: %s\n" "$arg"
            ;;
    esac
done

printf "[INFO]  Stopping services...\n"
podman-compose down

kill_leaked_port_forwarders

if [ -n "${REMOVE_VOLUMES}" ]; then
    printf "[INFO]  Removing volumes...\n"
    podman volume rm keylime-webtool-deploy_timescaledb-data 2>/dev/null || true
    podman volume rm keylime-webtool-deploy_redis-data 2>/dev/null || true
    printf "[INFO]  Volumes removed.\n"
fi

printf "[INFO]  Teardown complete.\n"
