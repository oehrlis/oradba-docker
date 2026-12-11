#!/usr/bin/env bash
# ------------------------------------------------------------------------------
# OraDBA - Oracle Database Infrastructure and Security, 5630 Muri, Switzerland
# ------------------------------------------------------------------------------
# Name.......: test_runtime.sh
# Author.....: Stefan Oehrli (oes) stefan.oehrli@oradba.ch
# Editor.....: Stefan Oehrli
# Date.......: 2026-12-11
# Version....: 0.1.0
# Purpose....: Lifecycle test of an image from the outside (docker on the host):
#              create  - empty data directory -> database, setup/ hook, healthy
#              restart - docker stop (clean shutdown in the alert log), start ->
#                        startup/ hook again, setup/ not again, healthy
#              hookfail- a failing startup hook stops the container with the
#                        script name and exit code in the log
#              upgrade - (--from IMAGE) create with IMAGE, start with the image
#                        under test on the same data -> datapatch applied
# Notes......: Runs on the host (macOS or Linux), needs docker. Each run gets
#              its own directory below --work; it is kept (logs, data) and its
#              path printed - remove it by hand when no longer needed.
# Reference..: https://github.com/oehrlis/oradba-docker
# License....: Apache License Version 2.0, January 2004 as shown
#              at http://www.apache.org/licenses/
# ------------------------------------------------------------------------------
# CHANGE LOG:
# 2026-12-11  oes  Initial release                                    0.1.0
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
Usage: ${SCRIPT_NAME} --image IMAGE [--from OLD_IMAGE] [OPTIONS]

  Create/restart/hook test of IMAGE; with --from also the image change
  OLD_IMAGE -> IMAGE on the same data (datapatch on start).

Options:
  -i, --image IMAGE   Image under test (e.g. oradba/database:19.33-ee)
  -f, --from IMAGE    Older image for the upgrade test (e.g. oradba/database:19.32-ee)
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
# Purpose.: Remove the test containers (the run directory stays)
# ------------------------------------------------------------------------------
cleanup() {
    local c
    for c in rt-create rt-restart rt-hookfail rt-upgrade-old rt-upgrade-new; do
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
# main
# ------------------------------------------------------------------------------
main() {
    while [[ $# -gt 0 ]]; do
        case "$1" in
            -i | --image) IMAGE="${2:-}"; shift 2 ;;
            -f | --from) FROM_IMAGE="${2:-}"; shift 2 ;;
            -w | --work) WORK="${2:-}"; shift 2 ;;
            -m | --memory) MEMORY="${2:-}"; shift 2 ;;
            -d | --dry-run) DRY_RUN="TRUE"; shift ;;
            -y | --yes | --delete) shift ;;
            -h | --help) usage; exit 0 ;;
            *) echo "ERROR: Unknown option $1" >&2; usage >&2; exit 1 ;;
        esac
    done
    [[ -n "${IMAGE}" ]] || { echo "ERROR: --image missing" >&2; usage >&2; exit 1; }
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
