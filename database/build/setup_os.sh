#!/usr/bin/env bash
# ------------------------------------------------------------------------------
# OraDBA - Oracle Database Infrastructure and Security, 5630 Muri, Switzerland
# ------------------------------------------------------------------------------
# Name.......: setup_os.sh
# Author.....: Stefan Oehrli (oes) stefan.oehrli@oradba.ch
# Editor.....: Stefan Oehrli
# Date.......: 2026-12-02
# Version....: 0.1.0
# Purpose....: Base stage: preinstall RPM (oracle user 54321 and groups), runtime
#              packages and the /opt/oracle layout of the Oracle images.
# Notes......: Runs as root during "docker build". 19c needs Oracle Linux 8: the
#              19.19 ARM installer needs libnsl.so.2, no OL9 package ships it,
#              and oracle-database-preinstall-19c is not published for OL9 aarch64.
# Reference..: https://github.com/oehrlis/oradba-docker
# License....: Apache License Version 2.0, January 2004 as shown
#              at http://www.apache.org/licenses/
# ------------------------------------------------------------------------------
# CHANGE LOG:
# 2026-12-02  oes  Initial release                                    0.1.0
# ------------------------------------------------------------------------------

# ------------------------------------------------------------------------------
# Default Values
# ------------------------------------------------------------------------------
set -euo pipefail
SCRIPT_NAME=$(basename "$0")
VERSION="0.1.0"
RELEASE=""
DRY_RUN="FALSE"
ORACLE_BASE="${ORACLE_BASE:-/opt/oracle}"
ORACLE_INVENTORY="${ORACLE_INVENTORY:-/opt/oracle/oraInventory}"

log_info()  { echo "$(date '+%Y-%m-%d %H:%M:%S') INFO  ${SCRIPT_NAME}: $*"; }
log_error() { echo "$(date '+%Y-%m-%d %H:%M:%S') ERROR ${SCRIPT_NAME}: $*" >&2; }

# ------------------------------------------------------------------------------
# usage: show script usage
# ------------------------------------------------------------------------------
usage() {
    cat <<EOF
Usage: ${SCRIPT_NAME} --release <19|26> [OPTIONS]

  Prepare the OS of the base stage (preinstall RPM, packages, directories).

Options:
  -r, --release   Oracle major release (19 or 26)
  -d, --dry-run   Show the packages, change nothing
  -y, --yes       Accepted for the OraDBA flag set (no prompts here)
      --delete    Accepted for the OraDBA flag set (nothing is deleted)
  -h, --help      Show this help and exit

EOF
}

# ------------------------------------------------------------------------------
# Function: run
# Purpose.: Execute a command or print it in dry-run mode
# Args....: $@  command and arguments
# Returns.: exit code of the command (0 in dry-run)
# ------------------------------------------------------------------------------
run() {
    if [[ "${DRY_RUN}" == "TRUE" ]]; then
        log_info "DRY-RUN: $*"
    else
        "$@"
    fi
}

# ------------------------------------------------------------------------------
# Function: os_field
# Purpose.: Read one field of /etc/os-release without sourcing it
# Args....: $1  field name (e.g. VERSION_ID)
# Output..: value without quotes
# ------------------------------------------------------------------------------
os_field() {
    awk -F= -v k="$1" '$1 == k { gsub(/"/, "", $2); print $2 }' /etc/os-release
}

# ------------------------------------------------------------------------------
# Function: preinstall_package
# Purpose.: Name of the Oracle preinstall RPM for a release
# Args....: $1  release (19|26)
# Returns.: 0 known release, 1 unknown
# Output..: package name
# ------------------------------------------------------------------------------
preinstall_package() {
    case "$1" in
        19) echo "oracle-database-preinstall-19c" ;;
        26) echo "oracle-ai-database-preinstall-26ai" ;;
        *)  return 1 ;;
    esac
}

# ------------------------------------------------------------------------------
# main
# ------------------------------------------------------------------------------
main() {
    while [[ $# -gt 0 ]]; do
        case "$1" in
            -r|--release) RELEASE="${2:-}"; shift 2 ;;
            -d|--dry-run) DRY_RUN="TRUE"; shift ;;
            -y|--yes|--delete) shift ;;
            -h|--help)    usage; exit 0 ;;
            *) log_error "Unknown option $1"; usage >&2; exit 1 ;;
        esac
    done
    local pkg
    pkg=$(preinstall_package "${RELEASE}") || { log_error "unknown release '${RELEASE}' (19|26)"; exit 1; }
    log_info "Starting ${SCRIPT_NAME} ${VERSION} for release ${RELEASE} ($(os_field PRETTY_NAME))"

    # Runtime packages: preinstall RPM (user, groups, libraries, limits) plus tools
    # the Oracle images ship (hostname, ps, less) and rlwrap from EPEL for the bash.
    run dnf -y -q install "${pkg}" hostname procps-ng less which tar gzip findutils
    if [[ "${DRY_RUN}" != "TRUE" ]]; then
        local el
        el=$(os_field VERSION_ID)
        el="${el%%.*}"
        dnf -y -q install "oracle-epel-release-el${el}"
        # $ociregion/$ocidomain do not resolve outside OCI (same fix as oracle-free-labs)
        # shellcheck disable=SC2016  # literal $ociregion/$ocidomain in the repo files
        sed -i -e 's|baseurl=https://yum\$ociregion\.\$ocidomain/|baseurl=https://yum.oracle.com/|g' /etc/yum.repos.d/*.repo
        dnf -y -q install rlwrap
        dnf clean all
        rm -rf /var/cache/dnf
        id oracle >/dev/null || { log_error "preinstall RPM did not create user oracle"; exit 1; }
        [[ "$(id -u oracle)" == "54321" ]] || { log_error "oracle UID is $(id -u oracle), expected 54321"; exit 1; }
    fi

    run install -d -o oracle -g oinstall -m 0755 "${ORACLE_BASE}" "${ORACLE_BASE}/product" \
        "${ORACLE_BASE}/oradata" "${ORACLE_BASE}/scripts/setup" "${ORACLE_BASE}/scripts/startup" "${ORACLE_BASE}/local"
    run install -d -o oracle -g oinstall -m 0770 "${ORACLE_INVENTORY}"
    log_info "Done."
}

main "$@"
# --- EOF ----------------------------------------------------------------------
