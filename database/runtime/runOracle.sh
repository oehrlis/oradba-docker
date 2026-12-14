#!/usr/bin/env bash
# ------------------------------------------------------------------------------
# OraDBA - Oracle Database Infrastructure and Security, 5630 Muri, Switzerland
# ------------------------------------------------------------------------------
# Name.......: runOracle.sh
# Author.....: Stefan Oehrli (oes) stefan.oehrli@oradba.ch
# Editor.....: Stefan Oehrli
# Date.......: 2026-12-14
# Version....: 0.2.0
# Purpose....: Container entrypoint (PID 1) with the interface of the Oracle
#              Database images: empty oradata -> create the database and run
#              setup/ hooks, existing oradata -> start it (plus datapatch after
#              an image change), startup/ hooks, then tail the alert log.
#              SIGTERM/SIGINT shut the database down cleanly.
# Notes......: The work is done by the oradba lifecycle scripts (oradba_dbca.sh,
#              oradba_dbctl.sh, oradba_datapatch.sh); this is only the glue.
#              Log lines, markers, locks and exit codes as Oracle EE 19c.
#              Bash as PID 1 waits on its children and reaps orphans - a PID 1
#              without reaping lets SHUTDOWN IMMEDIATE end in ORA-00600.
# Reference..: https://github.com/oehrlis/oradba-docker
# License....: Apache License Version 2.0, January 2004 as shown
#              at http://www.apache.org/licenses/
# ------------------------------------------------------------------------------
# CHANGE LOG:
# 2026-12-11  oes  Initial release                                    0.1.0
# 2026-12-14  oes  ENABLE_TCPS via configTcps.sh, wallet kept         0.2.0
# ------------------------------------------------------------------------------
set -euo pipefail
SCRIPT_NAME=$(basename "$0")
SCRIPT_DIR=$(cd "$(dirname "$0")" && pwd)
# shellcheck source=oradba_runtime.sh
source "${SCRIPT_DIR}/oradba_runtime.sh"

# ------------------------------------------------------------------------------
# Default Values (Oracle image environment, plus the oradba-docker additions)
# ------------------------------------------------------------------------------
ORACLE_HOME="${ORACLE_HOME:?ORACLE_HOME not set}"
USER_SCRIPTS_FILE="${USER_SCRIPTS_FILE:-runUserScripts.sh}"
TEMPLATE_DIR="${TEMPLATE_DIR:-${ORACLE_BASE}/templates}"
SHUTDOWN_TIMEOUT="${ORADBA_SHUTDOWN_TIMEOUT:-90}"
DRY_RUN="FALSE"
NOWAIT="FALSE"
CREATE_LOCK_PID=""
EXIST_LOCK_PID=""
CHILD_PID=""
TAIL_PID=""
DB_STARTED="FALSE"

# ------------------------------------------------------------------------------
# usage: show script usage
# ------------------------------------------------------------------------------
usage() {
    cat <<EOF
Usage: ${SCRIPT_NAME} [--nowait] [--dry-run] [--help]

  Entrypoint of the oradba database image (CMD). Creates or starts the database
  in ${ORACLE_BASE}/oradata like the Oracle Database images.

Options:
      --nowait    Exit after create/start instead of tailing the alert log
  -d, --dry-run   Validate the environment and show the plan, change nothing
  -y, --yes       Accepted for the OraDBA flag set (no prompts here)
      --delete    Accepted for the OraDBA flag set (nothing is deleted)
  -h, --help      Show this help and exit

Environment (Oracle images):
  ORACLE_SID (ORCLCDB), ORACLE_PDB (ORCLPDB1), ORACLE_PWD or /run/secrets/oracle_pwd,
  ORACLE_CHARACTERSET (AL32UTF8), ENABLE_ARCHIVELOG, ENABLE_FORCE_LOGGING,
  INIT_SGA_SIZE / INIT_PGA_SIZE (MB, both or none)
Environment (oradba-docker):
  AUTO_DATAPATCH  true|false   datapatch on start after an image change (true)
  DB_TEMPLATE     auto|dbt|seed|clone   how to create (auto: clone if an RMAN
                  backup with oradba_clone.info is below ${TEMPLATE_DIR}, else dbt)
  DB_COMPONENTS   minimal|security|full   components of a dbt create (image default)
  HOOK_ERROR      stop|continue   first failing hook stops the container (stop)
  ENABLE_TCPS     true|false   TCPS endpoint on TCPS_PORT (2484) on every start,
                  wallet and certificate kept in oradata (configTcps.sh)
EOF
}

# ------------------------------------------------------------------------------
# Function: banner_error
# Purpose.: The Oracle error banner (labctl.sh waits for "WAS NOT SUCCESSFUL")
# Args....: $1  reason
# ------------------------------------------------------------------------------
banner_error() {
    rt_error "$1"
    echo "#####################################"
    echo "########### E R R O R ###############"
    echo "DATABASE SETUP WAS NOT SUCCESSFUL!"
    echo "Please check output for further info!"
    echo "########### E R R O R ###############"
    echo "#####################################"
}

# ------------------------------------------------------------------------------
# Function: run_child
# Purpose.: Run a command as a background child and wait for it, so SIGTERM is
#           handled at once (bash defers traps while a foreground child runs)
# Args....: $@  command and arguments (stdin is passed through)
# Returns.: exit code of the command
# ------------------------------------------------------------------------------
run_child() {
    local rc=0
    # explicit <&0: an async command would otherwise get /dev/null as stdin
    "$@" <&0 &
    CHILD_PID=$!
    wait "${CHILD_PID}" || rc=$?
    CHILD_PID=""
    return "${rc}"
}

# ------------------------------------------------------------------------------
# Function: stop_database
# Purpose.: Clean shutdown on SIGTERM/SIGINT: database (timeout, then abort by
#           oradba_dbctl.sh), listener, alert log tail, lock holders
# Args....: $1  signal name
# ------------------------------------------------------------------------------
# shellcheck disable=SC2329  # invoked by the TERM/INT traps
stop_database() {
    trap '' TERM INT
    echo "Stopping container."
    echo "$1 received, shutting down database!"
    if [[ -n "${CHILD_PID}" ]]; then
        rt_log "stopping running step (PID ${CHILD_PID})"
        kill "${CHILD_PID}" 2>/dev/null || true
        wait "${CHILD_PID}" 2>/dev/null || true
    fi
    touch "$(rt_lock_file "${ORACLE_SID}" nochk)" 2>/dev/null || true
    if pgrep -f "^ora_pmon_${ORACLE_SID}\$" >/dev/null; then
        "${ORADBA_BIN}/oradba_dbctl.sh" stop --force --timeout "${SHUTDOWN_TIMEOUT}" "${ORACLE_SID}" ||
            rt_error "oradba_dbctl.sh stop returned an error"
    fi
    lsnrctl stop >/dev/null 2>&1 || true
    rm -f "$(rt_lock_file "${ORACLE_SID}" nochk)"
    rt_lock_release "${EXIST_LOCK_PID}"
    rt_lock_release "${CREATE_LOCK_PID}"
    if [[ -n "${TAIL_PID}" ]]; then kill "${TAIL_PID}" 2>/dev/null || true; fi
    rt_log "database ${ORACLE_SID} stopped"
    exit 0
}

# ------------------------------------------------------------------------------
# Function: fail_and_exit
# Purpose.: Report a failed create/start/hook, shut an open instance down and
#           exit non-zero - the container stops with the reason in its log
# Args....: $1  reason
# ------------------------------------------------------------------------------
fail_and_exit() {
    banner_error "$1"
    trap '' TERM INT
    if [[ "${DB_STARTED}" == "TRUE" ]] && pgrep -f "^ora_pmon_${ORACLE_SID}\$" >/dev/null; then
        rt_log "shutting down ${ORACLE_SID} after the error"
        "${ORADBA_BIN}/oradba_dbctl.sh" stop --force --timeout "${SHUTDOWN_TIMEOUT}" "${ORACLE_SID}" || true
    fi
    lsnrctl stop >/dev/null 2>&1 || true
    rt_lock_release "${EXIST_LOCK_PID}"
    rt_lock_release "${CREATE_LOCK_PID}"
    exit 1
}

# ------------------------------------------------------------------------------
# Function: preflight
# Purpose.: Validate and normalize the environment like Oracle's runOracle.sh;
#           unknown switch values are errors
# ------------------------------------------------------------------------------
preflight() {
    local memory=""
    if [[ -r /sys/fs/cgroup/memory.max ]]; then
        memory=$(</sys/fs/cgroup/memory.max)
    elif [[ -r /sys/fs/cgroup/memory/memory.limit_in_bytes ]]; then
        memory=$(</sys/fs/cgroup/memory/memory.limit_in_bytes)
    fi
    memory="${memory:-2147483648}"
    export ALLOCATED_MEMORY=$((${memory/max/2147483648} / 1024 / 1024))
    if [[ "${memory}" != "max" && ${#memory} -lt 11 && "${memory}" -lt 2147483648 ]]; then
        rt_error "The container doesn't have enough memory allocated."
        rt_error "A database container needs at least 2 GB of memory."
        rt_error "You currently only have ${ALLOCATED_MEMORY} MB allocated to the container."
        exit 1
    fi
    if [[ "$(hostname)" == *_* ]]; then
        rt_error "The hostname must not contain any '_'. Your current hostname is '$(hostname)'"
    fi

    export ORACLE_SID="${ORACLE_SID:-ORCLCDB}"
    ORACLE_SID="${ORACLE_SID^^}"
    if [[ "${#ORACLE_SID}" -gt 12 ]]; then
        rt_error "The ORACLE_SID must only be up to 12 characters long."
        exit 1
    fi
    if [[ "${ORACLE_SID}" =~ [^A-Z0-9] ]]; then
        rt_error "The ORACLE_SID must be alphanumeric."
        exit 1
    fi
    export ORACLE_PDB="${ORACLE_PDB:-ORCLPDB1}"
    ORACLE_PDB="${ORACLE_PDB^^}"
    export ORACLE_CHARACTERSET="${ORACLE_CHARACTERSET:-AL32UTF8}"
    if [[ -n "${INIT_SGA_SIZE:-}" && -z "${INIT_PGA_SIZE:-}" ]] || [[ -z "${INIT_SGA_SIZE:-}" && -n "${INIT_PGA_SIZE:-}" ]]; then
        rt_error "Provide both the values, INIT_SGA_SIZE and INIT_PGA_SIZE or neither of them."
        exit 1
    fi

    AUTO_DATAPATCH=$(rt_bool AUTO_DATAPATCH "${AUTO_DATAPATCH:-true}") || exit 1
    DB_TEMPLATE="${DB_TEMPLATE:-auto}"
    case "${DB_TEMPLATE,,}" in
        auto | dbt | seed | clone) DB_TEMPLATE="${DB_TEMPLATE,,}" ;;
        *) rt_error "DB_TEMPLATE='${DB_TEMPLATE}' unknown (auto|dbt|seed|clone)"; exit 1 ;;
    esac
    DB_COMPONENTS="${DB_COMPONENTS:-security}"
    case "${DB_COMPONENTS,,}" in
        minimal | security | full) DB_COMPONENTS="${DB_COMPONENTS,,}" ;;
        *) rt_error "DB_COMPONENTS='${DB_COMPONENTS}' unknown (minimal|security|full)"; exit 1 ;;
    esac
    export HOOK_ERROR="${HOOK_ERROR:-stop}"
    case "${HOOK_ERROR,,}" in
        stop | continue) HOOK_ERROR="${HOOK_ERROR,,}" ;;
        *) rt_error "HOOK_ERROR='${HOOK_ERROR}' unknown (stop|continue)"; exit 1 ;;
    esac
    ENABLE_TCPS=$(rt_bool ENABLE_TCPS "${ENABLE_TCPS:-false}") || exit 1
    export ENABLE_TCPS
    if [[ -n "${TCPS_PORT:-}" ]] && { [[ ! "${TCPS_PORT}" =~ ^[0-9]+$ ]] || [[ "${TCPS_PORT}" == "1521" ]]; }; then
        rt_error "TCPS_PORT='${TCPS_PORT}' is not a usable port (number, not 1521)"
        exit 1
    fi
    # dbca and the lifecycle scripts must not get a umask that hides files
    umask 022
}

# ------------------------------------------------------------------------------
# Function: read_password
# Purpose.: ORACLE_PWD from /run/secrets/oracle_pwd (podman/docker secret) or the
#           environment; on create without one generate it and log it once,
#           like the Oracle images
# Args....: $1  create|start
# ------------------------------------------------------------------------------
read_password() {
    if [[ -r /run/secrets/oracle_pwd ]]; then
        ORACLE_PWD=$(</run/secrets/oracle_pwd)
        ORACLE_PWD="${ORACLE_PWD%%$'\n'*}"
    fi
    ORACLE_PWD="${ORACLE_PWD:-}"
    if [[ -z "${ORACLE_PWD}" && "$1" == "create" ]]; then
        ORACLE_PWD="Or$(openssl rand -hex 6)1"
        echo "ORACLE PASSWORD FOR SYS, SYSTEM AND PDBADMIN: ${ORACLE_PWD}"
    fi
}

# ------------------------------------------------------------------------------
# Function: network_config
# Purpose.: listener.ora and sqlnet.ora like Oracle's createDB.sh (listen on
#           0.0.0.0:1521); tnsnames.ora comes from oradba_dbca.sh --post-config
# ------------------------------------------------------------------------------
network_config() {
    local admin="${ORACLE_HOME}/network/admin"
    mkdir -p "${admin}"
    cat >"${admin}/sqlnet.ora" <<EOF
NAMES.DIRECTORY_PATH= (TNSNAMES, EZCONNECT, HOSTNAME)
DISABLE_OOB=ON
SQLNET.EXPIRE_TIME=3
EOF
    cat >"${admin}/listener.ora" <<EOF
LISTENER =
(DESCRIPTION_LIST =
  (DESCRIPTION =
    (ADDRESS = (PROTOCOL = IPC)(KEY = EXTPROC1))
    (ADDRESS = (PROTOCOL = TCP)(HOST = 0.0.0.0)(PORT = 1521))
  )
)
DEDICATED_THROUGH_BROKER_LISTENER=ON
DIAG_ADR_ENABLED = off
EOF
}

# ------------------------------------------------------------------------------
# Function: config_files
# Purpose.: Files the database needs outside oradata, kept in
#           oradata/dbconfig/<SID> and linked into the home (Oracle pattern)
# ------------------------------------------------------------------------------
config_files() {
    local f
    for f in "dbs/spfile${ORACLE_SID}.ora" "dbs/orapw${ORACLE_SID}" network/admin/sqlnet.ora \
        network/admin/listener.ora network/admin/tnsnames.ora; do
        echo "${f}"
    done
}

# ------------------------------------------------------------------------------
# Function: move_files
# Purpose.: After create: move the config files to dbconfig/<SID>, copy oratab
# ------------------------------------------------------------------------------
move_files() {
    local cfg="${ORACLE_BASE}/oradata/dbconfig/${ORACLE_SID}" f
    mkdir -p "${cfg}"
    while IFS= read -r f; do
        if [[ -f "${ORACLE_HOME}/${f}" && ! -L "${ORACLE_HOME}/${f}" ]]; then
            mv "${ORACLE_HOME}/${f}" "${cfg}/"
        fi
    done < <(config_files)
    cp /etc/oratab "${cfg}/oratab"
    symlink_files
}

# ------------------------------------------------------------------------------
# Function: symlink_files
# Purpose.: Link the config files from dbconfig/<SID> into the home and restore
#           /etc/oratab (the oracle user may write it, not create files in /etc)
# ------------------------------------------------------------------------------
symlink_files() {
    local cfg="${ORACLE_BASE}/oradata/dbconfig/${ORACLE_SID}" f
    while IFS= read -r f; do
        if [[ -e "${cfg}/${f##*/}" && ! -L "${ORACLE_HOME}/${f}" ]]; then
            rm -f "${ORACLE_HOME:?}/${f}"
            ln -s "${cfg}/${f##*/}" "${ORACLE_HOME}/${f}"
        fi
    done < <(config_files)
    if [[ -f "${cfg}/oratab" ]]; then cp "${cfg}/oratab" /etc/oratab; fi
}

# ------------------------------------------------------------------------------
# Function: clean_ipc
# Purpose.: Remove shared memory and semaphores left by a crashed container
# ------------------------------------------------------------------------------
clean_ipc() {
    local id
    for id in $(ipcs -m | awk '/^0x/ {print $2}'); do ipcrm -m "${id}" 2>/dev/null || true; done
    for id in $(ipcs -s | awk '/^0x/ {print $2}'); do ipcrm -s "${id}" 2>/dev/null || true; done
}

# ------------------------------------------------------------------------------
# Function: choose_template
# Purpose.: Template type for the create: DB_TEMPLATE, auto = clone when an
#           RMAN backup of oradba_dbclone.sh is below TEMPLATE_DIR, else dbt
# Output..: "<type> [backup location]"
# ------------------------------------------------------------------------------
choose_template() {
    local info=""
    if [[ "${DB_TEMPLATE}" == "auto" || "${DB_TEMPLATE}" == "clone" ]]; then
        info=$(find "${TEMPLATE_DIR}" -maxdepth 2 -name oradba_clone.info -print -quit 2>/dev/null || true)
    fi
    case "${DB_TEMPLATE}" in
        auto)
            if [[ -n "${info}" ]]; then echo "clone ${info%/*}"; else echo "dbt"; fi
            ;;
        clone)
            if [[ -z "${info}" ]]; then
                rt_error "DB_TEMPLATE=clone but no oradba_clone.info below ${TEMPLATE_DIR}"
                return 1
            fi
            echo "clone ${info%/*}"
            ;;
        *) echo "${DB_TEMPLATE}" ;;
    esac
}

# ------------------------------------------------------------------------------
# Function: post_create_sql
# Purpose.: The rest of Oracle's createDB.sh post steps that oradba_dbca.sh
#           --post-config does not do: OPS$oracle (non-SYSDBA probe user) and
#           the XDB global port
# ------------------------------------------------------------------------------
post_create_sql() {
    sqlplus -s / as sysdba <<'EOF'
WHENEVER SQLERROR EXIT FAILURE
EXEC DBMS_XDB_CONFIG.SETGLOBALPORTENABLED (TRUE);
ALTER SESSION SET "_oracle_script" = true;
CREATE USER OPS$oracle IDENTIFIED EXTERNALLY;
GRANT CREATE SESSION TO OPS$oracle;
GRANT SELECT ON sys.v_$pdbs TO OPS$oracle;
GRANT SELECT ON sys.v_$database TO OPS$oracle;
ALTER USER OPS$oracle SET container_data=all for sys.v_$pdbs container = current;
exit;
EOF
}

# ------------------------------------------------------------------------------
# Function: create_database
# Purpose.: Empty oradata: listener, oradba_dbca.sh, post steps, config files,
#           probe, marker, setup/ hooks. A partial database from an earlier
#           failed create is left in place and stops the container with a hint.
# ------------------------------------------------------------------------------
create_database() {
    local tpl type backup rc=0
    local args=()
    if [[ -d "${ORACLE_BASE}/oradata/${ORACLE_SID}" ]]; then
        fail_and_exit "${ORACLE_BASE}/oradata/${ORACLE_SID} exists without the marker .${ORACLE_SID}${CHECKPOINT_FILE_EXTN} - an earlier create failed. It is left for inspection; remove oradata/${ORACLE_SID} and oradata/dbconfig/${ORACLE_SID} to create the database again"
    fi
    tpl=$(choose_template) || fail_and_exit "no template for the create"
    type="${tpl%% *}"
    backup=""
    [[ "${tpl}" == *" "* ]] && backup="${tpl#* }"
    read_password create
    rt_log "creating database ${ORACLE_SID} (PDB ${ORACLE_PDB}, template ${type}${backup:+ from ${backup}}, components ${DB_COMPONENTS})"
    if [[ "${DRY_RUN}" == "TRUE" ]]; then return 0; fi

    rm -f "${ORACLE_HOME}/dbs/spfile${ORACLE_SID}.ora" "${ORACLE_HOME}/dbs/orapw${ORACLE_SID}"
    rm -rf "${ORACLE_BASE}/cfgtoollogs/dbca/${ORACLE_SID}" "${ORACLE_BASE}/admin/${ORACLE_SID}"
    clean_ipc
    network_config
    lsnrctl start >/dev/null || fail_and_exit "listener did not start"

    args=(--sid "${ORACLE_SID}" --template-type "${type}" --pdb-name "${ORACLE_PDB}"
        --charset "${ORACLE_CHARACTERSET}"
        --data-dir "${ORACLE_BASE}/oradata/${ORACLE_SID}"
        --fra-dir "${ORACLE_BASE}/oradata/fast_recovery_area"
        --password-stdin --post-config)
    case "${type}" in
        dbt) args+=(--components "${DB_COMPONENTS}") ;;
        clone) args+=(--backup-location "${backup}") ;;
    esac
    DB_STARTED="TRUE"
    run_child "${ORADBA_BIN}/oradba_dbca.sh" "${args[@]}" <<<"${ORACLE_PWD}" || rc=$?
    if [[ "${rc}" -ne 0 ]]; then
        fail_and_exit "oradba_dbca.sh failed with exit code ${rc} - database ${ORACLE_SID} left in place, see ${ORACLE_BASE}/cfgtoollogs/dbca/${ORACLE_SID}"
    fi
    post_create_sql || fail_and_exit "post steps (OPS\$oracle, XDB port) failed"

    move_files
    rc=0
    "${ORADBA_BIN}/oradba_dbctl.sh" status --check "${ORACLE_SID}" >/dev/null || rc=$?
    if [[ "${rc}" -ne 0 ]]; then
        fail_and_exit "database ${ORACLE_SID} created but the probe returned ${rc} (oradba_dbctl.sh status --check)"
    fi
    date -Iseconds >"${ORACLE_BASE}/oradata/.${ORACLE_SID}${CHECKPOINT_FILE_EXTN}"
    rt_log "database ${ORACLE_SID} created, marker .${ORACLE_SID}${CHECKPOINT_FILE_EXTN} written"

    run_hooks "${ORACLE_BASE}/scripts/extensions/setup"
    run_hooks "${ORACLE_BASE}/scripts/setup"
}

# ------------------------------------------------------------------------------
# Function: start_database
# Purpose.: Marker present: config links, listener, oradba_dbctl.sh start -p,
#           datapatch when AUTO_DATAPATCH=true (major change = abort)
# ------------------------------------------------------------------------------
start_database() {
    local rc=0
    rt_log "database ${ORACLE_SID} exists - starting it (AUTO_DATAPATCH=${AUTO_DATAPATCH})"
    if [[ "${DRY_RUN}" == "TRUE" ]]; then return 0; fi
    symlink_files
    mkdir -p "${ORACLE_BASE}/admin/${ORACLE_SID}/adump"
    clean_ipc
    lsnrctl start >/dev/null || fail_and_exit "listener did not start"
    DB_STARTED="TRUE"
    run_child "${ORADBA_BIN}/oradba_dbctl.sh" start --force --open-pdbs "${ORACLE_SID}" || rc=$?
    if [[ "${rc}" -ne 0 ]]; then
        fail_and_exit "oradba_dbctl.sh start ${ORACLE_SID} failed with exit code ${rc}"
    fi
    if [[ "${AUTO_DATAPATCH}" == "true" ]]; then
        rt_log "checking the SQL patch level against the home (oradba_datapatch.sh --apply)"
        rc=0
        run_child "${ORADBA_BIN}/oradba_datapatch.sh" --apply --sid "${ORACLE_SID}" || rc=$?
        case "${rc}" in
            0) rt_log "SQL patch level matches the home" ;;
            3) fail_and_exit "datapatch: database ${ORACLE_SID} not available (exit 3)" ;;
            4) fail_and_exit "datapatch: major release of home and dictionary differ - an upgrade, refused (exit 4)" ;;
            *) fail_and_exit "datapatch failed with exit code ${rc} (oradba_datapatch.sh --apply)" ;;
        esac
    fi
}

# ------------------------------------------------------------------------------
# Function: config_tcps
# Purpose.: ENABLE_TCPS=true: configTcps.sh on every start like the Oracle
#           images, but the wallet and certificate are kept. ENABLE_TCPS=false
#           with an endpoint from an earlier start: say so, remove nothing
# ------------------------------------------------------------------------------
config_tcps() {
    local listener="${ORACLE_BASE}/oradata/dbconfig/${ORACLE_SID}/listener.ora" rc=0
    if [[ "${ENABLE_TCPS}" == "true" ]]; then
        run_child "${SCRIPT_DIR}/${CONFIG_TCPS_FILE:-configTcps.sh}" || rc=$?
        if [[ "${rc}" -ne 0 ]]; then
            fail_and_exit "configTcps.sh failed with exit code ${rc} (ENABLE_TCPS=true)"
        fi
    elif [[ -f "${listener}" ]] && grep -q 'PROTOCOL = TCPS' "${listener}"; then
        rt_log "TCPS endpoint from an earlier start stays configured (ENABLE_TCPS=false removes nothing; remove it with: configTcps.sh disable)"
    fi
}

# ------------------------------------------------------------------------------
# Function: run_hooks
# Purpose.: Run the hooks of a directory (runUserScripts.sh); a failure stops
#           the container when HOOK_ERROR=stop
# Args....: $1  directory
# ------------------------------------------------------------------------------
run_hooks() {
    local rc=0
    [[ -d "$1" ]] || return 0
    run_child "${SCRIPT_DIR}/${USER_SCRIPTS_FILE}" "$1" || rc=$?
    if [[ "${rc}" -ne 0 ]]; then
        fail_and_exit "hook in $1 failed (see the line above) - container stopped (HOOK_ERROR=stop)"
    fi
}

# ------------------------------------------------------------------------------
# main
# ------------------------------------------------------------------------------
main() {
    local status=0 marker
    while [[ $# -gt 0 ]]; do
        case "$1" in
            --nowait) NOWAIT="TRUE"; shift ;;
            -d | --dry-run) DRY_RUN="TRUE"; shift ;;
            -y | --yes | --delete) shift ;;
            -h | --help) usage; exit 0 ;;
            *) rt_error "Unknown option $1"; usage >&2; exit 1 ;;
        esac
    done
    preflight
    trap 'stop_database SIGTERM' TERM
    trap 'stop_database SIGINT' INT
    export ORACLE_SID ORACLE_PDB

    marker="${ORACLE_BASE}/oradata/.${ORACLE_SID}${CHECKPOINT_FILE_EXTN}"
    if [[ "${DRY_RUN}" != "TRUE" ]]; then
        rt_lock_acquire "$(rt_lock_file "${ORACLE_SID}" create_lck)" CREATE_LOCK_PID ||
            fail_and_exit "could not take the lock $(rt_lock_file "${ORACLE_SID}" create_lck) - another container on the same oradata?"
    fi
    if [[ -f "${marker}" && -d "${ORACLE_BASE}/oradata/${ORACLE_SID}" ]]; then
        start_database
    else
        create_database
    fi
    if [[ "${DRY_RUN}" == "TRUE" ]]; then
        rt_log "dry run - ENABLE_TCPS=${ENABLE_TCPS}, nothing changed"
        exit 0
    fi
    config_tcps

    # create/start done: swap the locks, the healthcheck may probe from now on
    rt_lock_acquire "$(rt_lock_file "${ORACLE_SID}" exist_lck)" EXIST_LOCK_PID ||
        fail_and_exit "could not take the lock $(rt_lock_file "${ORACLE_SID}" exist_lck)"
    rt_lock_release "${CREATE_LOCK_PID}"
    CREATE_LOCK_PID=""

    "${ORADBA_BIN}/oradba_dbctl.sh" status --check "${ORACLE_SID}" >/dev/null || status=$?
    if [[ "${status}" -eq 0 ]]; then
        echo "#########################"
        echo "DATABASE IS READY TO USE!"
        echo "#########################"
        run_hooks "${ORACLE_BASE}/scripts/extensions/startup"
        run_hooks "${ORACLE_BASE}/scripts/startup"
    else
        fail_and_exit "database ${ORACLE_SID} is not healthy (oradba_dbctl.sh status --check returned ${status})"
    fi

    if [[ "${NOWAIT}" == "TRUE" ]]; then
        exit 0
    fi
    echo "The following output is now a tail of the alert.log:"
    tail -F "${ORACLE_BASE}"/diag/rdbms/*/"${ORACLE_SID}"/trace/alert_"${ORACLE_SID}".log &
    TAIL_PID=$!
    # wait returns on a signal (trap runs) or when the healthcheck ends the tail
    # because the database is gone (checkDBLockStatus.sh, like the EE images)
    wait "${TAIL_PID}" || true
    rt_error "alert log tail ended - database ${ORACLE_SID} is down, container stops"
    rt_lock_release "${EXIST_LOCK_PID}"
    exit 1
}

main "$@"
# --- EOF ----------------------------------------------------------------------
