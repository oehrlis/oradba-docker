#!/usr/bin/env bash
# ------------------------------------------------------------------------------
# OraDBA - Oracle Database Infrastructure and Security, 5630 Muri, Switzerland
# ------------------------------------------------------------------------------
# Name.......: configTcps.sh
# Author.....: Stefan Oehrli (oes) stefan.oehrli@oradba.ch
# Editor.....: Stefan Oehrli
# Date.......: 2026-12-14
# Version....: 0.1.0
# Purpose....: TCPS listener endpoint with the interface of the Oracle image
#              script of the same name: server wallet in
#              oradata/dbconfig/<SID>/.tls-wallet, client wallet with
#              tnsnames.ora/sqlnet.ora in oradata/clientWallet/<SID>, TCPS
#              address and WALLET_LOCATION in listener.ora/sqlnet.ora.
# Notes......: Unlike the Oracle script the wallet and the certificate are KEPT
#              across calls - runOracle.sh calls it on every start
#              (ENABLE_TCPS=true) and clients keep trusting the same
#              certificate. A new wallet is only built when there is none,
#              with --force, when the self-signed certificate has expired, or
#              when the files in TCPS_CERTS_LOCATION changed (rotation).
#              Everything lives in the oradata bind mount, nothing in the image.
# Reference..: https://github.com/oehrlis/oradba-docker
#              Oracle docker-images OracleDatabase/SingleInstance configTcps.sh
# License....: Apache License Version 2.0, January 2004 as shown
#              at http://www.apache.org/licenses/
# ------------------------------------------------------------------------------
# CHANGE LOG:
# 2026-12-14  oes  Initial release                                    0.1.0
# ------------------------------------------------------------------------------
set -euo pipefail
SCRIPT_NAME=$(basename "$0")
SCRIPT_DIR=$(cd "$(dirname "$0")" && pwd)
# shellcheck source=oradba_runtime.sh
source "${SCRIPT_DIR}/oradba_runtime.sh"

# ------------------------------------------------------------------------------
# Default Values
# ------------------------------------------------------------------------------
ORACLE_HOME="${ORACLE_HOME:?ORACLE_HOME not set}"
CERT_VALIDITY="${TCPS_CERT_VALIDITY:-365}"
WARN_DAYS=30
FORCE="FALSE"
DRY_RUN="FALSE"
ACTION="enable"
POS_ARGS=()
WALLET_PWD=""
TCPS_HOST=""
SID=""
CFG=""
WALLET=""
CLIENT=""
INFO=""
TMP_DIR=""

# ------------------------------------------------------------------------------
# usage: show script usage
# ------------------------------------------------------------------------------
usage() {
    cat <<EOF
Usage: ${SCRIPT_NAME} [PORT] [HOSTNAME] [WALLET_PWD] [--force] [--dry-run]
       ${SCRIPT_NAME} disable

  Enable TCPS on the listener (called by runOracle.sh when ENABLE_TCPS=true,
  or by hand with docker exec). An existing wallet and certificate are kept.

Arguments (as the Oracle image script):
  PORT        TCPS port inside the container (TCPS_PORT wins, default 2484)
  HOSTNAME    certificate CN and HOST in the client tnsnames.ora
              (default TCPS_HOSTNAME, else localhost)
  WALLET_PWD  password of a NEW wallet (default: random; auto-login wallet)
  disable     remove the TCPS endpoint, both wallets and the sqlnet entries

Options:
  -f, --force     Build a new wallet and certificate (clients must re-import
                  the client wallet)
  -d, --dry-run   Show what would happen, change nothing
  -y, --yes       Accepted for the OraDBA flag set (no prompts here)
      --delete    Accepted for the OraDBA flag set (same as: disable)
  -h, --help      Show this help and exit

Environment:
  TCPS_PORT           listener port (2484)
  TCPS_HOSTNAME       certificate CN (localhost)
  TCPS_CERTS_LOCATION directory with cert.crt (server certificate first, then
                      the chain) and client.key - instead of a self-signed one
  TCPS_CERT_VALIDITY  days of a self-signed certificate (365)
EOF
}

# ------------------------------------------------------------------------------
# Function: cleanup
# Purpose.: Remove the temporary directory (exported certificates, pkcs12)
# ------------------------------------------------------------------------------
# shellcheck disable=SC2329  # invoked by the EXIT trap
cleanup() {
    if [[ -n "${TMP_DIR}" ]]; then rm -rf "${TMP_DIR}"; fi
}

# ------------------------------------------------------------------------------
# Function: parse_args
# Purpose.: Oracle positional interface plus the OraDBA flags
# ------------------------------------------------------------------------------
parse_args() {
    while [[ $# -gt 0 ]]; do
        case "$1" in
            -f | --force) FORCE="TRUE" ;;
            -d | --dry-run) DRY_RUN="TRUE" ;;
            -y | --yes) ;;
            --delete) ACTION="disable" ;;
            -h | --help) usage; exit 0 ;;
            -*) rt_error "Unknown option $1"; usage >&2; exit 1 ;;
            *) POS_ARGS+=("$1") ;;
        esac
        shift
    done
    set -- "${POS_ARGS[@]+"${POS_ARGS[@]}"}"
    if [[ "${1:-}" =~ ^[Dd][Ii][Ss][Aa][Bb][Ll][Ee]$ ]]; then
        ACTION="disable"
        return 0
    fi
    # like Oracle: a numeric first argument is the port (TCPS_PORT wins)
    if [[ "${1:-}" =~ ^[0-9]+$ ]]; then
        TCPS_PORT="${TCPS_PORT:-$1}"
        shift
    fi
    TCPS_HOST="${1:-${TCPS_HOSTNAME:-localhost}}"
    WALLET_PWD="${2:-}"
    TCPS_PORT="${TCPS_PORT:-2484}"
    if [[ ! "${TCPS_PORT}" =~ ^[0-9]+$ ]] || ((TCPS_PORT < 1 || TCPS_PORT > 65535)); then
        rt_error "TCPS_PORT='${TCPS_PORT}' is not a port number"
        exit 1
    fi
    if [[ "${TCPS_PORT}" == "1521" ]]; then
        rt_error "TCPS_PORT 1521 is the TCP port of the listener - choose another one (default 2484)"
        exit 1
    fi
    if [[ ! "${CERT_VALIDITY}" =~ ^[0-9]+$ ]] || ((CERT_VALIDITY < 1)); then
        rt_error "TCPS_CERT_VALIDITY='${CERT_VALIDITY}' is not a number of days"
        exit 1
    fi
}

# ------------------------------------------------------------------------------
# Function: locate
# Purpose.: SID and the paths below oradata; the network files must already be
#           in dbconfig/<SID> (runOracle.sh moves them there after the create)
# ------------------------------------------------------------------------------
locate() {
    SID=$(rt_sid)
    [[ -n "${SID}" ]] || { rt_error "no ORACLE_SID and no oratab entry"; exit 1; }
    CFG="${ORACLE_BASE}/oradata/dbconfig/${SID}"
    WALLET="${CFG}/.tls-wallet"
    CLIENT="${ORACLE_BASE}/oradata/clientWallet/${SID}"
    INFO="${WALLET}/oradba_tcps.info"
    local f
    for f in listener.ora sqlnet.ora; do
        if [[ ! -f "${CFG}/${f}" ]]; then
            rt_error "${CFG}/${f} missing - TCPS is configured after the database create"
            exit 1
        fi
    done
}

# ------------------------------------------------------------------------------
# Function: source_id
# Purpose.: Identity of the certificate source: the sha256 of the mounted
#           cert.crt + client.key, or "self-signed CN=<host>"
# ------------------------------------------------------------------------------
source_id() {
    if [[ -n "${TCPS_CERTS_LOCATION:-}" ]]; then
        cat "${TCPS_CERTS_LOCATION}/cert.crt" "${TCPS_CERTS_LOCATION}/client.key" | sha256sum | awk '{print "custom sha256:" $1}'
    else
        echo "self-signed CN=${TCPS_HOST}"
    fi
}

# ------------------------------------------------------------------------------
# Function: info_value
# Purpose.: Value of a key in oradba_tcps.info (empty if none)
# Args....: $1  key
# ------------------------------------------------------------------------------
info_value() {
    [[ -r "${INFO}" ]] || return 0
    sed -n "s/^$1=//p;T;q" "${INFO}"
}

# ------------------------------------------------------------------------------
# Function: fingerprint
# Purpose.: SHA256 fingerprint of a PEM certificate
# Args....: $1  certificate file
# ------------------------------------------------------------------------------
fingerprint() {
    openssl x509 -in "$1" -noout -fingerprint -sha256 | sed 's/^.*=//'
}

# ------------------------------------------------------------------------------
# Function: need_new_wallet
# Purpose.: Decide whether the server wallet must be (re)built
# Output..: reason (empty = keep the wallet); warnings go to stderr, stdout
#           is captured by the caller
# ------------------------------------------------------------------------------
need_new_wallet() {
    local src stored
    if [[ "${FORCE}" == "TRUE" ]]; then echo "--force"; return 0; fi
    if [[ ! -s "${WALLET}/cwallet.sso" || ! -s "${WALLET}/server.crt" ]]; then echo "no wallet yet"; return 0; fi
    src=$(source_id)
    stored=$(info_value source)
    if [[ "${src}" == custom* && "${src}" != "${stored}" ]]; then
        echo "certificate files in TCPS_CERTS_LOCATION changed"
        return 0
    fi
    if [[ "${src}" != custom* && "${stored}" == custom* ]]; then
        echo "TCPS_CERTS_LOCATION no longer set - back to a self-signed certificate"
        return 0
    fi
    if ! openssl x509 -in "${WALLET}/server.crt" -noout -checkend 0 >/dev/null 2>&1; then
        if [[ "${src}" == custom* ]]; then
            rt_log "WARNING: the certificate from TCPS_CERTS_LOCATION has expired - replace cert.crt/client.key" >&2
        else
            echo "self-signed certificate expired"
            return 0
        fi
    fi
    if [[ "${src}" != custom* && "${src}" != "${stored}" ]]; then
        rt_log "WARNING: wallet has '${stored}', requested '${src}' - certificate kept, --force builds a new one" >&2
    fi
}

# ------------------------------------------------------------------------------
# Function: build_wallet
# Purpose.: New auto-login server wallet with a self-signed certificate or the
#           mounted certificate (pkcs12 import); server.crt = the server
#           certificate, trust.crt = what the client wallet must trust
# ------------------------------------------------------------------------------
build_wallet() {
    local pwd p12pwd
    pwd="${WALLET_PWD:-Wl$(openssl rand -hex 8)9}"
    rm -rf "${WALLET}"
    install -d -m 0700 "${WALLET}"
    orapki wallet create -wallet "${WALLET}" -auto_login >/dev/null <<EOF
${pwd}
${pwd}
EOF
    if [[ -n "${TCPS_CERTS_LOCATION:-}" ]]; then
        p12pwd=$(openssl rand -hex 8)
        openssl pkcs12 -export -in "${TCPS_CERTS_LOCATION}/cert.crt" -inkey "${TCPS_CERTS_LOCATION}/client.key" \
            -out "${TMP_DIR}/server.p12" -password "pass:${p12pwd}"
        orapki wallet import_pkcs12 -wallet "${WALLET}" -pkcs12file "${TMP_DIR}/server.p12" >/dev/null <<EOF
${pwd}
${p12pwd}
EOF
        # server certificate = first block, trust = the chain behind it (or itself)
        awk '/-BEGIN CERTIFICATE-/{n++} n==1' "${TCPS_CERTS_LOCATION}/cert.crt" >"${WALLET}/server.crt"
        awk '/-BEGIN CERTIFICATE-/{n++} n>1' "${TCPS_CERTS_LOCATION}/cert.crt" >"${WALLET}/trust.crt"
        [[ -s "${WALLET}/trust.crt" ]] || cp "${WALLET}/server.crt" "${WALLET}/trust.crt"
    else
        orapki wallet add -wallet "${WALLET}" -dn "CN=${TCPS_HOST}" -keysize 2048 -sign_alg sha256 \
            -self_signed -validity "${CERT_VALIDITY}" >/dev/null <<EOF
${pwd}
EOF
        orapki wallet export -wallet "${WALLET}" -dn "CN=${TCPS_HOST}" -cert "${WALLET}/server.crt" >/dev/null <<EOF
${pwd}
EOF
        cp "${WALLET}/server.crt" "${WALLET}/trust.crt"
    fi
    chmod 0600 "${WALLET}"/*
    {
        echo "source=$(source_id)"
        echo "created=$(date -Iseconds)"
        echo "fingerprint=$(fingerprint "${WALLET}/server.crt")"
    } >"${INFO}"
}

# ------------------------------------------------------------------------------
# Function: set_net_entries
# Purpose.: WALLET_LOCATION/SSL_CLIENT_AUTHENTICATION in sqlnet.ora and
#           listener.ora, TCPS address in listener.ora - each exactly once
# Returns.: 0 changed, 1 unchanged
# ------------------------------------------------------------------------------
set_net_entries() {
    local f before after
    before=$(cat "${CFG}/listener.ora" "${CFG}/sqlnet.ora")
    for f in sqlnet.ora listener.ora; do
        sed -i -e '/^WALLET_LOCATION/d' -e '/^SSL_CLIENT_AUTHENTICATION/d' "${CFG}/${f}"
        cat >>"${CFG}/${f}" <<EOF
WALLET_LOCATION = (SOURCE = (METHOD = FILE)(METHOD_DATA = (DIRECTORY = ${WALLET})))
SSL_CLIENT_AUTHENTICATION = FALSE
EOF
    done
    # TCPS address once, right after the TCP address (cat > keeps the file)
    awk -v addr="    (ADDRESS = (PROTOCOL = TCPS)(HOST = 0.0.0.0)(PORT = ${TCPS_PORT}))" \
        '/PROTOCOL = TCPS/ {next} {print} /\(PROTOCOL = TCP\)/ {print addr}' \
        "${CFG}/listener.ora" >"${TMP_DIR}/listener.ora"
    cat "${TMP_DIR}/listener.ora" >"${CFG}/listener.ora"
    if ! grep -q "PROTOCOL = TCPS)(HOST = 0.0.0.0)(PORT = ${TCPS_PORT})" "${CFG}/listener.ora"; then
        rt_error "no TCP address in ${CFG}/listener.ora to add the TCPS address to"
        exit 1
    fi
    after=$(cat "${CFG}/listener.ora" "${CFG}/sqlnet.ora")
    [[ "${before}" != "${after}" ]]
}

# ------------------------------------------------------------------------------
# Function: client_wallet
# Purpose.: Client wallet (trusts trust.crt) plus tnsnames.ora/sqlnet.ora for
#           CDB and PDB; rebuilt only when the trusted certificate changed
# ------------------------------------------------------------------------------
client_wallet() {
    local pwd pdb="${ORACLE_PDB:-ORCLPDB1}"
    pdb="${pdb^^}"
    if [[ ! -s "${CLIENT}/cwallet.sso" ]] || ! cmp -s "${WALLET}/trust.crt" "${CLIENT}/trust.crt"; then
        pwd="Wl$(openssl rand -hex 8)9"
        rm -rf "${CLIENT}"
        install -d -m 0755 "${CLIENT}"
        orapki wallet create -wallet "${CLIENT}" -auto_login >/dev/null <<EOF
${pwd}
${pwd}
EOF
        orapki wallet add -wallet "${CLIENT}" -trusted_cert -cert "${WALLET}/trust.crt" >/dev/null <<EOF
${pwd}
EOF
        cp "${WALLET}/trust.crt" "${CLIENT}/trust.crt"
        rt_log "client wallet built: ${CLIENT}"
    fi
    cat >"${CLIENT}/tnsnames.ora" <<EOF
${SID}=
(DESCRIPTION=
  (ADDRESS=(PROTOCOL=TCPS)(HOST=${TCPS_HOST})(PORT=${TCPS_PORT}))
  (CONNECT_DATA=(SERVER=dedicated)(SERVICE_NAME=${SID}))
)

${pdb}=
(DESCRIPTION=
  (ADDRESS=(PROTOCOL=TCPS)(HOST=${TCPS_HOST})(PORT=${TCPS_PORT}))
  (CONNECT_DATA=(SERVER=dedicated)(SERVICE_NAME=${pdb}))
)
EOF
    cat >"${CLIENT}/sqlnet.ora" <<EOF
WALLET_LOCATION =
(SOURCE =
  (METHOD = FILE)
  (METHOD_DATA =
    (DIRECTORY = ./)
  )
)

SQLNET.AUTHENTICATION_SERVICES = (TCPS)
SSL_CLIENT_AUTHENTICATION = FALSE
EOF
}

# ------------------------------------------------------------------------------
# Function: restart_listener
# Purpose.: Restart the listener (a reload does not pick up a new wallet) and
#           register the services
# ------------------------------------------------------------------------------
restart_listener() {
    lsnrctl stop >/dev/null 2>&1 || true
    lsnrctl start >/dev/null || { rt_error "listener did not start with the TCPS configuration"; exit 1; }
    if pgrep -f "^ora_pmon_${SID}\$" >/dev/null; then
        echo 'alter system register;' | sqlplus -s / as sysdba >/dev/null
    fi
}

# ------------------------------------------------------------------------------
# Function: listener_has_tcps
# Purpose.: Does the running listener serve the TCPS endpoint on TCPS_PORT?
# ------------------------------------------------------------------------------
listener_has_tcps() {
    local status
    status=$(lsnrctl status 2>/dev/null || true)
    grep -qi "PROTOCOL=tcps.*PORT=${TCPS_PORT})" <<<"${status}"
}

# ------------------------------------------------------------------------------
# Function: tcps_disable
# Purpose.: Remove the TCPS endpoint, sqlnet entries and both wallets (Oracle)
# ------------------------------------------------------------------------------
tcps_disable() {
    if [[ "${DRY_RUN}" == "TRUE" ]]; then
        rt_log "dry run - would remove the TCPS entries from ${CFG} and the wallets ${WALLET} ${CLIENT}"
        return 0
    fi
    sed -i -e '/^WALLET_LOCATION/d' -e '/^SSL_CLIENT_AUTHENTICATION/d' "${CFG}/sqlnet.ora" "${CFG}/listener.ora"
    sed -i '/PROTOCOL = TCPS/d' "${CFG}/listener.ora"
    restart_listener
    rm -rf "${WALLET}" "${CLIENT}"
    rt_log "TCPS disabled for ${SID}: endpoint, sqlnet entries and wallets removed"
}

# ------------------------------------------------------------------------------
# Function: tcps_enable
# Purpose.: Keep or build the wallet, set the net entries, listener, client
# ------------------------------------------------------------------------------
tcps_enable() {
    local reason changed="FALSE" state="kept" fp days
    if [[ -n "${TCPS_CERTS_LOCATION:-}" ]]; then
        local f
        for f in cert.crt client.key; do
            [[ -r "${TCPS_CERTS_LOCATION}/${f}" ]] || { rt_error "TCPS_CERTS_LOCATION: ${TCPS_CERTS_LOCATION}/${f} not readable"; exit 1; }
        done
    fi
    reason=$(need_new_wallet)
    if [[ "${DRY_RUN}" == "TRUE" ]]; then
        rt_log "dry run - TCPS port ${TCPS_PORT}, wallet ${WALLET}: ${reason:-kept}"
        return 0
    fi
    TMP_DIR=$(mktemp -d)
    trap cleanup EXIT
    if [[ -n "${reason}" ]]; then
        rt_log "building a new TCPS wallet (${reason})"
        build_wallet
        changed="TRUE"
        state="new"
    fi
    if set_net_entries; then changed="TRUE"; fi
    if [[ "${changed}" == "TRUE" ]] || ! listener_has_tcps; then
        restart_listener
    fi
    if ! listener_has_tcps; then
        rt_error "listener does not listen on TCPS port ${TCPS_PORT} (lsnrctl status)"
        exit 1
    fi
    client_wallet
    fp=$(fingerprint "${WALLET}/server.crt")
    rt_log "TCPS on port ${TCPS_PORT}, certificate ${state}: $(openssl x509 -in "${WALLET}/server.crt" -noout -subject), SHA256 ${fp}"
    if ! openssl x509 -in "${WALLET}/server.crt" -noout -checkend $((WARN_DAYS * 86400)) >/dev/null 2>&1; then
        days=$(openssl x509 -in "${WALLET}/server.crt" -noout -enddate | sed 's/^notAfter=//')
        if [[ -n "${TCPS_CERTS_LOCATION:-}" ]]; then
            rt_log "WARNING: the TCPS certificate expires on ${days} - replace cert.crt/client.key in ${TCPS_CERTS_LOCATION}"
        else
            rt_log "WARNING: the TCPS certificate expires on ${days} - renewed on the first start after it expired, --force renews it now"
        fi
    fi
    rt_log "client wallet with tnsnames.ora: ${CLIENT}"
}

# ------------------------------------------------------------------------------
# main
# ------------------------------------------------------------------------------
main() {
    parse_args "$@"
    locate
    case "${ACTION}" in
        disable) tcps_disable ;;
        *) tcps_enable ;;
    esac
}

main "$@"
# --- EOF ----------------------------------------------------------------------
