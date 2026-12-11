#!/usr/bin/env bash
# ------------------------------------------------------------------------------
# OraDBA - Oracle Database Infrastructure and Security, 5630 Muri, Switzerland
# ------------------------------------------------------------------------------
# Name.......: oradba_runtime.sh
# Author.....: Stefan Oehrli (oes) stefan.oehrli@oradba.ch
# Editor.....: Stefan Oehrli
# Date.......: 2026-12-11
# Version....: 0.1.0
# Purpose....: Shared functions of the container runtime: logging, SID lookup,
#              lock chain (create_lck, exist_lck, .nochk) with flock, booleans.
# Notes......: Sourced by runOracle.sh, checkDBLockStatus.sh, checkDBStatus.sh,
#              startUp.sh, shutDown.sh and setPassword.sh - never executed.
#              Locks follow the Oracle EE images (lock.py), flock instead of
#              Python: a lock is held while its holder process lives.
# Reference..: https://github.com/oehrlis/oradba-docker
# License....: Apache License Version 2.0, January 2004 as shown
#              at http://www.apache.org/licenses/
# ------------------------------------------------------------------------------
# CHANGE LOG:
# 2026-12-11  oes  Initial release                                    0.1.0
# ------------------------------------------------------------------------------

ORACLE_BASE="${ORACLE_BASE:-/opt/oracle}"
ORADBA_BIN="${ORADBA_BIN:-${ORACLE_BASE}/local/oradba/bin}"
CHECKPOINT_FILE_EXTN="${CHECKPOINT_FILE_EXTN:-.created}"

# ------------------------------------------------------------------------------
# Function: rt_log / rt_error
# Purpose.: Log a line with the ORADBA: prefix (stdout) or an error (stderr)
# ------------------------------------------------------------------------------
rt_log() { echo "ORADBA: $*"; }
rt_error() { echo "ORADBA: ERROR: $*" >&2; }

# ------------------------------------------------------------------------------
# Function: rt_sid
# Purpose.: SID of this container: ORACLE_SID, else the oratab entry of the home
#           (the Oracle images export ORACLE_SID only inside runOracle.sh)
# Output..: SID in upper case, empty if none is known
# ------------------------------------------------------------------------------
rt_sid() {
    local sid="${ORACLE_SID:-}" line
    if [[ -z "${sid}" && -r /etc/oratab ]]; then
        while IFS= read -r line; do
            [[ "${line}" == \#* || -z "${line}" ]] && continue
            if [[ "${line}" == *":${ORACLE_HOME}:"* ]]; then
                sid="${line%%:*}"
                break
            fi
        done </etc/oratab
    fi
    echo "${sid^^}"
}

# ------------------------------------------------------------------------------
# Function: rt_lock_file
# Purpose.: Path of a lock or marker file in oradata (like the EE images)
# Args....: $1  SID, $2  suffix (create_lck, exist_lck, nochk)
# ------------------------------------------------------------------------------
rt_lock_file() { echo "${ORACLE_BASE}/oradata/.${1}.${2}"; }

# ------------------------------------------------------------------------------
# Function: rt_lock_held
# Purpose.: Is the lock held by any process?
# Args....: $1  lock file
# Returns.: 0 held, 1 free (or no lock file)
# ------------------------------------------------------------------------------
rt_lock_held() {
    [[ -e "$1" ]] || return 1
    if flock -n "$1" true 2>/dev/null; then return 1; fi
    return 0
}

# ------------------------------------------------------------------------------
# Function: rt_lock_acquire
# Purpose.: Take a lock with a holder process (subshell that keeps the file
#           descriptor and then becomes "sleep infinity"); the holder PID goes
#           to the variable named by $2 so the caller can release it. Only the
#           holder has the descriptor - no Oracle process inherits it.
# Args....: $1  lock file, $2  variable name for the holder PID
# Returns.: 0 held, 1 not held after 30 s
# ------------------------------------------------------------------------------
rt_lock_acquire() {
    local file="$1" var="$2" pid i
    (
        exec 9>>"${file}"
        flock -x 9
        exec sleep infinity
    ) &
    pid=$!
    printf -v "${var}" '%s' "${pid}"
    for ((i = 0; i < 300; i++)); do
        rt_lock_held "${file}" && return 0
        kill -0 "${pid}" 2>/dev/null || return 1
        sleep 0.1
    done
    return 1
}

# ------------------------------------------------------------------------------
# Function: rt_lock_release
# Purpose.: Release a lock by ending its holder process
# Args....: $1  holder PID (empty = nothing to do)
# ------------------------------------------------------------------------------
rt_lock_release() {
    [[ -n "${1:-}" ]] || return 0
    kill "$1" 2>/dev/null || true
    wait "$1" 2>/dev/null || true
}

# ------------------------------------------------------------------------------
# Function: rt_bool
# Purpose.: Normalize a boolean switch; an unknown value is an error, never a
#           silent default
# Args....: $1  variable name (for the message), $2  value
# Output..: true or false
# Returns.: 0 known value, 1 unknown
# ------------------------------------------------------------------------------
rt_bool() {
    case "${2,,}" in
        true | yes | 1) echo true ;;
        false | no | 0) echo false ;;
        *)
            rt_error "$1='$2' is not a boolean (true|false|yes|no|1|0)"
            return 1
            ;;
    esac
}
# --- EOF ----------------------------------------------------------------------
