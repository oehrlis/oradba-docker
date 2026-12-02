#!/usr/bin/env bash
# ------------------------------------------------------------------------------
# OraDBA - Oracle Database Infrastructure and Security, 5630 Muri, Switzerland
# ------------------------------------------------------------------------------
# Name.......: build_home.sh
# Author.....: Stefan Oehrli (oes) stefan.oehrli@oradba.ch
# Editor.....: Stefan Oehrli
# Date.......: 2026-12-02
# Version....: 0.1.0
# Purpose....: Builder stage: build the Oracle home with the odb_autoupgrade
#              engine (MOS keystore, patch download, create_home), relink
#              Unified Auditing (uniaud_on), slim the home, write build-info.
# Notes......: Runs as root inside one RUN with these mounts:
#                /run/secrets/mos_user, mos_pass  BuildKit secrets
#                /stage/keystore                  tmpfs (host-bound keystore)
#                /stage/patches                   cache (downloads, base zip)
#                /stage/software                  bind of the "software" context
#              AutoUpgrade steps run as oracle. Nothing of the build is copied
#              into the final stage except home, inventory and build-info.
# Reference..: https://github.com/oehrlis/oradba-docker
# License....: Apache License Version 2.0, January 2004 as shown
#              at http://www.apache.org/licenses/
# ------------------------------------------------------------------------------
# CHANGE LOG:
# 2026-12-02  oes  Initial release                                    0.1.0
# ------------------------------------------------------------------------------

# ------------------------------------------------------------------------------
# Default Values
# ------------------------------------------------------------------------------
set -euo pipefail
SCRIPT_NAME=$(basename "$0")
VERSION="0.1.0"
BUILD_DIR="/opt/oracle/build"
ORACLE_BASE="${ORACLE_BASE:-/opt/oracle}"
ORACLE_HOME="${ORACLE_HOME:-/opt/oracle/product/19c/dbhome_1}"
ORACLE_INVENTORY="${ORACLE_INVENTORY:-/opt/oracle/oraInventory}"
ENGINE_DIR="${ORACLE_BASE}/local/odb_autoupgrade"
ENGINE_URL_BASE="https://github.com/oehrlis/odb_autoupgrade/releases/download"
STAGE_KEYSTORE="/stage/keystore"
STAGE_PATCHES="/stage/patches"
STAGE_SOFTWARE="/stage/software"
BUILD_INFO="${ORACLE_BASE}/build-info"
RELEASE="" RU="" EDITION="EE" ARCH="" ENGINE_VERSION="" ENGINE_SHA256=""
DRY_RUN="FALSE"
SKIP_RELINK="FALSE"
AU_ENV=()

log_info()  { echo "$(date '+%Y-%m-%d %H:%M:%S') INFO  ${SCRIPT_NAME}: $*"; }
log_warn()  { echo "$(date '+%Y-%m-%d %H:%M:%S') WARN  ${SCRIPT_NAME}: $*" >&2; }
log_error() { echo "$(date '+%Y-%m-%d %H:%M:%S') ERROR ${SCRIPT_NAME}: $*" >&2; }
die()       { log_error "$*"; exit 1; }

# ------------------------------------------------------------------------------
# usage: show script usage
# ------------------------------------------------------------------------------
usage() {
    cat <<EOF
Usage: ${SCRIPT_NAME} --release 19 --ru 19.33 --arch arm64 --engine-version V --engine-sha256 H [OPTIONS]

  Build the Oracle home with AutoUpgrade (download + create_home), relink
  Unified Auditing, slim the home and write ${BUILD_INFO}.

Options:
  -r, --release         Oracle major release (19)
  -u, --ru              Release update, selects config/<ru>.<arch>.profile
  -e, --edition         EE or SE2 (default EE)
  -a, --arch            Docker TARGETARCH (arm64|amd64)
      --engine-version  odb_autoupgrade release (e.g. 0.6.1)
      --engine-sha256   SHA256 of the release tarball
      --skip-relink     Do not relink uniaud_on (Unified Auditing stays mixed mode)
  -d, --dry-run         Check inputs and print the plan, change nothing
  -y, --yes             Accepted for the OraDBA flag set (no prompts here)
      --delete          Accepted for the OraDBA flag set (nothing is deleted)
  -h, --help            Show this help and exit

EOF
}

# ------------------------------------------------------------------------------
# Function: as_oracle
# Purpose.: Run a command as oracle with the AutoUpgrade environment
# Args....: $@  command and arguments
# Returns.: exit code of the command
# Depends.: runuser
# ------------------------------------------------------------------------------
as_oracle() {
    runuser -u oracle -- env "${AU_ENV[@]}" "$@"
}

# ------------------------------------------------------------------------------
# Function: parse_args
# Purpose.: Parse and validate the command line
# Args....: $@  command line
# Returns.: 0 ok, exits 1 on invalid input
# ------------------------------------------------------------------------------
parse_args() {
    while [[ $# -gt 0 ]]; do
        case "$1" in
            -r|--release)     RELEASE="${2:-}"; shift 2 ;;
            -u|--ru)          RU="${2:-}"; shift 2 ;;
            -e|--edition)     EDITION="${2:-}"; shift 2 ;;
            -a|--arch)        ARCH="${2:-}"; shift 2 ;;
            --engine-version) ENGINE_VERSION="${2:-}"; shift 2 ;;
            --engine-sha256)  ENGINE_SHA256="${2:-}"; shift 2 ;;
            --skip-relink)    SKIP_RELINK="TRUE"; shift ;;
            -d|--dry-run)     DRY_RUN="TRUE"; shift ;;
            -y|--yes|--delete) shift ;;
            -h|--help)        usage; exit 0 ;;
            *) log_error "Unknown option $1"; usage >&2; exit 1 ;;
        esac
    done
    [[ "${RELEASE}" == "19" ]] || die "release '${RELEASE}' not supported yet (19)"
    [[ "${RU}" =~ ^[0-9]+\.[0-9]+$ ]] || die "invalid --ru '${RU}' (e.g. 19.33)"
    case "${EDITION}" in EE|SE2) ;; *) die "invalid --edition '${EDITION}' (EE|SE2)" ;; esac
    case "${ARCH}" in arm64|amd64) ;; *) die "invalid --arch '${ARCH}' (arm64|amd64)" ;; esac
    [[ -n "${ENGINE_VERSION}" && "${ENGINE_SHA256}" =~ ^[0-9a-f]{64}$ ]] \
        || die "--engine-version and a 64-hex --engine-sha256 are required"
}

# ------------------------------------------------------------------------------
# Function: load_config
# Purpose.: Load base release and AutoUpgrade profile for release/RU/arch
# Returns.: 0 ok, exits 1 if a file or value is missing
# Output..: sets PROFILE_FILE, BASE_ZIP, BASE_ZIP_SHA256, BASE_ZIP_SIZE, BASE_ZIP_URL
# ------------------------------------------------------------------------------
load_config() {
    local base_env="${BUILD_DIR}/config/base.${ARCH}.env"
    PROFILE_FILE="${BUILD_DIR}/config/${RU}.${ARCH}.profile"
    [[ -f "${PROFILE_FILE}" ]] || die "no profile ${PROFILE_FILE##*/} for RU ${RU} on ${ARCH}"
    [[ -f "${base_env}" ]] || die "no base release definition ${base_env##*/} for ${ARCH}"
    # shellcheck disable=SC1090
    . "${base_env}"
    [[ -n "${BASE_ZIP:-}" && "${BASE_ZIP_SHA256:-}" =~ ^[0-9a-f]{64}$ ]] \
        || die "${base_env##*/}: BASE_ZIP and BASE_ZIP_SHA256 required"
    log_info "profile ${PROFILE_FILE##*/}: $(grep -E '^AU_PATCH=' "${PROFILE_FILE}")"
}

# ------------------------------------------------------------------------------
# Function: stage_base_zip
# Purpose.: Verify the base release zip and put it into the download folder
# Returns.: 0 ok, exits 1 if missing or checksum mismatch
# Depends.: sha256sum, stat
# ------------------------------------------------------------------------------
stage_base_zip() {
    local src="${STAGE_SOFTWARE}/${BASE_ZIP}" dst="${STAGE_PATCHES}/${BASE_ZIP}" sum
    [[ -f "${src}" ]] || die "base release ${BASE_ZIP} missing in software/ - download: ${BASE_ZIP_URL:-see software/README.md}"
    if [[ -f "${dst}" && "$(stat -c %s "${dst}")" == "$(stat -c %s "${src}")" ]]; then
        log_info "base release ${BASE_ZIP} already in the download cache"
    else
        cp "${src}" "${dst}"
        chown oracle:oinstall "${dst}"
    fi
    sum=$(sha256sum "${dst}" | cut -d' ' -f1)
    [[ "${sum}" == "${BASE_ZIP_SHA256}" ]] || die "${BASE_ZIP}: SHA256 ${sum} != ${BASE_ZIP_SHA256}"
    log_info "base release ${BASE_ZIP} verified (SHA256 ok)"
}

# ------------------------------------------------------------------------------
# Function: install_engine
# Purpose.: Download the pinned odb_autoupgrade release, verify, extract, patch
# Returns.: 0 ok, exits 1 on checksum mismatch
# Depends.: curl, sha256sum, tar, perl
# ------------------------------------------------------------------------------
install_engine() {
    local tgz="/tmp/odb_autoupgrade-${ENGINE_VERSION}.tar.gz" sum
    curl -fsSL "${ENGINE_URL_BASE}/v${ENGINE_VERSION}/odb_autoupgrade-${ENGINE_VERSION}.tar.gz" -o "${tgz}"
    sum=$(sha256sum "${tgz}" | cut -d' ' -f1)
    [[ "${sum}" == "${ENGINE_SHA256}" ]] || die "odb_autoupgrade ${ENGINE_VERSION}: SHA256 ${sum} != ${ENGINE_SHA256}"
    install -d -o oracle -g oinstall "${ENGINE_DIR}"
    tar -xzf "${tgz}" -C "${ENGINE_DIR}"
    rm -f "${tgz}"
    install -m 0644 "${PROFILE_FILE}" "${ENGINE_DIR}/etc/profiles/image.profile"
    engine_workarounds
    chown -R oracle:oinstall "${ENGINE_DIR}"
    chmod -R go-w "${ENGINE_DIR}"
    # the keystore step already needs the JAR (au_run.sh -load_password)
    as_oracle "${ENGINE_DIR}/bin/au_update_jar.sh" --yes
    [[ -f "${ENGINE_DIR}/jar/autoupgrade.jar" ]] || die "autoupgrade.jar missing after au_update_jar.sh"
    log_info "odb_autoupgrade ${ENGINE_VERSION} installed (SHA256 ok), autoupgrade.jar in place"
}

# ------------------------------------------------------------------------------
# Function: engine_workarounds
# Purpose.: Patch known defects of odb_autoupgrade 0.6.1 (keystore creation)
# Returns.: 0 ok, exits 1 if a patch does not apply
# Notes...: Each patch is named in the log. Remove with the engine fix release
#           (oradba-labs tasks/plan-oradba-docker.md, findings phase 1).
# ------------------------------------------------------------------------------
engine_workarounds() {
    if [[ "${ENGINE_VERSION}" != "0.6.1" ]]; then
        log_info "no engine workarounds for odb_autoupgrade ${ENGINE_VERSION}"
        return 0
    fi
    local env_sh="${ENGINE_DIR}/lib/au_env.sh" ks_sh="${ENGINE_DIR}/bin/au_keystore.sh"
    # 1: keep global.keystore for -load_password (no -mode given)
    perl -pi -e 's/&& "\$\{_mode\}" != "download"/&& -n "\${_mode}" && "\${_mode}" != "download"/' "${env_sh}"
    # shellcheck disable=SC2016  # literal ${_mode} in the patched source
    grep -q -- '-n "${_mode}" && "${_mode}" != "download"' "${env_sh}" || die "engine workaround 1 not applied"
    # 2: expect anchors ^ at the buffer start, the MOS> prompt never matches
    perl -pi -e 's/-re \{\^MOS>/-re {MOS>/' "${ks_sh}"
    grep -q -- '-re {MOS>' "${ks_sh}" || die "engine workaround 2 not applied"
    # 3: the auto-login prompt shows [YES|NO|SHARED], the pattern expects one value
    perl -pi -e 's/-re \{Select auto-login mode\.\*\\\[\(YES\|NO\|SHARED\)\\\]\.\*\}/-re {Select auto-login mode.*\\[YES\\|NO\\|SHARED\\]}/' "${ks_sh}"
    grep -q -- 'auto-login mode.\*\\\[YES\\|NO' "${ks_sh}" || die "engine workaround 3 not applied"
    log_warn "odb_autoupgrade 0.6.1: 3 keystore workarounds applied (global.keystore, MOS> prompt, auto-login prompt)"
}

# ------------------------------------------------------------------------------
# Function: prepare_keystore
# Purpose.: Create the MOS keystore in the tmpfs with a throwaway password
# Returns.: 0 ok, exits 1 if a secret is missing or creation fails
# Notes...: Never with -v: the AutoUpgrade console echoes the input.
# ------------------------------------------------------------------------------
prepare_keystore() {
    local raw pw rc=0
    [[ -s /run/secrets/mos_user && -s /run/secrets/mos_pass ]] \
        || die "BuildKit secrets mos_user/mos_pass missing (make build reads them from 1Password)"
    mountpoint -q "${STAGE_KEYSTORE}" || die "${STAGE_KEYSTORE} is not a tmpfs mount - refusing to write a keystore into a layer"
    chown oracle:oinstall "${STAGE_KEYSTORE}"
    chmod 0700 "${STAGE_KEYSTORE}"
    raw=$(dd if=/dev/urandom bs=48 count=1 2>/dev/null | base64)
    pw="${raw//[^A-Za-z0-9]/}"
    printf '%sAa1#\n' "${pw:0:20}" > "${STAGE_KEYSTORE}/.ks_pass"
    chown oracle:oinstall "${STAGE_KEYSTORE}/.ks_pass"
    chmod 0600 "${STAGE_KEYSTORE}/.ks_pass"
    as_oracle env MOS_USER="$(cat /run/secrets/mos_user)" "${ENGINE_DIR}/bin/au_keystore.sh" --create \
        --workdir "${STAGE_KEYSTORE}" --mos-pass-file /run/secrets/mos_pass \
        --ks-pass-file "${STAGE_KEYSTORE}/.ks_pass" --auto-login YES
    rm -f "${STAGE_KEYSTORE}/.ks_pass"
    as_oracle "${ENGINE_DIR}/bin/au_keystore.sh" --check --workdir "${STAGE_KEYSTORE}" || rc=$?
    case "${rc}" in
        0) log_info "keystore check ok" ;;
        2) log_warn "keystore check: PKEY1/PKEY2 unverified (no mkstore in the builder) - continuing" ;;
        *) die "keystore check failed (rc=${rc})" ;;
    esac
}

# ------------------------------------------------------------------------------
# Function: build_home_au
# Purpose.: AutoUpgrade download and create_home with the image profile
# Returns.: 0 ok, exits 1 on failure
# ------------------------------------------------------------------------------
build_home_au() {
    local cfg="${ENGINE_DIR}/etc/au_patch.cfg"
    as_oracle "${ENGINE_DIR}/bin/au_run.sh" --profile image -config "${cfg}" -patch -mode download -noconsole
    as_oracle "${ENGINE_DIR}/bin/au_run.sh" --profile image -config "${cfg}" -patch -mode create_home -noconsole
    [[ -x "${ORACLE_HOME}/bin/oracle" ]] || die "create_home finished but ${ORACLE_HOME}/bin/oracle is missing"
    log_info "create_home done: ${ORACLE_HOME}"
}

# ------------------------------------------------------------------------------
# Function: relink_uniaud
# Purpose.: Link Unified Auditing pure mode into the oracle binary
# Returns.: 0 ok, exits 1 if the option is not linked afterwards
# Depends.: make, gcc, ar
# ------------------------------------------------------------------------------
relink_uniaud() {
    local lib="${ORACLE_HOME}/rdbms/lib"
    if [[ "${SKIP_RELINK}" == "TRUE" ]]; then
        log_warn "relink uniaud_on skipped (--skip-relink): Unified Auditing stays in mixed mode"
        return 0
    fi
    as_oracle bash -c "cd '${lib}' && make -f ins_rdbms.mk uniaud_on ioracle ORACLE_HOME='${ORACLE_HOME}'" \
        > /tmp/relink_uniaud.log 2>&1 || { tail -20 /tmp/relink_uniaud.log >&2; die "relink uniaud_on failed"; }
    grep -q '^kzaiang\.o$' <<<"$(ar -t "${lib}/libknlopt.a")" || die "relink done but kzaiang.o not in libknlopt.a"
    log_info "Unified Auditing pure mode linked (uniaud_on)"
}

# ------------------------------------------------------------------------------
# Function: slim_home
# Purpose.: Remove what an image does not need (patch rollback storage)
# Returns.: 0
# Notes...: Patching happens by image switch, not by opatch rollback in the
#           container; OPatch itself stays (datapatch).
# ------------------------------------------------------------------------------
slim_home() {
    local before after
    before=$(du -sm "${ORACLE_HOME}" | cut -f1)
    rm -rf "${ORACLE_HOME}/.patch_storage" "${ORACLE_HOME}/inventory/backup"
    after=$(du -sm "${ORACLE_HOME}" | cut -f1)
    log_info "slim: ${before} MB -> ${after} MB (.patch_storage, inventory/backup removed)"
}

# ------------------------------------------------------------------------------
# Function: write_build_info
# Purpose.: Record what the image contains (patches, versions, inputs)
# Returns.: 0
# Output..: ${BUILD_INFO}/build.env, lspatches.txt
# ------------------------------------------------------------------------------
write_build_info() {
    install -d -o oracle -g oinstall "${BUILD_INFO}"
    as_oracle env ORACLE_HOME="${ORACLE_HOME}" "${ORACLE_HOME}/OPatch/opatch" lspatches > "${BUILD_INFO}/lspatches.txt"
    {
        echo "ORACLE_RELEASE=${RELEASE}"
        echo "ORACLE_RU=${RU}"
        echo "ORACLE_EDITION=${EDITION}"
        echo "TARGETARCH=${ARCH}"
        echo "SQLPLUS_VERSION=$(as_oracle env ORACLE_HOME="${ORACLE_HOME}" LD_LIBRARY_PATH="${ORACLE_HOME}/lib" "${ORACLE_HOME}/bin/sqlplus" -v | awk '/Version/ {print $2}')"
        grep -E '^AU_(PATCH|PLATFORM|GOLD_IMAGE)=' "${PROFILE_FILE}"
        echo "BASE_ZIP=${BASE_ZIP}"
        echo "BASE_ZIP_SHA256=${BASE_ZIP_SHA256}"
        echo "ENGINE_VERSION=${ENGINE_VERSION}"
        echo "AUTOUPGRADE_JAR=$(as_oracle java -jar "${ENGINE_DIR}/jar/autoupgrade.jar" -version 2>/dev/null | awk '/build.version/ {print $2}')"
        echo "UNIFIED_AUDITING=$([[ "${SKIP_RELINK}" == "TRUE" ]] && echo mixed || echo pure)"
        echo "BUILD_DATE=$(date -u '+%Y-%m-%dT%H:%M:%SZ')"
    } > "${BUILD_INFO}/build.env"
    chown -R oracle:oinstall "${BUILD_INFO}"
    log_info "build-info: $(tr '\n' ' ' < "${BUILD_INFO}/build.env")"
}

# ------------------------------------------------------------------------------
# main
# ------------------------------------------------------------------------------
main() {
    parse_args "$@"
    log_info "Starting ${SCRIPT_NAME} ${VERSION}: ${RELEASE} RU ${RU} ${EDITION} ${ARCH}, engine ${ENGINE_VERSION}"
    load_config
    # fresh per build: AutoUpgrade resumes an aborted job found in an old log dir
    local au_log_dir
    au_log_dir="/tmp/au-logs-$(date +%Y%m%d%H%M%S)"
    AU_ENV=(
        HOME=/home/oracle
        PATH=/usr/local/bin:/usr/bin:/bin
        AU_DOWNLOAD_FOLDER="${STAGE_PATCHES}"
        AU_KEYSTORE="${STAGE_KEYSTORE}"
        AU_LOG_DIR="${au_log_dir}"
        AU_TARGET_HOME="${ORACLE_HOME}"
        AU_ORACLE_BASE="${ORACLE_BASE}"
        AU_EDITION="${EDITION}"
        AU_INVENTORY_LOCATION="${ORACLE_INVENTORY}"
        AU_INVENTORY_GROUP=oinstall
    )
    if [[ "${DRY_RUN}" == "TRUE" ]]; then
        log_info "DRY-RUN: would stage ${BASE_ZIP}, install engine ${ENGINE_VERSION}, create keystore, download, create_home ${ORACLE_HOME}, relink, slim"
        return 0
    fi
    # AutoUpgrade fails at once (and silently without -v) if global_log_dir is missing
    install -d -o oracle -g oinstall "${au_log_dir}"
    stage_base_zip
    install_engine
    prepare_keystore
    build_home_au
    relink_uniaud
    slim_home
    write_build_info
    rm -rf "${ENGINE_DIR}" /tmp/au-logs-* /tmp/relink_uniaud.log
    log_info "Done."
}

main "$@"
# --- EOF ----------------------------------------------------------------------
