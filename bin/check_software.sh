#!/usr/bin/env bash
# ------------------------------------------------------------------------------
# OraDBA - Oracle Database Infrastructure and Security, 5630 Muri, Switzerland
# ------------------------------------------------------------------------------
# Name.......: check_software.sh
# Author.....: Stefan Oehrli (oes) stefan.oehrli@oradba.ch
# Editor.....: Stefan Oehrli
# Date.......: 2026-12-02
# Version....: 0.1.0
# Purpose....: Host-side check before a build: is the base release zip for the
#              selected release/arch in software/, with the expected size and
#              SHA256? Names the download page if not.
# Notes......: macOS (BSD stat/shasum) and Linux (GNU stat/sha256sum).
# Reference..: https://github.com/oehrlis/oradba-docker
# License....: Apache License Version 2.0, January 2004 as shown
#              at http://www.apache.org/licenses/
# ------------------------------------------------------------------------------
# CHANGE LOG:
# 2026-12-02  oes  Initial release                                    0.1.0
# ------------------------------------------------------------------------------
set -euo pipefail
SCRIPT_NAME=$(basename "$0")
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_DIR="$(dirname "${SCRIPT_DIR}")"
RELEASE="19"
ARCH="arm64"
SOFTWARE_DIR="${REPO_DIR}/software"

usage() {
    cat <<EOF
Usage: ${SCRIPT_NAME} [--release 19] [--arch arm64|amd64] [--software DIR]

  Verify the base release zip in software/ against database/config/<release>/base.<arch>.env.

Options:
  -r, --release   Oracle major release (default 19)
  -a, --arch      arm64 or amd64 (default arm64)
  -s, --software  Directory with the zip (default ./software)
  -d, --dry-run   Accepted for the OraDBA flag set (the check changes nothing)
  -y, --yes       Accepted for the OraDBA flag set
      --delete    Accepted for the OraDBA flag set (nothing is deleted)
  -h, --help      Show this help and exit

EOF
}

# ------------------------------------------------------------------------------
# Function: file_size / file_sha256
# Purpose.: Portable size and SHA256 (BSD and GNU)
# Args....: $1  file
# Output..: size in bytes / hex digest
# ------------------------------------------------------------------------------
file_size()   { stat -f %z "$1" 2>/dev/null || stat -c %s "$1"; }
file_sha256() { if command -v sha256sum >/dev/null; then sha256sum "$1" | cut -d' ' -f1; else shasum -a 256 "$1" | cut -d' ' -f1; fi; }

main() {
    while [[ $# -gt 0 ]]; do
        case "$1" in
            -r|--release)  RELEASE="${2:-}"; shift 2 ;;
            -a|--arch)     ARCH="${2:-}"; shift 2 ;;
            -s|--software) SOFTWARE_DIR="${2:-}"; shift 2 ;;
            -d|--dry-run|-y|--yes|--delete) shift ;;
            -h|--help)     usage; exit 0 ;;
            *) echo "ERROR: Unknown option $1" >&2; usage >&2; exit 1 ;;
        esac
    done
    local env_file="${REPO_DIR}/database/config/${RELEASE}/base.${ARCH}.env" zip size sum
    if [[ ! -f "${env_file}" ]]; then
        echo "ERROR: no base release definition for ${RELEASE}/${ARCH} (${env_file#"${REPO_DIR}"/})." >&2
        echo "       x86-64 builds will use an Oracle gold image instead (not implemented yet)." >&2
        exit 1
    fi
    # shellcheck disable=SC1090
    . "${env_file}"
    zip="${SOFTWARE_DIR}/${BASE_ZIP}"
    if [[ ! -f "${zip}" ]]; then
        echo "ERROR: ${BASE_ZIP} missing in ${SOFTWARE_DIR}" >&2
        echo "       Download it once (Oracle login, license acceptance): ${BASE_ZIP_URL}" >&2
        echo "       then: cp ~/Downloads/${BASE_ZIP} ${SOFTWARE_DIR}/" >&2
        exit 1
    fi
    size=$(file_size "${zip}")
    [[ "${size}" == "${BASE_ZIP_SIZE}" ]] || { echo "ERROR: ${BASE_ZIP}: size ${size} != ${BASE_ZIP_SIZE} (incomplete download?)" >&2; exit 1; }
    sum=$(file_sha256 "${zip}")
    [[ "${sum}" == "${BASE_ZIP_SHA256}" ]] || { echo "ERROR: ${BASE_ZIP}: SHA256 ${sum} != ${BASE_ZIP_SHA256}" >&2; exit 1; }
    echo "software: ${BASE_ZIP} ok (size and SHA256)"
}

main "$@"
# --- EOF ----------------------------------------------------------------------
