#!/usr/bin/env bash
# ------------------------------------------------------------------------------
# OraDBA - Oracle Database Infrastructure and Security, 5630 Muri, Switzerland
# ------------------------------------------------------------------------------
# Name.......: checkDBLockStatus.sh
# Author.....: Stefan Oehrli (oes) stefan.oehrli@oradba.ch
# Editor.....: Stefan Oehrli
# Date.......: 2026-12-11
# Version....: 0.1.0
# Purpose....: Image healthcheck with the lock chain of the Oracle EE images:
#              create_lck held       -> 1 (create/start running, no connect -
#                                         a session during dbca can fail it)
#              exist_lck not held    -> 1 (still initializing)
#              probe ok              -> 0
#              probe 6 (open but stuck, archiver) -> 1 via the pmon branch,
#                                       the container stays up, not healthy
#              .nochk present        -> 1 (maintenance, db_stop/startUp.sh)
#              pmon running          -> 1
#              no database processes -> end the alert log tail, the container
#                                       stops (like the EE images)
# Reference..: https://github.com/oehrlis/oradba-docker
# License....: Apache License Version 2.0, January 2004 as shown
#              at http://www.apache.org/licenses/
# ------------------------------------------------------------------------------
# CHANGE LOG:
# 2026-12-11  oes  Initial release                                    0.1.0
# ------------------------------------------------------------------------------
set -euo pipefail
SCRIPT_DIR=$(cd "$(dirname "$0")" && pwd)
# shellcheck source=oradba_runtime.sh
source "${SCRIPT_DIR}/oradba_runtime.sh"

main() {
    local sid
    case "${1:-}" in
        -h | --help)
            echo "Usage: $(basename "$0")   healthcheck: lock chain, then checkDBStatus.sh (exit 0 = healthy)"
            exit 0
            ;;
    esac
    sid="${ORACLE_SID:-ORCLCDB}"
    sid="${sid^^}"
    if rt_lock_held "$(rt_lock_file "${sid}" create_lck)"; then
        exit 1
    elif ! rt_lock_held "$(rt_lock_file "${sid}" exist_lck)"; then
        exit 1
    elif ORACLE_SID="${sid}" "${SCRIPT_DIR}/checkDBStatus.sh"; then
        exit 0
    elif [[ -f "$(rt_lock_file "${sid}" nochk)" ]]; then
        exit 1
    elif pgrep -f "^ora_pmon_${sid}\$" >/dev/null; then
        exit 1
    else
        # no database processes: end the tail that keeps the container alive
        pkill -9 -f "tail.*alert" || true
        exit 1
    fi
}

main "$@"
# --- EOF ----------------------------------------------------------------------
