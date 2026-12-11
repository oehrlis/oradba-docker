#!/usr/bin/env bash
# ------------------------------------------------------------------------------
# OraDBA - Oracle Database Infrastructure and Security, 5630 Muri, Switzerland
# ------------------------------------------------------------------------------
# Name.......: startUp.sh
# Author.....: Stefan Oehrli (oes) stefan.oehrli@oradba.ch
# Editor.....: Stefan Oehrli
# Date.......: 2026-12-11
# Version....: 0.1.0
# Purpose....: Start the database after a maintenance stop (Oracle EE
#              startUp.sh): oradba_dbctl.sh start -p, then remove .nochk so the
#              healthcheck is active again.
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

main() {
    local sid
    case "${1:-}" in
        -h | --help) echo "Usage: ${SCRIPT_NAME} [--dry-run]   start the database after shutDown.sh"; exit 0 ;;
        -d | --dry-run) echo "would run: oradba_dbctl.sh start --force --open-pdbs <SID>"; exit 0 ;;
    esac
    sid=$(rt_sid)
    [[ -n "${sid}" ]] || { echo "ERROR: no ORACLE_SID and no oratab entry" >&2; exit 1; }
    "${ORADBA_BIN}/oradba_dbctl.sh" start --force --open-pdbs "${sid}"
    rm -f "$(rt_lock_file "${sid}" nochk)"
}

main "$@"
# --- EOF ----------------------------------------------------------------------
