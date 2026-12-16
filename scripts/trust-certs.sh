#!/bin/sh
# Install the dashboard's self-signed TLS certificate into the local trust
# stores so browsers stop warning about https://localhost:8443.
#
# Covers:
#   - the system-wide trust store (p11-kit on Fedora/RHEL, ca-certificates
#     on Debian/Ubuntu), used by Chrome, Chromium, curl, git, etc.
#   - Firefox's per-profile NSS databases (native and Flatpak installs),
#     because Firefox keeps its own certificate store
#
# Best effort: a declined sudo prompt, a missing certutil, or absent Firefox
# profiles are reported as warnings and never abort the script. Only a
# missing certificate file is fatal.
#
# Idempotent: safe to re-run after 'make certs' regenerates the certificate.
set -eu

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
PROJECT_DIR="$(cd "${SCRIPT_DIR}/.." && pwd)"

TLS_CERTIFICATE="${PROJECT_DIR}/certs/tls.crt"
CERTIFICATE_NICKNAME="keylime-dashboard-dev"
ANCHOR_NAME="keylime-dashboard-dev.crt"

if [ -t 1 ]; then
    RED=$(printf '\033[0;31m')
    GREEN=$(printf '\033[0;32m')
    YELLOW=$(printf '\033[0;33m')
    NC=$(printf '\033[0m')
else
    RED='' GREEN='' YELLOW='' NC=''
fi

info()  { printf '%s[INFO]%s  %s\n' "${GREEN}" "${NC}" "$*"; }
warn()  { printf '%s[WARN]%s  %s\n' "${YELLOW}" "${NC}" "$*"; }
error() { printf '%s[ERROR]%s %s\n' "${RED}" "${NC}" "$*" >&2; exit 1; }

# Run a command as root — directly when already root, otherwise via sudo.
# Returns non-zero when root privileges cannot be obtained; callers treat
# that as a non-fatal skip.
as_root() {
    if [ "$(id -u)" -eq 0 ]; then
        "$@"
    elif command -v sudo >/dev/null 2>&1; then
        sudo "$@"
    else
        return 1
    fi
}

install_in_system_trust_store() {
    if has_fedora_trust_store; then
        install_fedora_anchor
    elif has_debian_trust_store; then
        install_debian_anchor
    else
        warn "No known system trust store found (tried Fedora/RHEL and Debian/Ubuntu layouts)."
    fi
}

has_fedora_trust_store() {
    [ -d /etc/pki/ca-trust/source/anchors ] && {
        [ -x /usr/bin/update-ca-trust ] || [ -x /usr/sbin/update-ca-trust ]
    }
}

has_debian_trust_store() {
    [ -d /usr/local/share/ca-certificates ] && {
        [ -x /usr/sbin/update-ca-certificates ] || [ -x /usr/bin/update-ca-certificates ]
    }
}

install_fedora_anchor() {
    local_anchor="/etc/pki/ca-trust/source/anchors/${ANCHOR_NAME}"
    if as_root cp "${TLS_CERTIFICATE}" "${local_anchor}" && as_root update-ca-trust; then
        info "Installed into the Fedora/RHEL system trust store (${local_anchor})."
    else
        warn "Could not write the system trust store (sudo denied?). Browsers will keep warning."
    fi
}

install_debian_anchor() {
    local_anchor="/usr/local/share/ca-certificates/${ANCHOR_NAME}"
    if as_root cp "${TLS_CERTIFICATE}" "${local_anchor}" && as_root update-ca-certificates; then
        info "Installed into the Debian/Ubuntu system trust store (${local_anchor})."
    else
        warn "Could not write the system trust store (sudo denied?). Browsers will keep warning."
    fi
}

import_into_firefox_profile() {
    profile_directory="$1"
    nss_database="sql:${profile_directory}"

    # Drop a previous copy first so re-running after 'make certs' stays clean.
    certutil -D -d "${nss_database}" -n "${CERTIFICATE_NICKNAME}" \
        >/dev/null 2>&1 || true
    if certutil -A -d "${nss_database}" -n "${CERTIFICATE_NICKNAME}" \
        -t "CT,C,C" -i "${TLS_CERTIFICATE}"; then
        info "Installed into Firefox profile ${profile_directory}"
    else
        warn "Could not import into ${profile_directory} (Firefox running?)."
    fi
}

install_in_firefox_profiles() {
    if ! command -v certutil >/dev/null 2>&1; then
        warn "certutil not found — skipping Firefox import. Install nss-tools (Fedora/RHEL) or libnss3-tools (Debian/Ubuntu)."
        return 0
    fi
    [ -n "${HOME:-}" ] || return 0

    found_profile="no"
    for profile_root in \
        "${HOME}/.mozilla/firefox" \
        "${HOME}/.var/app/org.mozilla.firefox/.mozilla/firefox"; do
        [ -d "${profile_root}" ] || continue
        for profile_directory in "${profile_root}"/*/; do
            if [ -f "${profile_directory}cert9.db" ]; then
                found_profile="yes"
                import_into_firefox_profile "${profile_directory%/}"
            fi
        done
    done

    if [ "${found_profile}" = "no" ]; then
        warn "No Firefox profiles found — Firefox will rely on the system trust store (or needs a manual import)."
    fi
}

main() {
    [ -f "${TLS_CERTIFICATE}" ] || \
        error "${TLS_CERTIFICATE} not found. Run 'make certs' or 'make setup' first."

    info "Trusting ${TLS_CERTIFICATE} locally..."
    install_in_system_trust_store
    install_in_firefox_profiles
    info "Done. Restart Firefox (if it was running) for the change to take effect."
}

main
