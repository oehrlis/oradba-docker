#!/usr/bin/env bash
# ------------------------------------------------------------------------------
# OraDBA - Oracle Database Infrastructure and Security, 5630 Muri, Switzerland
# ------------------------------------------------------------------------------
# Name.......: runUserScripts.sh
# Author.....: Stefan Oehrli (oes) stefan.oehrli@oradba.ch
# Editor.....: Stefan Oehrli
# Date.......: 2026-12-11
# Version....: 0.1.0
# Purpose....: Run the *.sh and *.sql hooks of one directory in sort order, like
#              the Oracle images (setup/ once after create, startup/ on every
#              start). Unlike Oracle the first failing hook is reported with its
#              name and exit code and stops the run (HOOK_ERROR=stop, default).
# Notes......: *.sh run with bash as a child process (not sourced, so a hook
#              cannot end the entrypoint), *.sql with sqlplus "/ as sysdba".
#              A SQL hook reports errors through its own WHENEVER SQLERROR EXIT.
# Reference..: https://github.com/oehrlis/oradba-docker
# License....: Apache License Version 2.0, January 2004 as shown
#              at http://www.apache.org/licenses/
# ------------------------------------------------------------------------------
# CHANGE LOG:
# 2026-12-11  oes  Initial release                                    0.1.0
# ------------------------------------------------------------------------------
set -euo pipefail
SCRIPT_NAME=$(basename "$0")
DRY_RUN="FALSE"

# ------------------------------------------------------------------------------
# usage: show script usage
# ------------------------------------------------------------------------------
usage() {
    cat <<EOF
Usage: ${SCRIPT_NAME} [--dry-run] <directory>

  Run the *.sh / *.sql hooks of <directory> in sort order.
  HOOK_ERROR=stop (default) stops at the first failing hook (exit 1),
  HOOK_ERROR=continue logs the failure and runs the next hook.

Options:
  -d, --dry-run   List the hooks, run nothing
  -y, --yes       Accepted for the OraDBA flag set (no prompts here)
      --delete    Accepted for the OraDBA flag set (nothing is deleted)
  -h, --help      Show this help and exit
EOF
}

# ------------------------------------------------------------------------------
# Function: run_hook
# Purpose.: Run one hook file
# Args....: $1  file
# Returns.: exit code of the hook (0 for ignored files)
# ------------------------------------------------------------------------------
run_hook() {
    local f="$1" rc=0
    case "${f}" in
        *.sh)
            echo "${SCRIPT_NAME}: running ${f}"
            [[ "${DRY_RUN}" == "TRUE" ]] || bash "${f}" </dev/null || rc=$?
            ;;
        *.sql)
            echo "${SCRIPT_NAME}: running ${f}"
            [[ "${DRY_RUN}" == "TRUE" ]] || echo "exit" | "${ORACLE_HOME}/bin/sqlplus" -s "/ as sysdba" @"${f}" || rc=$?
            echo
            ;;
        *) echo "${SCRIPT_NAME}: ignoring ${f}" ;;
    esac
    return "${rc}"
}

# ------------------------------------------------------------------------------
# main
# ------------------------------------------------------------------------------
main() {
    local dir="" f rc failed=0
    while [[ $# -gt 0 ]]; do
        case "$1" in
            -d | --dry-run) DRY_RUN="TRUE"; shift ;;
            -y | --yes | --delete) shift ;;
            -h | --help) usage; exit 0 ;;
            -*) echo "ERROR: Unknown option $1" >&2; usage >&2; exit 1 ;;
            *) dir="$1"; shift ;;
        esac
    done
    if [[ -z "${dir}" ]]; then
        echo "${SCRIPT_NAME}: No SCRIPTS_ROOT passed on, no scripts will be run" >&2
        exit 1
    fi
    case "${HOOK_ERROR:-stop}" in
        stop | continue) ;;
        *) echo "ERROR: HOOK_ERROR='${HOOK_ERROR}' unknown (stop|continue)" >&2; exit 1 ;;
    esac
    [[ -d "${dir}" ]] || exit 0
    shopt -s nullglob
    local files=("${dir}"/*)
    [[ ${#files[@]} -gt 0 ]] || exit 0

    echo ""
    echo "Executing user defined scripts"
    for f in "${files[@]}"; do
        rc=0
        run_hook "${f}" || rc=$?
        if [[ "${rc}" -ne 0 ]]; then
            echo "ORADBA: ERROR: hook ${f} failed with exit code ${rc}" >&2
            failed=$((failed + 1))
            if [[ "${HOOK_ERROR:-stop}" == "stop" ]]; then
                echo "ORADBA: ERROR: HOOK_ERROR=stop - remaining hooks in ${dir} not run" >&2
                exit 1
            fi
        fi
        echo ""
    done
    echo "DONE: Executing user defined scripts"
    echo ""
    if [[ "${failed}" -gt 0 ]]; then
        echo "ORADBA: WARNING: ${failed} hook(s) in ${dir} failed (HOOK_ERROR=continue)"
    fi
}

main "$@"
# --- EOF ----------------------------------------------------------------------
