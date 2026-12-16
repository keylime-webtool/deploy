#!/bin/sh
# Fail fast when host paths that compose bind-mounts as files are missing.
#
# Podman silently auto-creates missing bind-mount sources as empty
# DIRECTORIES. A `make up` after `make clean` (which removes certs/) then
# produces e.g. certs/tls.crt as a directory, and nginx crash-loops with
# "PEM_read_bio_X509_AUX() failed" while `podman ps` keeps showing the
# container as "starting". This preflight turns that into a clear error
# before any container is started.
set -eu

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
PROJECT_DIR="$(cd "${SCRIPT_DIR}/.." && pwd)"

cd "${PROJECT_DIR}"

if [ -f .env ]; then
    set -a
    . ./.env
    set +a
fi

STATUS=0

check_file() {
    path="$1"
    name="$2"
    if [ ! -f "${path}" ]; then
        printf '[ERROR] %s is missing or not a regular file: %s\n' "${name}" "${path}" >&2
        STATUS=1
    fi
}

check_file "${TLS_CERT_PATH:-./certs/tls.crt}"          "TLS certificate"
check_file "${TLS_KEY_PATH:-./certs/tls.key}"           "TLS private key"
check_file "${KEYLIME_CA_CERT:-./certs/keylime-ca.crt}" "Keylime CA certificate"
check_file "${KEYLIME_CLIENT_CERT:-./certs/keylime-client.crt}" "Keylime client certificate"
check_file "${KEYLIME_CLIENT_KEY:-./certs/keylime-client.key}"  "Keylime client key"

if [ "${STATUS}" -ne 0 ]; then
    printf 'Run "make setup" (or "make certs") to generate them, then "make up" again.\n' >&2
    exit 1
fi

printf "[INFO]  Bind-mounted certificate files present.\n"
