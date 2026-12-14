#!/usr/bin/env bash
# ------------------------------------------------------------------------------
# OraDBA - Oracle Database Infrastructure and Security, 5630 Muri, Switzerland
# ------------------------------------------------------------------------------
# Name.......: check_image.sh
# Author.....: Stefan Oehrli (oes) stefan.oehrli@oradba.ch
# Editor.....: Stefan Oehrli
# Date.......: 2026-12-11
# Version....: 0.2.0
# Purpose....: Verify a built image from inside: RU and patches, Unified Auditing
#              linked, root scripts run, and no build leftovers (Java, AutoUpgrade,
#              keystore, zips, compilers) in the final image.
# Notes......: "make test" mounts this script read-only and runs it as oracle:
#              docker run --rm -v ./database/build/check_image.sh:/tmp/c.sh:ro IMAGE bash /tmp/c.sh 19.33
# Reference..: https://github.com/oehrlis/oradba-docker
# License....: Apache License Version 2.0, January 2004 as shown
#              at http://www.apache.org/licenses/
# ------------------------------------------------------------------------------
# CHANGE LOG:
# 2026-12-02  oes  Initial release                                    0.1.0
# 2026-12-11  oes  Runtime checks (oradba, entrypoint, healthcheck)  0.2.0
# ------------------------------------------------------------------------------
set -euo pipefail
SCRIPT_NAME=$(basename "$0")
ORACLE_HOME="${ORACLE_HOME:-/opt/oracle/product/19c/dbhome_1}"
EXPECT_RU="${1:-}"
FAILS=0

pass() { echo "PASS  $*"; }
fail() { echo "FAIL  $*"; FAILS=$((FAILS + 1)); }

# ------------------------------------------------------------------------------
# Function: check
# Purpose.: Record a named check from a command's exit code
# Args....: $1  description, $2.. command
# Returns.: 0 always (failures are counted)
# ------------------------------------------------------------------------------
check() {
    local desc="$1"
    shift
    if "$@" >/dev/null 2>&1; then pass "${desc}"; else fail "${desc}"; fi
}

# ------------------------------------------------------------------------------
# Function: absent
# Purpose.: Pass if a command is not found in PATH
# Args....: $1  command name
# ------------------------------------------------------------------------------
absent() {
    if command -v "$1" >/dev/null 2>&1; then fail "no $1 in the image ($(command -v "$1"))"; else pass "no $1 in the image"; fi
}

main() {
    case "${1:-}" in -h|--help) echo "Usage: ${SCRIPT_NAME} <expected RU, e.g. 19.33>"; exit 0 ;; esac
    [[ -n "${EXPECT_RU}" ]] || { echo "ERROR: expected RU argument missing" >&2; exit 1; }
    local sqlplus_v patches libs leftovers
    sqlplus_v=$("${ORACLE_HOME}/bin/sqlplus" -v 2>&1 || true)
    if grep -q "Version ${EXPECT_RU}\." <<<"${sqlplus_v}"; then pass "sqlplus ${EXPECT_RU}"; else fail "sqlplus ${EXPECT_RU} (got: ${sqlplus_v//$'\n'/ })"; fi
    patches=$("${ORACLE_HOME}/OPatch/opatch" lspatches 2>&1 || true)
    if grep -q "Database Release Update : ${EXPECT_RU}\." <<<"${patches}"; then pass "RU ${EXPECT_RU} in lspatches"; else fail "RU ${EXPECT_RU} in lspatches"; fi
    if grep -q "OJVM RELEASE UPDATE" <<<"${patches}"; then pass "OJVM in lspatches"; else fail "OJVM in lspatches"; fi
    libs=$(ar -t "${ORACLE_HOME}/rdbms/lib/libknlopt.a" 2>/dev/null || true)
    if grep -q '^kzaiang\.o$' <<<"${libs}"; then pass "Unified Auditing pure mode linked"; else fail "Unified Auditing pure mode linked"; fi
    check "root.sh ran (/etc/oratab present)" test -f /etc/oratab
    check "orainstRoot.sh ran (/etc/oraInst.loc present)" test -f /etc/oraInst.loc
    check "build-info present" test -s /opt/oracle/build-info/build.env
    check "oracle UID 54321" test "$(id -u oracle)" = 54321
    check "data directory /opt/oracle/oradata" test -d /opt/oracle/oradata
    check "hook directories setup/ and startup/" test -d /opt/oracle/scripts/setup -a -d /opt/oracle/scripts/startup
    # runtime: oradba lifecycle scripts and the Oracle image interface
    check "oradba installed (oradba_dbca/dbctl/datapatch)" test -x /opt/oracle/local/oradba/bin/oradba_dbca.sh -a \
        -x /opt/oracle/local/oradba/bin/oradba_dbctl.sh -a -x /opt/oracle/local/oradba/bin/oradba_datapatch.sh
    check "ORADBA_LOG writable" test -w "${ORADBA_LOG:-/nonexistent}"
    local f
    for f in runOracle.sh runUserScripts.sh checkDBStatus.sh checkDBLockStatus.sh setPassword.sh startUp.sh shutDown.sh configTcps.sh; do
        check "runtime ${f}" test -x "/opt/oracle/${f}"
    done
    check "/docker-entrypoint-initdb.d -> /opt/oracle/scripts" test "$(readlink /docker-entrypoint-initdb.d)" = /opt/oracle/scripts
    check "runOracle.sh --dry-run (empty oradata -> create plan)" /opt/oracle/runOracle.sh --dry-run
    check "unknown AUTO_DATAPATCH value is an error" bash -c '! AUTO_DATAPATCH=maybe /opt/oracle/runOracle.sh --dry-run'
    check "unknown ENABLE_TCPS value is an error" bash -c '! ENABLE_TCPS=maybe /opt/oracle/runOracle.sh --dry-run'
    check "TCPS_PORT 1521 is an error" bash -c '! ENABLE_TCPS=true TCPS_PORT=1521 /opt/oracle/runOracle.sh --dry-run'
    check "orapki for the TCPS wallet" test -x "${ORACLE_HOME}/bin/orapki"
    check "healthcheck unhealthy without a database" bash -c '! /opt/oracle/checkDBLockStatus.sh'
    absent java
    absent expect
    # gcc/make/binutils are dependencies of the Oracle preinstall RPM (and needed
    # for a runtime relink) - allowed only if nothing else pulls them in
    local gcc_users
    gcc_users=$(rpm -q --whatrequires gcc 2>/dev/null || true)
    if [[ "${gcc_users}" == oracle-*-preinstall-* || "${gcc_users}" == *"no package requires"* ]]; then
        pass "gcc only as preinstall RPM dependency (${gcc_users%%$'\n'*})"
    else
        fail "gcc required by: ${gcc_users//$'\n'/ }"
    fi
    check "no odb_autoupgrade engine" test ! -e /opt/oracle/local/odb_autoupgrade
    check "no /stage directory" test ! -e /stage
    check "no .patch_storage" test ! -e "${ORACLE_HOME}/.patch_storage"
    leftovers=$(find / -xdev \( -name 'ewallet.p12' -o -name 'cwallet.sso' -o -name '*_db_home.zip' -o -name 'p*_Linux-*.zip' -o -name 'autoupgrade_patching*.log' \) \
        -not -path "${ORACLE_HOME}/*" 2>/dev/null || true)
    if [[ -z "${leftovers}" ]]; then pass "no keystore, patch zips or AutoUpgrade logs outside the home"; else fail "build leftovers: ${leftovers//$'\n'/ }"; fi
    echo "----"
    if [[ "${FAILS}" -eq 0 ]]; then echo "RESULT: all checks passed"; else echo "RESULT: ${FAILS} check(s) failed"; exit 1; fi
}

main "$@"
# --- EOF ----------------------------------------------------------------------
