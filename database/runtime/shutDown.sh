#!/usr/bin/env bash
# ------------------------------------------------------------------------------
# OraDBA - Oracle Database Infrastructure and Security, 5630 Muri, Switzerland
# ------------------------------------------------------------------------------
# Name.......: shutDown.sh
# Author.....: Stefan Oehrli (oes) stefan.oehrli@oradba.ch
# Editor.....: Stefan Oehrli
# Date.......: 2026-12-11
# Version....: 0.1.0
# Purpose....: Maintenance stop without ending the container (Oracle EE
#              shutDown.sh): sets .nochk so the healthcheck does not stop the
#              container, then SHUTDOWN <mode>. Start again with startUp.sh.
# Reference..: https://github.com/oehrlis/oradba-docker
# License....: Apache License Version 2.0, January 2004 as shown
#              at http://www.apache.org/licenses/
# ------------------------------------------------------------------------------
# CHANGE LOG:
# 2026-12-11  oes  Initial release                                    0.1.0
# ------------------------------------------------------------------------------
set -euo pipefail
SCRIPT_NAME=$(basename "$0")
SCRIPT_DIR=$(cd "$(dirname "$0")" && pwd)
# shellcheck source=oradba_runtime.sh
source "${SCRIPT_DIR}/oradba_runtime.sh"

usage() {
    cat <<EOF
Usage: ${SCRIPT_NAME} <normal|immediate|transactional|abort> [--dry-run]

  Shut the database down for maintenance; the container keeps running and the
  healthcheck reports unhealthy until startUp.sh opens it again.
EOF
}

main() {
    local mode="" sid dry="FALSE"
    while [[ $# -gt 0 ]]; do
        case "$1" in
            normal | immediate | transactional | abort) mode="$1"; shift ;;
            -d | --dry-run) dry="TRUE"; shift ;;
            -y | --yes | --delete) shift ;;
            -h | --help) usage; exit 0 ;;
            *) echo "ERROR: unknown argument $1" >&2; usage >&2; exit 1 ;;
        esac
    done
    [[ -n "${mode}" ]] || { usage >&2; exit 1; }
    sid=$(rt_sid)
    [[ -n "${sid}" ]] || { echo "ERROR: no ORACLE_SID and no oratab entry" >&2; exit 1; }
    echo "Performing shutdown ${mode}"
    [[ "${dry}" == "TRUE" ]] && exit 0
    touch "$(rt_lock_file "${sid}" nochk)" && sync
    ORACLE_SID="${sid}" sqlplus -s / as sysdba <<EOF
shutdown ${mode};
exit;
EOF
}

main "$@"
# --- EOF ----------------------------------------------------------------------
