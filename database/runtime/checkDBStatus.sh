#!/usr/bin/env bash
# ------------------------------------------------------------------------------
# OraDBA - Oracle Database Infrastructure and Security, 5630 Muri, Switzerland
# ------------------------------------------------------------------------------
# Name.......: checkDBStatus.sh
# Author.....: Stefan Oehrli (oes) stefan.oehrli@oradba.ch
# Editor.....: Stefan Oehrli
# Date.......: 2026-12-11
# Version....: 0.1.1
# Purpose....: Database probe with the exit codes of Oracle's checkDBStatus.sh,
#              done by oradba_dbctl.sh status --check:
#              0 healthy, 1 role, 2 not open as required, 3 sqlplus, 5 MOUNTED,
#              6 open but stuck (archiver STOPPED/FAILED, destination in ERROR,
#              recovery area full, instance SUSPENDED; needs oradba >= 1.3.0)
# Notes......: Same name and place as in the Oracle images ($ORACLE_BASE/$CHECK_DB_FILE)
# Reference..: https://github.com/oehrlis/oradba-docker
# License....: Apache License Version 2.0, January 2004 as shown
#              at http://www.apache.org/licenses/
# ------------------------------------------------------------------------------
# CHANGE LOG:
# 2026-12-11  oes  Initial release                                    0.1.0
# 2026-12-26  oes  Exit code 6 documented                             0.1.1
# ------------------------------------------------------------------------------
set -euo pipefail
SCRIPT_DIR=$(cd "$(dirname "$0")" && pwd)
# shellcheck source=oradba_runtime.sh
source "${SCRIPT_DIR}/oradba_runtime.sh"

main() {
    local sid
    case "${1:-}" in
        -h | --help)
            echo "Usage: $(basename "$0")   probe the database, exit 0 healthy, 1/2/3/5 like Oracle, 6 open but stuck"
            exit 0
            ;;
    esac
    sid=$(rt_sid)
    [[ -n "${sid}" ]] || exit 3
    exec "${ORADBA_BIN}/oradba_dbctl.sh" status --check "${sid}"
}

main "$@"
# --- EOF ----------------------------------------------------------------------
