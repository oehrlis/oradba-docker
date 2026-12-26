#!/usr/bin/env bash
# ------------------------------------------------------------------------------
# OraDBA - Oracle Database Infrastructure and Security, 5630 Muri, Switzerland
# ------------------------------------------------------------------------------
# Name.......: test_runtime.sh
# Author.....: Stefan Oehrli (oes) stefan.oehrli@oradba.ch
# Editor.....: Stefan Oehrli
# Date.......: 2026-12-14
# Version....: 0.3.0
# Purpose....: Lifecycle test of an image from the outside (docker on the host):
#              create  - empty data directory -> database, setup/ hook, healthy
#              restart - docker stop (clean shutdown in the alert log), start ->
#                        startup/ hook again, setup/ not again, healthy
#              stuck   - stuck archiver (ORA-19809): probe exit 6, not healthy
#              hookfail- a failing startup hook stops the container with the
#                        script name and exit code in the log
#              upgrade - (--from IMAGE) create with IMAGE, start with the image
#                        under test on the same data -> datapatch applied
#              tcps    - (--tcps) create with ENABLE_TCPS=true, tnsping and login
#                        over TCPS, restart -> same certificate, the client
#                        wallet from before still connects; ENABLE_TCPS=false
#                        keeps the endpoint, configTcps.sh disable removes it
# Notes......: Runs on the host (macOS or Linux), needs docker. Each run gets
#              its own directory below --work; it is kept (logs, data) and its
#              path printed - remove it by hand when no longer needed.
# Reference..: https://github.com/oehrlis/oradba-docker
# License....: Apache License Version 2.0, January 2004 as shown
#              at http://www.apache.org/licenses/
# ------------------------------------------------------------------------------
# CHANGE LOG:
# 2026-12-11  oes  Initial release                                    0.1.0
# 2026-12-14  oes  TCPS test (--tcps)                                 0.2.0
# 2026-12-26  oes  Stuck archiver: probe exit 6, healthcheck          0.3.0
# ------------------------------------------------------------------------------
set -euo pipefail
SCRIPT_NAME=$(basename "$0")
IMAGE=""
FROM_IMAGE=""
WORK=".work"
MEMORY="4g"
CREATE_TIMEOUT=2700
START_TIMEOUT=900
STOP_GRACE=120
SID="RT19"
SID_LC="rt19"
PDB="RTPDB1"
DRY_RUN="FALSE"
TCPS="FALSE"
EXTRA_ENV=()
FAILS=0
RUN_DIR=""

log() { echo "$(date '+%H:%M:%S') $*"; }
pass() { log "PASS  $*"; }
fail() { log "FAIL  $*"; FAILS=$((FAILS + 1)); }

# ------------------------------------------------------------------------------
# usage: show script usage
# ------------------------------------------------------------------------------
usage() {
    cat <<EOF
Usage: ${SCRIPT_NAME} --image IMAGE [--from OLD_IMAGE | --tcps] [OPTIONS]

  Create/restart/hook test of IMAGE; with --from also the image change
  OLD_IMAGE -> IMAGE on the same data (datapatch on start).

Options:
  -i, --image IMAGE   Image under test (e.g. oradba/database:19.33-ee)
  -f, --from IMAGE    Older image for the upgrade test (e.g. oradba/database:19.32-ee)
  -t, --tcps          TCPS test (ENABLE_TCPS=true, certificate kept over restarts)
  -w, --work DIR      Parent of the run directory (default: .work)
  -m, --memory SIZE   Container memory (default: 4g)
  -d, --dry-run       Show the plan, start nothing
  -y, --yes           Accepted for the OraDBA flag set (no prompts here)
      --delete        Accepted for the OraDBA flag set (the run directory is kept)
  -h, --help          Show this help and exit
EOF
}

# ------------------------------------------------------------------------------
# Function: wait_for
# Purpose.: Wait until the container is healthy or reports a failed setup
# Args....: $1  container, $2  timeout in seconds
# Returns.: 0 healthy, 1 failed/stopped/timeout
# ------------------------------------------------------------------------------
wait_for() {
    local c="$1" timeout="$2" waited=0 state health
    while ((waited < timeout)); do
        state=$(docker inspect "${c}" --format '{{.State.Status}}')
        health=$(docker inspect "${c}" --format '{{if .State.Health}}{{.State.Health.Status}}{{end}}')
        if [[ "${health}" == "healthy" ]]; then
            log "${c}: healthy after ${waited}s"
            return 0
        fi
        if [[ "${state}" != "running" ]]; then
            log "${c}: ${state} after ${waited}s"
            return 1
        fi
        if grep -q 'WAS NOT SUCCESSFUL' <<<"$(docker logs "${c}" 2>&1)"; then
            log "${c}: setup not successful after ${waited}s"
            return 1
        fi
        if ((waited % 300 == 0)); then log "${c}: ${state}/${health:-none} (${waited}s)"; fi
        sleep 15
        waited=$((waited + 15))
    done
    log "${c}: timeout after ${timeout}s"
    return 1
}

# ------------------------------------------------------------------------------
# Function: run_db
# Purpose.: Start a database container on the run directory
# Args....: $1  container name, $2  image, $3  startup hook directory
# ------------------------------------------------------------------------------
run_db() {
    docker run -d --name "$1" --hostname "$1" --memory "${MEMORY}" \
        -e ORACLE_SID="${SID}" -e ORACLE_PDB="${PDB}" -e ENABLE_ARCHIVELOG=true \
        "${EXTRA_ENV[@]+"${EXTRA_ENV[@]}"}" \
        -v "${RUN_DIR}/secret:/run/secrets/oracle_pwd:ro" \
        -v "${RUN_DIR}/data:/opt/oracle/oradata" \
        -v "${RUN_DIR}/setup:/opt/oracle/scripts/setup:ro" \
        -v "${RUN_DIR}/$3:/opt/oracle/scripts/startup:ro" \
        "$2" >/dev/null
}

# ------------------------------------------------------------------------------
# Function: sql
# Purpose.: One query as SYSDBA in the container, value only
# Args....: $1  container, $2  SQL (no trailing semicolon)
# ------------------------------------------------------------------------------
sql() {
    docker exec -i -e ORACLE_SID="${SID}" "$1" bash -c 'sqlplus -s / as sysdba' <<EOF
SET HEADING OFF FEEDBACK OFF PAGESIZE 0 VERIFY OFF
$2;
EXIT;
EOF
}

# ------------------------------------------------------------------------------
# Function: stop_check
# Purpose.: docker stop with grace period, keep the alert log, check it for a
#           clean shutdown (no ORA-00600, "Instance shutdown complete")
# Args....: $1  container, $2  label
# ------------------------------------------------------------------------------
stop_check() {
    local c="$1" label="$2" alert="${RUN_DIR}/alert-$2.log" code
    docker stop -t "${STOP_GRACE}" "${c}" >/dev/null
    code=$(docker inspect "${c}" --format '{{.State.ExitCode}}')
    docker logs "${c}" >"${RUN_DIR}/container-${label}.log" 2>&1
    docker cp "${c}:/opt/oracle/diag/rdbms/${SID_LC}/${SID}/trace/alert_${SID}.log" "${alert}" 2>/dev/null || true
    if [[ "${code}" == "0" ]]; then pass "${label}: container exit code 0 after docker stop"; else fail "${label}: exit code ${code} after docker stop"; fi
    if grep -q 'SIGTERM received, shutting down database' "${RUN_DIR}/container-${label}.log"; then pass "${label}: SIGTERM handled"; else fail "${label}: no SIGTERM line"; fi
    if [[ -s "${alert}" ]] && grep -q 'Instance shutdown complete' <<<"$(tail -n 40 "${alert}")"; then
        pass "${label}: clean shutdown in the alert log"
    else
        fail "${label}: no 'Instance shutdown complete' at the end of the alert log"
    fi
    if [[ -s "${alert}" ]] && grep -q 'ORA-00600' "${alert}"; then fail "${label}: ORA-00600 in the alert log"; else pass "${label}: no ORA-00600"; fi
}

# ------------------------------------------------------------------------------
# Function: prepare
# Purpose.: Run directory with password file, setup/ and startup/ hooks
# ------------------------------------------------------------------------------
prepare() {
    RUN_DIR="$(cd "${WORK}" && pwd)/test-runtime-$(date '+%Y%m%d-%H%M%S')"
    mkdir -p "${RUN_DIR}"/{data,setup,startup,startup-fail}
    chmod 0777 "${RUN_DIR}/data"
    printf 'Rt%s_9x\n' "$(openssl rand -hex 5)" >"${RUN_DIR}/secret"
    chmod 0644 "${RUN_DIR}/secret"
    cat >"${RUN_DIR}/setup/01_setup.sql" <<'EOF'
WHENEVER SQLERROR EXIT SQL.SQLCODE
CREATE TABLE system.oradba_rt_setup (ts TIMESTAMP DEFAULT SYSTIMESTAMP);
INSERT INTO system.oradba_rt_setup VALUES (DEFAULT);
COMMIT;
EOF
    cat >"${RUN_DIR}/startup/01_startup.sh" <<'EOF'
#!/usr/bin/env bash
set -euo pipefail
date -Iseconds >>/opt/oracle/oradata/startup_hook.log
EOF
    cp "${RUN_DIR}/startup/01_startup.sh" "${RUN_DIR}/startup-fail/"
    printf '#!/usr/bin/env bash\necho "failing on purpose"\nexit 3\n' >"${RUN_DIR}/startup-fail/02_fail.sh"
    log "run directory ${RUN_DIR}"
}

# ------------------------------------------------------------------------------
# Function: cleanup
# Purpose.: Remove the containers of this test mode (the run directory stays);
#           only its own names, so runtime, upgrade and TCPS tests can run at
#           the same time
# ------------------------------------------------------------------------------
cleanup() {
    local c names
    if [[ -n "${FROM_IMAGE}" ]]; then
        names="rt-upgrade-old rt-upgrade-new"
    elif [[ "${TCPS}" == "TRUE" ]]; then
        names="rt-tcps rt-tcps-restart rt-tcps-off"
    else
        names="rt-create rt-restart rt-hookfail"
    fi
    for c in ${names}; do
        docker rm -f "${c}" >/dev/null 2>&1 || true
    done
}

# ------------------------------------------------------------------------------
# Function: test_create
# Purpose.: Create on an empty data directory (FROM_IMAGE if upgrade test)
# ------------------------------------------------------------------------------
test_create() {
    local img="$1" name="$2" t0=${SECONDS}
    log "create: ${img} on an empty data directory (dbt create, about 20 min on arm64)"
    run_db "${name}" "${img}" startup
    if wait_for "${name}" "${CREATE_TIMEOUT}"; then pass "create: healthy ($((SECONDS - t0))s)"; else fail "create: not healthy"; docker logs "${name}" >"${RUN_DIR}/container-create.log" 2>&1; return 1; fi
    if [[ -f "${RUN_DIR}/data/.${SID}.created" ]]; then pass "create: marker .${SID}.created"; else fail "create: no marker"; fi
    if [[ -d "${RUN_DIR}/data/dbconfig/${SID}" ]]; then pass "create: dbconfig/${SID}"; else fail "create: no dbconfig/${SID}"; fi
    if [[ "$(sql "${name}" 'SELECT COUNT(*) FROM system.oradba_rt_setup' | tr -d '[:space:]')" == "1" ]]; then pass "create: setup/ hook ran once"; else fail "create: setup/ hook result missing"; fi
    if [[ -s "${RUN_DIR}/data/startup_hook.log" ]]; then pass "create: startup/ hook ran"; else fail "create: startup/ hook did not run"; fi
    if [[ "$(sql "${name}" "SELECT COUNT(*) FROM dba_registry WHERE status NOT IN ('VALID', 'OPTION OFF')" | tr -d '[:space:]')" == "0" ]]; then pass "create: all components VALID"; else fail "create: invalid components"; fi
    # shellcheck disable=SC2016  # literal v$database, expanded by nobody
    if [[ "$(sql "${name}" 'SELECT log_mode FROM v$database' | tr -d '[:space:]')" == "ARCHIVELOG" ]]; then pass "create: ARCHIVELOG (ENABLE_ARCHIVELOG=true)"; else fail "create: not in ARCHIVELOG mode"; fi
    if [[ "$(sql "${name}" "SELECT open_mode FROM v\$pdbs WHERE name = '${PDB}'" | tr -d '[:space:]')" == "READWRITE" ]]; then pass "create: PDB ${PDB} READ WRITE"; else fail "create: PDB ${PDB} not open"; fi
}

# ------------------------------------------------------------------------------
# Function: probe_rc
# Purpose.: Exit code of the image probe or the healthcheck in a container
# Args....: $1  container, $2  script variable (CHECK_DB_FILE|CHECK_DB_LOCK_FILE)
# ------------------------------------------------------------------------------
probe_rc() {
    local rc=0
    docker exec "$1" bash -c "\"\$ORACLE_BASE/\$$2\" >/dev/null 2>&1" || rc=$?
    echo "${rc}"
}

# ------------------------------------------------------------------------------
# Function: test_stuck_archiver
# Purpose.: Archiver stuck (recovery area limit below usage, ORA-19809): the
#           probe returns 6 (oradba status --check, oradba issue 246), the
#           healthcheck is not 0; limit back -> both 0 again
# Args....: $1  container (running, healthy, ARCHIVELOG)
# ------------------------------------------------------------------------------
test_stuck_archiver() {
    local c="$1" orig used rc="" w=0
    orig=$(sql "${c}" "SELECT value FROM v\$parameter WHERE name = 'db_recovery_file_dest_size'" | tr -d '[:space:]')
    used=$(sql "${c}" "SELECT CEIL((space_used - space_reclaimable) / 1048576) FROM v\$recovery_file_dest" | tr -d '[:space:]')
    if [[ ! "${orig}" =~ ^[0-9]+$ || ! "${used}" =~ ^[0-9]+$ ]]; then
        fail "stuck archiver: recovery area values not readable (size '${orig}', used '${used}')"
        return 1
    fi
    log "stuck archiver: limit below usage (${used} MB used), forced log switches"
    sql "${c}" "ALTER SYSTEM SET db_recovery_file_dest_size = $((used > 51 ? used - 50 : 1))M SCOPE=MEMORY" >/dev/null
    for _ in 1 2 3 4; do
        docker exec -d -e ORACLE_SID="${SID}" "${c}" bash -c "echo 'ALTER SYSTEM SWITCH LOGFILE;' | sqlplus -s / as sysdba" >/dev/null
    done
    while ((w < 180)); do
        rc=$(probe_rc "${c}" CHECK_DB_FILE)
        [[ "${rc}" == "6" ]] && break
        sleep 5
        w=$((w + 5))
    done
    if [[ "${rc}" == "6" ]]; then pass "stuck archiver: probe exit 6 after ${w}s"; else fail "stuck archiver: probe exit '${rc}', expected 6"; fi
    if [[ "$(probe_rc "${c}" CHECK_DB_LOCK_FILE)" != "0" ]]; then pass "stuck archiver: healthcheck not healthy"; else fail "stuck archiver: healthcheck still 0"; fi
    sql "${c}" "ALTER SYSTEM SET db_recovery_file_dest_size = ${orig} SCOPE=MEMORY" >/dev/null || true
    w=0
    while ((w < 120)); do
        [[ "$(probe_rc "${c}" CHECK_DB_FILE)" == "0" ]] && break
        sleep 5
        w=$((w + 5))
    done
    if ((w < 120)); then pass "stuck archiver: limit restored, probe 0 again after ${w}s"; else fail "stuck archiver: probe not 0 after restoring the limit"; fi
}

# ------------------------------------------------------------------------------
# Function: test_restart
# Purpose.: Stop the created container, start a new one on the same data
# ------------------------------------------------------------------------------
test_restart() {
    local t0
    stop_check rt-create create
    log "restart: new container on the existing data"
    t0=${SECONDS}
    run_db rt-restart "${IMAGE}" startup
    if wait_for rt-restart "${START_TIMEOUT}"; then pass "restart: healthy ($((SECONDS - t0))s)"; else fail "restart: not healthy"; return 1; fi
    if [[ "$(wc -l <"${RUN_DIR}/data/startup_hook.log" | tr -d ' ')" == "2" ]]; then pass "restart: startup/ hook ran again"; else fail "restart: startup/ hook count not 2"; fi
    if [[ "$(sql rt-restart 'SELECT COUNT(*) FROM system.oradba_rt_setup' | tr -d '[:space:]')" == "1" ]]; then pass "restart: setup/ hook not run again"; else fail "restart: setup/ hook ran again"; fi
    if grep -q 'exists - starting it' <<<"$(docker logs rt-restart 2>&1)"; then pass "restart: start path (no create)"; else fail "restart: no start path line"; fi
    test_stuck_archiver rt-restart || true
    stop_check rt-restart restart
}

# ------------------------------------------------------------------------------
# Function: test_hookfail
# Purpose.: A failing startup hook stops the container with name and exit code
# ------------------------------------------------------------------------------
test_hookfail() {
    local log_file="${RUN_DIR}/container-hookfail.log" waited=0
    log "hookfail: startup hook exits 3"
    run_db rt-hookfail "${IMAGE}" startup-fail
    while [[ "$(docker inspect rt-hookfail --format '{{.State.Status}}')" == "running" ]] && ((waited < START_TIMEOUT)); do
        sleep 10
        waited=$((waited + 10))
    done
    docker logs rt-hookfail >"${log_file}" 2>&1
    if [[ "$(docker inspect rt-hookfail --format '{{.State.Status}} {{.State.ExitCode}}')" == "exited 1" ]]; then pass "hookfail: container exited with 1"; else fail "hookfail: container not exited with 1"; fi
    if grep -q 'hook .*02_fail.sh failed with exit code 3' "${log_file}"; then pass "hookfail: log names script and exit code"; else fail "hookfail: script/exit code not in the log"; fi
    if grep -q 'WAS NOT SUCCESSFUL' "${log_file}"; then pass "hookfail: Oracle error banner"; else fail "hookfail: no error banner"; fi
}

# ------------------------------------------------------------------------------
# Function: test_upgrade
# Purpose.: FROM_IMAGE created the data (test_create); stop it and start the
#           image under test on the same data - datapatch must run on start
# ------------------------------------------------------------------------------
test_upgrade() {
    local t0 ru
    stop_check rt-upgrade-old upgrade-old
    ru=$(docker image inspect "${IMAGE}" --format '{{index .Config.Labels "org.opencontainers.image.version"}}')
    log "upgrade: ${FROM_IMAGE} -> ${IMAGE} (RU ${ru}) on the same data"
    t0=${SECONDS}
    run_db rt-upgrade-new "${IMAGE}" startup
    if wait_for rt-upgrade-new "${START_TIMEOUT}"; then pass "upgrade: healthy ($((SECONDS - t0))s)"; else fail "upgrade: not healthy"; docker logs rt-upgrade-new >"${RUN_DIR}/container-upgrade.log" 2>&1; return 1; fi
    if [[ "$(sql rt-upgrade-new "SELECT COUNT(*) FROM dba_registry_sqlpatch WHERE action = 'APPLY' AND status = 'SUCCESS' AND description LIKE '%${ru}.%'" | tr -d '[:space:]')" -gt 0 ]]; then
        pass "upgrade: datapatch applied RU ${ru} (dba_registry_sqlpatch)"
    else
        fail "upgrade: RU ${ru} not in dba_registry_sqlpatch"
    fi
    if docker exec rt-upgrade-new bash -c "oradba_datapatch.sh --check --sid ${SID}" >"${RUN_DIR}/datapatch-check.log" 2>&1; then
        pass "upgrade: oradba_datapatch.sh --check clean (exit 0)"
    else
        fail "upgrade: datapatch --check not clean (${RUN_DIR}/datapatch-check.log)"
    fi
    stop_check rt-upgrade-new upgrade-new
}

# ------------------------------------------------------------------------------
# Function: tcps_sql
# Purpose.: One query as SYSTEM over TCPS with a client wallet directory in the
#           container (its sqlnet.ora points to ./, so the query runs there)
# Args....: $1  container, $2  client wallet directory, $3  SQL
# ------------------------------------------------------------------------------
tcps_sql() {
    local pwd
    pwd=$(<"${RUN_DIR}/secret")
    docker exec -i "$1" bash -c "cd '$2' && TNS_ADMIN='$2' sqlplus -s -L 'system/${pwd}@${PDB}'" <<EOF
SET HEADING OFF FEEDBACK OFF PAGESIZE 0 VERIFY OFF
$3;
EXIT;
EOF
}

# ------------------------------------------------------------------------------
# Function: tcps_fingerprint
# Purpose.: SHA256 fingerprint of the server certificate (oradba_tcps.info)
# ------------------------------------------------------------------------------
tcps_fingerprint() {
    sed -n 's/^fingerprint=//p' "${RUN_DIR}/data/dbconfig/${SID}/.tls-wallet/oradba_tcps.info" 2>/dev/null || true
}

# ------------------------------------------------------------------------------
# Function: tcps_login
# Purpose.: tnsping and a login over TCPS, the session must report tcps
# Args....: $1  container, $2  client wallet directory, $3  label
# ------------------------------------------------------------------------------
tcps_login() {
    local c="$1" dir="$2" label="$3" proto
    if docker exec "${c}" bash -c "cd '${dir}' && TNS_ADMIN='${dir}' tnsping ${PDB}" >"${RUN_DIR}/tnsping-${label}.log" 2>&1; then
        pass "${label}: tnsping ${PDB} over TCPS"
    else
        fail "${label}: tnsping ${PDB} over TCPS (${RUN_DIR}/tnsping-${label}.log)"
    fi
    proto=$(tcps_sql "${c}" "${dir}" "SELECT sys_context('USERENV', 'NETWORK_PROTOCOL') FROM dual" 2>&1 || true)
    proto="${proto//[[:space:]]/}"
    if [[ "${proto,,}" == "tcps" ]]; then pass "${label}: login as SYSTEM over TCPS (NETWORK_PROTOCOL=tcps)"; else fail "${label}: TCPS login (got: ${proto:0:200})"; fi
}

# ------------------------------------------------------------------------------
# Function: test_tcps
# Purpose.: ENABLE_TCPS=true on create, restart keeps the certificate and the
#           old client wallet still connects; ENABLE_TCPS=false keeps the
#           endpoint with a log line; configTcps.sh disable removes it
# ------------------------------------------------------------------------------
test_tcps() {
    local cw="/opt/oracle/oradata/clientWallet/${SID}" fp1 fp2 t0 lsnr
    if grep -q 'TCPS on port 2484, certificate new' <<<"$(docker logs rt-tcps 2>&1)"; then pass "tcps: create built a new certificate"; else fail "tcps: no 'certificate new' line"; fi
    if [[ -s "${RUN_DIR}/data/dbconfig/${SID}/.tls-wallet/cwallet.sso" && -s "${RUN_DIR}/data/clientWallet/${SID}/cwallet.sso" ]]; then
        pass "tcps: server and client wallet in oradata"
    else
        fail "tcps: wallets missing in oradata"
    fi
    tcps_login rt-tcps "${cw}" "tcps-create"
    fp1=$(tcps_fingerprint)
    # copy of the client wallet as a client keeps it; inside the bind mount, so
    # the oracle user can read it (docker cp keeps the host owner, wallet 0600)
    cp -R "${RUN_DIR}/data/clientWallet/${SID}" "${RUN_DIR}/data/client-before"
    stop_check rt-tcps tcps-create

    log "tcps: restart with ENABLE_TCPS=true on the same data"
    t0=${SECONDS}
    run_db rt-tcps-restart "${IMAGE}" startup
    if wait_for rt-tcps-restart "${START_TIMEOUT}"; then pass "tcps restart: healthy ($((SECONDS - t0))s)"; else fail "tcps restart: not healthy"; docker logs rt-tcps-restart >"${RUN_DIR}/container-tcps-restart.log" 2>&1; return 1; fi
    if grep -q 'TCPS on port 2484, certificate kept' <<<"$(docker logs rt-tcps-restart 2>&1)"; then pass "tcps restart: certificate kept (log)"; else fail "tcps restart: no 'certificate kept' line"; fi
    fp2=$(tcps_fingerprint)
    if [[ -n "${fp1}" && "${fp1}" == "${fp2}" ]]; then pass "tcps restart: same SHA256 fingerprint ${fp1:0:23}..."; else fail "tcps restart: fingerprint changed ('${fp1}' -> '${fp2}')"; fi
    tcps_login rt-tcps-restart /opt/oracle/oradata/client-before "tcps-restart-old-wallet"
    stop_check rt-tcps-restart tcps-restart

    log "tcps: start with ENABLE_TCPS=false - endpoint stays, then configTcps.sh disable"
    EXTRA_ENV=(-e ENABLE_TCPS=false)
    t0=${SECONDS}
    run_db rt-tcps-off "${IMAGE}" startup
    if wait_for rt-tcps-off "${START_TIMEOUT}"; then pass "tcps off: healthy ($((SECONDS - t0))s)"; else fail "tcps off: not healthy"; return 1; fi
    if grep -q 'TCPS endpoint from an earlier start stays configured' <<<"$(docker logs rt-tcps-off 2>&1)"; then pass "tcps off: log says the endpoint stays"; else fail "tcps off: no 'stays configured' line"; fi
    tcps_login rt-tcps-off "${cw}" "tcps-off"
    if docker exec rt-tcps-off bash -c '"$ORACLE_BASE/$CONFIG_TCPS_FILE" disable' >"${RUN_DIR}/tcps-disable.log" 2>&1; then pass "tcps off: configTcps.sh disable"; else fail "tcps off: configTcps.sh disable (${RUN_DIR}/tcps-disable.log)"; fi
    lsnr=$(docker exec rt-tcps-off lsnrctl status 2>&1 || true)
    if grep -qi 'PROTOCOL=tcps' <<<"${lsnr}"; then fail "tcps off: listener still on TCPS after disable"; else pass "tcps off: listener without TCPS after disable"; fi
    if [[ ! -e "${RUN_DIR}/data/dbconfig/${SID}/.tls-wallet" ]]; then pass "tcps off: server wallet removed"; else fail "tcps off: server wallet still there"; fi
    if [[ "$(sql rt-tcps-off 'SELECT 1 FROM dual' | tr -d '[:space:]')" == "1" ]]; then pass "tcps off: database still open"; else fail "tcps off: database not reachable"; fi
    stop_check rt-tcps-off tcps-off
}

# ------------------------------------------------------------------------------
# main
# ------------------------------------------------------------------------------
main() {
    while [[ $# -gt 0 ]]; do
        case "$1" in
            -i | --image) IMAGE="${2:-}"; shift 2 ;;
            -f | --from) FROM_IMAGE="${2:-}"; shift 2 ;;
            -t | --tcps) TCPS="TRUE"; shift ;;
            -w | --work) WORK="${2:-}"; shift 2 ;;
            -m | --memory) MEMORY="${2:-}"; shift 2 ;;
            -d | --dry-run) DRY_RUN="TRUE"; shift ;;
            -y | --yes | --delete) shift ;;
            -h | --help) usage; exit 0 ;;
            *) echo "ERROR: Unknown option $1" >&2; usage >&2; exit 1 ;;
        esac
    done
    [[ -n "${IMAGE}" ]] || { echo "ERROR: --image missing" >&2; usage >&2; exit 1; }
    if [[ -n "${FROM_IMAGE}" && "${TCPS}" == "TRUE" ]]; then
        echo "ERROR: --from and --tcps are separate tests" >&2
        exit 1
    fi
    docker image inspect "${IMAGE}" >/dev/null 2>&1 || { echo "ERROR: image ${IMAGE} not found" >&2; exit 1; }
    if [[ -n "${FROM_IMAGE}" ]]; then
        docker image inspect "${FROM_IMAGE}" >/dev/null 2>&1 || { echo "ERROR: image ${FROM_IMAGE} not found" >&2; exit 1; }
    fi
    if [[ "${DRY_RUN}" == "TRUE" ]]; then
        log "dry run: ${FROM_IMAGE:+upgrade ${FROM_IMAGE} -> }${IMAGE}, work ${WORK}, memory ${MEMORY}"
        exit 0
    fi
    mkdir -p "${WORK}"
    cleanup
    trap cleanup EXIT
    prepare
    if [[ -n "${FROM_IMAGE}" ]]; then
        if test_create "${FROM_IMAGE}" rt-upgrade-old; then test_upgrade || true; fi
    elif [[ "${TCPS}" == "TRUE" ]]; then
        EXTRA_ENV=(-e ENABLE_TCPS=true)
        if test_create "${IMAGE}" rt-tcps; then test_tcps || true; fi
    else
        if test_create "${IMAGE}" rt-create; then
            test_restart || true
            test_hookfail
        fi
    fi
    echo "----"
    log "run directory (kept): ${RUN_DIR}"
    if [[ "${FAILS}" -eq 0 ]]; then
        log "RESULT: all runtime checks passed"
    else
        log "RESULT: ${FAILS} runtime check(s) failed"
        exit 1
    fi
}

main "$@"
# --- EOF ----------------------------------------------------------------------
