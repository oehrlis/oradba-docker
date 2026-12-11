#!/usr/bin/env bash
# ------------------------------------------------------------------------------
# OraDBA - Oracle Database Infrastructure and Security, 5630 Muri, Switzerland
# ------------------------------------------------------------------------------
# Name.......: setPassword.sh
# Author.....: Stefan Oehrli (oes) stefan.oehrli@oradba.ch
# Editor.....: Stefan Oehrli
# Date.......: 2026-12-11
# Version....: 0.1.0
# Purpose....: Set the password of SYS, SYSTEM and PDBADMIN (all PDBs), like the
#              Oracle images: docker exec <c> ./setPassword.sh <password>
# Notes......: The argument form is Oracle's interface and shows in ps; prefer
#              --stdin: echo "$pwd" | docker exec -i <c> ./setPassword.sh --stdin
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
    local pwd="" sid
    case "${1:-}" in
        -h | --help | "") echo "Usage: ${SCRIPT_NAME} <password> | --stdin"; [[ -n "${1:-}" ]]; exit $? ;;
        --stdin) IFS= read -r pwd ;;
        *) pwd="$1" ;;
    esac
    [[ -n "${pwd}" ]] || { echo "ERROR: empty password" >&2; exit 1; }
    if [[ "${pwd}" == *'"'* ]]; then
        echo "ERROR: the password must not contain a double quote" >&2
        exit 1
    fi
    sid=$(rt_sid)
    [[ -n "${sid}" ]] || { echo "ERROR: no ORACLE_SID and no oratab entry" >&2; exit 1; }
    # password via a quoted heredoc with placeholder - never in argv of sqlplus;
    # quoted replacement, so an & in the password stays literal (bash 5.2)
    local sql
    sql=$(cat <<'EOF'
WHENEVER SQLERROR EXIT FAILURE
ALTER USER SYS IDENTIFIED BY "###PWD###";
ALTER USER SYSTEM IDENTIFIED BY "###PWD###";
BEGIN
  FOR p IN (SELECT name FROM v$pdbs WHERE name <> 'PDB$SEED' AND open_mode = 'READ WRITE') LOOP
    EXECUTE IMMEDIATE 'ALTER SESSION SET CONTAINER = "' || p.name || '"';
    FOR u IN (SELECT username FROM dba_users WHERE username = 'PDBADMIN') LOOP
      EXECUTE IMMEDIATE 'ALTER USER PDBADMIN IDENTIFIED BY "###PWD###"';
    END LOOP;
  END LOOP;
END;
/
exit;
EOF
)
    printf '%s\n' "${sql//'###PWD###'/"${pwd}"}" | ORACLE_SID="${sid}" sqlplus -s / as sysdba
}

main "$@"
# --- EOF ----------------------------------------------------------------------
