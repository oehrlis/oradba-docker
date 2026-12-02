#!/usr/bin/env bash
# ------------------------------------------------------------------------------
# OraDBA - Oracle Database Infrastructure and Security, 5630 Muri, Switzerland
# ------------------------------------------------------------------------------
# Name.......: setup_builder.sh
# Author.....: Stefan Oehrli (oes) stefan.oehrli@oradba.ch
# Editor.....: Stefan Oehrli
# Date.......: 2026-12-02
# Version....: 0.1.0
# Purpose....: Builder stage packages for AutoUpgrade and the relink. None of them
#              reaches the final image.
# Notes......: odb_autoupgrade 0.6.1 accepts Java 8 or 11 only (OL9 default is 17);
#              AutoUpgrade create_home needs zip and unzip; the relink needs gcc/make.
# Reference..: https://github.com/oehrlis/oradba-docker
# License....: Apache License Version 2.0, January 2004 as shown
#              at http://www.apache.org/licenses/
# ------------------------------------------------------------------------------
# CHANGE LOG:
# 2026-12-02  oes  Initial release                                    0.1.0
# ------------------------------------------------------------------------------
set -euo pipefail
SCRIPT_NAME=$(basename "$0")
DRY_RUN="FALSE"

log_info()  { echo "$(date '+%Y-%m-%d %H:%M:%S') INFO  ${SCRIPT_NAME}: $*"; }
log_error() { echo "$(date '+%Y-%m-%d %H:%M:%S') ERROR ${SCRIPT_NAME}: $*" >&2; }

# ------------------------------------------------------------------------------
# usage: show script usage
# ------------------------------------------------------------------------------
usage() {
    cat <<EOF
Usage: ${SCRIPT_NAME} [OPTIONS]

  Install the builder packages (Java 11, expect, gettext, zip, unzip, perl, gcc, make).

Options:
  -d, --dry-run   Show the packages, change nothing
  -y, --yes       Accepted for the OraDBA flag set (no prompts here)
      --delete    Accepted for the OraDBA flag set (nothing is deleted)
  -h, --help      Show this help and exit

EOF
}

# ------------------------------------------------------------------------------
# main
# ------------------------------------------------------------------------------
main() {
    while [[ $# -gt 0 ]]; do
        case "$1" in
            -d|--dry-run) DRY_RUN="TRUE"; shift ;;
            -y|--yes|--delete) shift ;;
            -h|--help) usage; exit 0 ;;
            *) log_error "Unknown option $1"; usage >&2; exit 1 ;;
        esac
    done
    local pkgs=(java-11-openjdk-headless expect gettext zip unzip perl-interpreter gcc make binutils curl)
    if [[ "${DRY_RUN}" == "TRUE" ]]; then
        log_info "DRY-RUN: dnf install ${pkgs[*]}"
        return 0
    fi
    dnf -y -q install "${pkgs[@]}"
    dnf clean all
    rm -rf /var/cache/dnf
    log_info "builder packages installed: ${pkgs[*]}"
}

main "$@"
# --- EOF ----------------------------------------------------------------------
