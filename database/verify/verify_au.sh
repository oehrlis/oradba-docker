#!/usr/bin/env bash
# ------------------------------------------------------------------------------
# OraDBA - Oracle Database Infrastructure and Security, 5630 Muri, Switzerland
# ------------------------------------------------------------------------------
# Name.......: verify_au.sh
# Author.....: Stefan Oehrli (oes) stefan.oehrli@oradba.ch
# Editor.....: Stefan Oehrli
# Date.......: 2026-12-17
# Version....: 0.3.0
# Purpose....: Lab verification of AutoUpgrade behaviours the odb_autoupgrade
#              docs mark UNVERIFIED (odb_autoupgrade issue #20, build items):
#                pin  patches_info.json -> au_patch_pin.sh (19c, 26ai)
#                opts binary options from source_home (uniaud_on in the source)
#                cgi  create_gold_image value form (valid name, path refused)
#                ks   key pair check: au_keystore.sh --check, mkstore, orapki
#                gise SE2 from an Oracle gold image + MRP (LINUX.X64 only)
#                gimrp gold image + MRP pinned by patch number (LINUX.X64)
#              Writes evidence to /evidence (exported by make verify-au).
# Notes......: Runs as root inside one RUN of database/verify/Dockerfile with
#              the mounts of the image build (secrets, tmpfs keystore, patch
#              cache, software). Never stops at a failed item: every item
#              writes its result and logs, the summary names each one. The MOS
#              user is replaced by <MOS_USER> in every evidence file.
# Reference..: https://github.com/oehrlis/oradba-docker
# License....: Apache License Version 2.0, January 2004 as shown
#              at http://www.apache.org/licenses/
# ------------------------------------------------------------------------------
# CHANGE LOG:
# 2026-12-17  oes  Initial release                                    0.3.0
# ------------------------------------------------------------------------------
set -euo pipefail
SCRIPT_NAME=$(basename "$0")
ORACLE_BASE="/opt/oracle"
ORACLE_INVENTORY="/opt/oracle/oraInventory"
ENGINE_DIR="${ORACLE_BASE}/local/odb_autoupgrade"
ENGINE_URL_BASE="https://github.com/oehrlis/odb_autoupgrade/releases/download"
STAGE_KEYSTORE="/stage/keystore"
STAGE_PATCHES="/stage/patches"
STAGE_SOFTWARE="/stage/software"
EVIDENCE="/evidence"
SUMMARY="${EVIDENCE}/SUMMARY.txt"
ITEMS="" ARCH="" ENGINE_VERSION="" ENGINE_SHA256=""
PLATFORM="" BASE_ZIP=""
DRY_RUN="FALSE"
AU_COMMON=()
# homes of this run
SOURCE_HOME="${ORACLE_BASE}/product/verify/src_19.32"
TARGET_HOME="${ORACLE_BASE}/product/verify/tgt_19"
CGI_BAD_HOME="${ORACLE_BASE}/product/verify/cgi_bad"
SE2_HOME="${ORACLE_BASE}/product/verify/se2_gold"

log_info()  { echo "$(date '+%Y-%m-%d %H:%M:%S') INFO  ${SCRIPT_NAME}: $*"; }
log_warn()  { echo "$(date '+%Y-%m-%d %H:%M:%S') WARN  ${SCRIPT_NAME}: $*" >&2; }
die()       { echo "$(date '+%Y-%m-%d %H:%M:%S') ERROR ${SCRIPT_NAME}: $*" >&2; exit 1; }

# result line per item: summary file and build log
result() {
    local item="$1" verdict="$2"; shift 2
    printf '%-5s %-10s %s\n' "${item}" "${verdict}" "$*" | tee -a "${SUMMARY}"
}

usage() {
    cat <<EOF
Usage: ${SCRIPT_NAME} --items pin,opts,cgi,ks|gise --arch arm64|amd64 --engine-version V --engine-sha256 H

  Run the AutoUpgrade lab verification items and write evidence to ${EVIDENCE}.

Options:
  -i, --items           Comma list: pin pin26 opts cgi ks (arm64 and amd64), gise gimrp (amd64)
  -a, --arch            Docker TARGETARCH
      --engine-version  odb_autoupgrade release
      --engine-sha256   SHA256 of the release tarball
  -d, --dry-run         Print the plan, change nothing
  -y, --yes             Accepted for the OraDBA flag set
      --delete          Accepted for the OraDBA flag set
  -h, --help            Show this help
EOF
}

parse_args() {
    while [[ $# -gt 0 ]]; do
        case "$1" in
            -i|--items)       ITEMS="${2:-}"; shift 2 ;;
            -a|--arch)        ARCH="${2:-}"; shift 2 ;;
            --engine-version) ENGINE_VERSION="${2:-}"; shift 2 ;;
            --engine-sha256)  ENGINE_SHA256="${2:-}"; shift 2 ;;
            -d|--dry-run)     DRY_RUN="TRUE"; shift ;;
            -y|--yes|--delete) shift ;;
            -h|--help)        usage; exit 0 ;;
            *) echo "ERROR: unknown option $1" >&2; usage >&2; exit 1 ;;
        esac
    done
    case "${ARCH}" in
        arm64) PLATFORM=ARM.X64; BASE_ZIP=LINUX.ARM64_1919000_db_home.zip ;;
        amd64) PLATFORM=LINUX.X64; BASE_ZIP=LINUX.X64_193000_db_home.zip ;;
        *) die "invalid --arch '${ARCH}'" ;;
    esac
    [[ -n "${ITEMS}" ]] || die "--items missing"
    local i
    for i in ${ITEMS//,/ }; do
        case "${i}" in pin|pin26|opts|cgi|ks) ;; gise|gimrp) [[ "${ARCH}" == "amd64" ]] || die "${i} needs --arch amd64 (gold images exist for LINUX.X64 only)" ;;
            *) die "unknown item '${i}'" ;; esac
    done
    [[ -n "${ENGINE_VERSION}" && "${ENGINE_SHA256}" =~ ^[0-9a-f]{64}$ ]] || die "--engine-version and --engine-sha256 required"
}

has_item() { [[ ",${ITEMS}," == *",$1,"* ]]; }

as_oracle() { runuser -u oracle -- env "${AU_COMMON[@]}" "$@"; }

# au_run.sh for one download folder; extra env as KEY=VALUE before the args
# usage: au_engine <logfile> [KEY=VALUE ...] -- <au_run args>
au_engine() {
    local log="$1"; shift
    local envs=()
    while [[ $# -gt 0 && "$1" != "--" ]]; do envs+=("$1"); shift; done
    shift
    local rc=0
    as_oracle env "${envs[@]}" "${ENGINE_DIR}/bin/au_run.sh" "$@" >"${log}" 2>&1 || rc=$?
    echo "rc=${rc}" >>"${log}"
    return "${rc}"
}

# copy AutoUpgrade logs of one log dir into the evidence (text files only)
keep_logs() {
    local src="$1" dst="$2"
    [[ -d "${src}" ]] || return 0
    install -d "${dst}"
    (cd "${src}" && find . -type f \( -name '*.log' -o -name '*.json' -o -name '*.cfg' -o -name '*.txt' \) -size -20M \
        -exec cp --parents {} "${dst}/" \;) || log_warn "copy of logs from ${src} incomplete"
}

setup() {
    install -d "${EVIDENCE}"
    : >"${SUMMARY}"
    local tgz="/tmp/odb.tgz" sum
    curl -fsSL "${ENGINE_URL_BASE}/v${ENGINE_VERSION}/odb_autoupgrade-${ENGINE_VERSION}.tar.gz" -o "${tgz}"
    sum=$(sha256sum "${tgz}" | cut -d' ' -f1)
    [[ "${sum}" == "${ENGINE_SHA256}" ]] || die "engine SHA256 ${sum} != ${ENGINE_SHA256}"
    install -d -o oracle -g oinstall "${ENGINE_DIR}"
    tar -xzf "${tgz}" -C "${ENGINE_DIR}"
    chown -R oracle:oinstall "${ENGINE_DIR}"
    chmod -R go-w "${ENGINE_DIR}"
    install -d -o oracle -g oinstall "${ORACLE_BASE}/product/verify" /tmp/au-logs
    AU_COMMON=(HOME=/home/oracle PATH=/usr/local/bin:/usr/bin:/bin AU_KEYSTORE="${STAGE_KEYSTORE}"
        AU_ORACLE_BASE="${ORACLE_BASE}" AU_INVENTORY_LOCATION="${ORACLE_INVENTORY}" AU_INVENTORY_GROUP=oinstall
        AU_PLATFORM="${PLATFORM}" AU_TARGET_VERSION=19)
    as_oracle "${ENGINE_DIR}/bin/au_update_jar.sh" --yes >"${EVIDENCE}/au_update_jar.log" 2>&1
    {
        echo "date_utc=$(date -u '+%Y-%m-%dT%H:%M:%SZ')"
        echo "arch=$(uname -m) platform=${PLATFORM}"
        grep -E '^PRETTY_NAME=' /etc/os-release
        echo "odb_autoupgrade=${ENGINE_VERSION} sha256=${ENGINE_SHA256}"
        as_oracle java -jar "${ENGINE_DIR}/jar/autoupgrade.jar" -version 2>&1 | grep -E '^build\.(version|date)'
        java -version 2>&1 | head -n 1
    } >"${EVIDENCE}/run.txt"
    log_info "run: $(tr '\n' ' ' <"${EVIDENCE}/run.txt")"
}

prepare_keystore() {
    local raw pw
    [[ -s /run/secrets/mos_user && -s /run/secrets/mos_pass ]] || die "BuildKit secrets mos_user/mos_pass missing"
    mountpoint -q "${STAGE_KEYSTORE}" || die "${STAGE_KEYSTORE} is not a tmpfs mount"
    chown oracle:oinstall "${STAGE_KEYSTORE}"
    chmod 0700 "${STAGE_KEYSTORE}"
    raw=$(dd if=/dev/urandom bs=48 count=1 2>/dev/null | base64)
    pw="${raw//[^A-Za-z0-9]/}"
    # kept in the tmpfs until item ks (mkstore needs it), removed in cleanup
    printf '%sAa1#\n' "${pw:0:20}" >"${STAGE_KEYSTORE}/.ks_pass"
    chown oracle:oinstall "${STAGE_KEYSTORE}/.ks_pass"
    chmod 0600 "${STAGE_KEYSTORE}/.ks_pass"
    as_oracle env MOS_USER="$(cat /run/secrets/mos_user)" "${ENGINE_DIR}/bin/au_keystore.sh" --create \
        --workdir "${STAGE_KEYSTORE}" --mos-pass-file /run/secrets/mos_pass \
        --ks-pass-file "${STAGE_KEYSTORE}/.ks_pass" --auto-login YES >"${EVIDENCE}/keystore_create.log" 2>&1 \
        || die "keystore creation failed (see keystore_create.log)"
    log_info "keystore created in tmpfs"
}

# download folder per purpose; the base zip is hard-linked in (same cache mount)
dl_folder() {
    local dir="${STAGE_PATCHES}/verify-$1"
    install -d -o oracle -g oinstall "${dir}"
    if [[ "${2:-}" == "base" && ! -f "${dir}/${BASE_ZIP}" ]]; then
        [[ -f "${STAGE_SOFTWARE}/${BASE_ZIP}" ]] || { log_warn "${BASE_ZIP} missing in software/"; echo "${dir}"; return 0; }
        [[ -f "${STAGE_PATCHES}/${BASE_ZIP}" ]] || cp "${STAGE_SOFTWARE}/${BASE_ZIP}" "${STAGE_PATCHES}/${BASE_ZIP}"
        ln "${STAGE_PATCHES}/${BASE_ZIP}" "${dir}/${BASE_ZIP}" 2>/dev/null || cp "${STAGE_PATCHES}/${BASE_ZIP}" "${dir}/"
        chown oracle:oinstall "${dir}/${BASE_ZIP}"
    fi
    echo "${dir}"
}

# pin: unversioned download -> patches_info.json -> au_patch_pin.sh pin file
item_pin_one() {
    local tag="$1" version="$2" patch="$3" dir ev="${EVIDENCE}/pin-$1" pin zips
    install -d "${ev}"
    dir=$(dl_folder "${tag}" "${4:-}")
    if ! au_engine "${ev}/download.log" AU_DOWNLOAD_FOLDER="${dir}" AU_LOG_DIR="/tmp/au-logs/pin-${tag}" \
        AU_TARGET_VERSION="${version}" AU_PATCH="${patch}" AU_GOLD_IMAGE=NO \
        -- -config "${ENGINE_DIR}/etc/au_patch.cfg" -patch -mode download -noconsole; then
        keep_logs "/tmp/au-logs/pin-${tag}" "${ev}/aulogs"
        result pin "FAIL" "${tag}: download ${patch} (target ${version}) failed, see pin-${tag}/download.log"
        return 1
    fi
    keep_logs "/tmp/au-logs/pin-${tag}" "${ev}/aulogs"
    find "${dir}" -maxdepth 1 -type f -printf '%f %s\n' | sort >"${ev}/folder_listing.txt"
    find "${dir}" -maxdepth 2 -name 'patches_info.json' -exec cp {} "${ev}/" \;
    cp "${dir}/au_patch.env" "${ev}/au_patch.env.txt" 2>/dev/null || true
    pin=$(grep -E '^AU_PATCH=' "${dir}/au_patch.env" 2>/dev/null || echo "no au_patch.env")
    zips=$(grep -oE 'p[0-9]+_[0-9A-Za-z]+_[A-Za-z0-9-]+\.zip' "${ev}/folder_listing.txt" | tr '\n' ' ')
    result pin "DONE" "${tag}: requested ${patch} target ${version} -> pin '${pin}'; zips: ${zips:-none}"
}

item_pin() {
    item_pin_one 19ru 19 "RU,OJVM,OPATCH,DPBP" base || true
    item_pin26
}

# 26ai: on ARM.X64 all three forms found no RU (runs 2026-12-17) - first
# success ends the list
item_pin26() {
    item_pin_one 26ru 26 "RU,OPATCH" \
        || item_pin_one 23ru 23 "RU,OPATCH" \
        || item_pin_one 26rec 26 "RECOMMENDED" || true
}

# relink an option set into a home and list libknlopt.a
relink_uniaud_on() {
    local oh="$1" lib="$1/rdbms/lib"
    as_oracle bash -c "cd '${lib}' && make -f ins_rdbms.mk uniaud_on ioracle ORACLE_HOME='${oh}'" >"${EVIDENCE}/opts/relink_source.log" 2>&1
    grep -q '^kzaiang\.o$' <<<"$(ar -t "${lib}/libknlopt.a")"
}

# opts (+cgi): source 19.32 with uniaud_on, target from the pinned 19c folder with
# source_home and create_gold_image (default name form)
item_opts() {
    local ev="${EVIDENCE}/opts" src_dir tgt_dir cfg marker
    install -d "${ev}" "${EVIDENCE}/cgi"
    src_dir=$(dl_folder 1932 base)
    if [[ ! -x "${SOURCE_HOME}/bin/oracle" ]]; then
        if ! au_engine "${ev}/source_download.log" AU_DOWNLOAD_FOLDER="${src_dir}" AU_LOG_DIR=/tmp/au-logs/src \
                AU_PATCH="RU:19.32,OJVM:19.32,OPATCH,DPBP" AU_GOLD_IMAGE=NO \
                -- -config "${ENGINE_DIR}/etc/au_patch.cfg" -patch -mode download -noconsole \
            || ! au_engine "${ev}/source_create_home.log" AU_DOWNLOAD_FOLDER="${src_dir}" AU_LOG_DIR=/tmp/au-logs/src \
                AU_PATCH="RU:19.32,OJVM:19.32,OPATCH,DPBP" AU_GOLD_IMAGE=NO AU_EDITION=EE AU_TARGET_HOME="${SOURCE_HOME}" \
                -- -config "${ENGINE_DIR}/etc/au_patch.cfg" -patch -mode create_home -noconsole; then
            keep_logs /tmp/au-logs/src "${ev}/aulogs-source"
            result opts "FAIL" "source home 19.32 not built, see opts/source_*.log"
            return 1
        fi
        keep_logs /tmp/au-logs/src "${ev}/aulogs-source"
    fi
    # like a host after the first install: root registers the central inventory
    # (/etc/oraInst.loc); without it the next runInstaller stops with INS-32035
    if [[ -x "${ORACLE_INVENTORY}/orainstRoot.sh" && ! -f /etc/oraInst.loc ]]; then
        "${ORACLE_INVENTORY}/orainstRoot.sh" >"${ev}/orainstRoot.log" 2>&1 || log_warn "orainstRoot.sh failed"
    fi
    if ! relink_uniaud_on "${SOURCE_HOME}"; then
        result opts "FAIL" "relink uniaud_on in the source home failed (opts/relink_source.log)"
        return 1
    fi
    ar -t "${SOURCE_HOME}/rdbms/lib/libknlopt.a" | sort >"${ev}/source_libknlopt.txt"
    tgt_dir="${STAGE_PATCHES}/verify-19ru"
    [[ -f "${tgt_dir}/au_patch.env" ]] || { result opts "OPEN" "no pinned 19c folder (item pin failed or not run)"; return 1; }
    # au_patch.cfg + create_gold_image (the template has no such line)
    cfg="/tmp/au_create_cgi.cfg"
    cp "${ENGINE_DIR}/etc/au_patch.cfg" "${cfg}"
    echo 'patch1.create_gold_image=db_goldimage_%RELEASE%_%UPDATE%_%TIMESTAMP%.zip' >>"${cfg}"
    chown oracle:oinstall "${cfg}"
    marker=/tmp/cgi.marker; touch "${marker}"
    local rc=0
    au_engine "${ev}/target_create_home.log" AU_DOWNLOAD_FOLDER="${tgt_dir}" AU_LOG_DIR=/tmp/au-logs/tgt \
        AU_PATCH="$(sed -n 's/^AU_PATCH=//p' "${tgt_dir}/au_patch.env")" AU_GOLD_IMAGE=NO \
        AU_SOURCE_HOME="${SOURCE_HOME}" AU_TARGET_HOME="${TARGET_HOME}" \
        -- -config "${cfg}" -patch -mode create_home -noconsole || rc=$?
    keep_logs /tmp/au-logs/tgt "${ev}/aulogs-target"
    grep -rhiE 'OPTIONS|SBO_|relink|uniaud|kzaiang' /tmp/au-logs/tgt 2>/dev/null | cut -c1-300 | sort -u >"${ev}/stage_options_lines.txt" || true
    grep -rhiE 'gold.?image|CGI_|CREATE_GOLD' /tmp/au-logs/tgt 2>/dev/null | cut -c1-300 | sort -u >"${EVIDENCE}/cgi/log_lines.txt" || true
    # AutoUpgrade moves the image into the download folder (a cache mount - no -xdev)
    find "${tgt_dir}" /tmp/au-logs/tgt -newer "${marker}" -name '*.zip' -printf '%p %s\n' 2>/dev/null >"${EVIDENCE}/cgi/created_zips.txt" || true
    if [[ "${rc}" -ne 0 || ! -x "${TARGET_HOME}/bin/oracle" ]]; then
        result opts "FAIL" "target create_home with source_home rc=${rc}, see opts/target_create_home.log"
        return 1
    fi
    ar -t "${TARGET_HOME}/rdbms/lib/libknlopt.a" | sort >"${ev}/target_libknlopt.txt"
    diff "${ev}/source_libknlopt.txt" "${ev}/target_libknlopt.txt" >"${ev}/libknlopt.diff" || true
    if grep -q '^kzaiang\.o$' "${ev}/target_libknlopt.txt"; then
        result opts "CONFIRMED" "uniaud_on (kzaiang.o) of the source home is linked in the target; diff lines: $(wc -l <"${ev}/libknlopt.diff")"
    else
        result opts "REFUTED" "target has no kzaiang.o although the source home has it; see opts/libknlopt.diff"
    fi
    if [[ -s "${EVIDENCE}/cgi/created_zips.txt" ]]; then
        result cgi "CONFIRMED" "create_gold_image=db_goldimage_%RELEASE%_%UPDATE%_%TIMESTAMP%.zip -> $(head -n 1 "${EVIDENCE}/cgi/created_zips.txt")"
    else
        result cgi "OPEN" "create_home ok but no *goldimage*.zip found; see cgi/log_lines.txt"
    fi
}

# cgi: a path is not a file name - expected PCB_CREATE_GOLD_IMAGE_INVALID_NAME early
item_cgi_bad() {
    local ev="${EVIDENCE}/cgi" cfg=/tmp/au_create_cgi_bad.cfg rc=0
    install -d "${ev}"
    [[ -x "${SOURCE_HOME}/bin/oracle" && -f "${STAGE_PATCHES}/verify-19ru/au_patch.env" ]] \
        || { result cgi "OPEN" "path form not tested: needs source home and pinned folder (items opts, pin)"; return 1; }
    cp "${ENGINE_DIR}/etc/au_patch.cfg" "${cfg}"
    echo 'patch1.create_gold_image=/opt/oracle/product/verify/gi/db_goldimage.zip' >>"${cfg}"
    chown oracle:oinstall "${cfg}"
    # a refusal comes in the checks; a run that starts extracting is stopped after 15 min
    timeout 900 runuser -u oracle -- env "${AU_COMMON[@]}" AU_DOWNLOAD_FOLDER="${STAGE_PATCHES}/verify-19ru" \
        AU_LOG_DIR=/tmp/au-logs/cgibad AU_PATCH="$(sed -n 's/^AU_PATCH=//p' "${STAGE_PATCHES}/verify-19ru/au_patch.env")" \
        AU_GOLD_IMAGE=NO AU_SOURCE_HOME="${SOURCE_HOME}" AU_TARGET_HOME="${CGI_BAD_HOME}" \
        "${ENGINE_DIR}/bin/au_run.sh" -config "${cfg}" -patch -mode create_home -noconsole >"${ev}/path_form.log" 2>&1 || rc=$?
    echo "rc=${rc}" >>"${ev}/path_form.log"
    keep_logs /tmp/au-logs/cgibad "${ev}/aulogs-path"
    if grep -rqE 'must resolve to a file name|INVALID_NAME' "${ev}/path_form.log" /tmp/au-logs/cgibad 2>/dev/null; then
        result cgi "CONFIRMED" "a path as create_gold_image is refused (invalid name), rc=${rc}"
    elif [[ "${rc}" -eq 124 ]]; then
        result cgi "REFUTED" "path form not refused in the checks - create_home ran 15 min, stopped"
    else
        result cgi "OPEN" "path form ended rc=${rc} without the invalid-name message, see cgi/path_form.log"
    fi
}

# ks: which tool shows the key pair PKEY1/PKEY2 of a real auto-login keystore
item_ks() {
    local ev="${EVIDENCE}/ks" oh rc=0 seen=""
    install -d "${ev}"
    for oh in "${TARGET_HOME}" "${SOURCE_HOME}" "${SE2_HOME}"; do [[ -x "${oh}/bin/mkstore" ]] && break; done
    [[ -x "${oh}/bin/mkstore" ]] || { result ks "OPEN" "no home with mkstore in this run (needs item opts or gise)"; return 1; }
    as_oracle env ORACLE_HOME="${oh}" PATH="${oh}/bin:/usr/bin:/bin" \
        "${ENGINE_DIR}/bin/au_keystore.sh" --check --workdir "${STAGE_KEYSTORE}" >"${ev}/au_keystore_check.log" 2>&1 || rc=$?
    echo "rc=${rc}" >>"${ev}/au_keystore_check.log"
    # mkstore asks for the wallet password on stdin; only entry names are printed
    runuser -u oracle -- env ORACLE_HOME="${oh}" "${oh}/bin/mkstore" -wrl "${STAGE_KEYSTORE}" -list \
        <"${STAGE_KEYSTORE}/.ks_pass" >"${ev}/mkstore_list.txt" 2>&1 || echo "rc=$?" >>"${ev}/mkstore_list.txt"
    runuser -u oracle -- env ORACLE_HOME="${oh}" "${oh}/bin/orapki" wallet display -wallet "${STAGE_KEYSTORE}" \
        >"${ev}/orapki_display.txt" 2>&1 </dev/null || echo "rc=$?" >>"${ev}/orapki_display.txt"
    grep -q 'PKEY1' "${ev}/mkstore_list.txt" && seen="${seen} mkstore"
    grep -q 'PKEY1' "${ev}/orapki_display.txt" && seen="${seen} orapki"
    result ks "DONE" "PKEY1 shown by:${seen:- neither}; au_keystore.sh --check rc=${rc} (home ${oh##*/})"
}

# gise: Oracle gold image + MRP, edition SE2 (LINUX.X64)
item_gise() {
    local ev="${EVIDENCE}/gise" dir rc=0
    install -d "${ev}"
    dir=$(dl_folder gise)
    if ! au_engine "${ev}/download.log" AU_DOWNLOAD_FOLDER="${dir}" AU_LOG_DIR=/tmp/au-logs/gise \
        AU_PATCH="RU:19.33,OPATCH,MRP" AU_GOLD_IMAGE=YES \
        -- -config "${ENGINE_DIR}/etc/au_patch.cfg" -patch -mode download -noconsole; then
        keep_logs /tmp/au-logs/gise "${ev}/aulogs"
        result gise "FAIL" "gold image download failed, see gise/download.log"
        return 1
    fi
    find "${dir}" -maxdepth 1 -type f -printf '%f %s\n' | sort >"${ev}/folder_listing.txt"
    find "${dir}" -maxdepth 2 -name 'patches_info.json' -exec cp {} "${ev}/" \;
    au_engine "${ev}/create_home.log" AU_DOWNLOAD_FOLDER="${dir}" AU_LOG_DIR=/tmp/au-logs/gise \
        AU_PATCH="$(sed -n 's/^AU_PATCH=//p' "${dir}/au_patch.env" 2>/dev/null || echo 'RU:19.33,OPATCH,MRP')" \
        AU_GOLD_IMAGE=YES AU_EDITION=SE2 AU_TARGET_HOME="${SE2_HOME}" \
        -- -config "${ENGINE_DIR}/etc/au_patch.cfg" -patch -mode create_home -noconsole || rc=$?
    keep_logs /tmp/au-logs/gise "${ev}/aulogs"
    if [[ "${rc}" -ne 0 || ! -x "${SE2_HOME}/bin/oracle" ]]; then
        result gise "FAIL" "create_home SE2 from gold image rc=${rc}, see gise/create_home.log"
        return 1
    fi
    runuser -u oracle -- env ORACLE_HOME="${SE2_HOME}" "${SE2_HOME}/OPatch/opatch" lspatches >"${ev}/lspatches.txt" 2>&1 || true
    ar -t "${SE2_HOME}/rdbms/lib/libknlopt.a" | sort >"${ev}/libknlopt.txt"
    grep -rhoE 'oracle_install_db_InstallEdition[^/]*|InstallEdition=[A-Z0-9]+|ORACLE_HOME_EDITION[^/]*' \
        "${SE2_HOME}/inventory" "${SE2_HOME}/install" 2>/dev/null | sort -u >"${ev}/edition_markers.txt" || true
    for f in "${SE2_HOME}"/lib/libedtn*.a; do [[ -f "${f}" ]] && { echo "${f##*/}:"; ar -t "${f}"; }; done >"${ev}/libedtn.txt" 2>&1
    runuser -u oracle -- env ORACLE_HOME="${SE2_HOME}" "${SE2_HOME}/bin/oraversion" -compositeVersion >"${ev}/oraversion.txt" 2>&1 || true
    result gise "DONE" "SE2 home from gold image built; edition markers: $(tr '\n' ' ' <"${ev}/edition_markers.txt"); lspatches $(grep -c ';' "${ev}/lspatches.txt") lines"
}

# Runs on every exit (trap): replace the MOS user in all evidence files; if it is
# still found afterwards, the evidence is removed. Never fails itself.
# gimrp: Oracle gold image plus an MRP pinned by patch number (LINUX.X64).
# Step 1 resolves the MRP number with a plain download (patches_info.json),
# step 2 downloads gold image + number and runs create_home.
item_gimrp() {
    local ev="${EVIDENCE}/gimrp" d1 d2 mrp rc=0 home="${ORACLE_BASE}/product/verify/gimrp"
    install -d "${ev}"
    d1=$(dl_folder mrpres)
    if ! au_engine "${ev}/resolve_download.log" AU_DOWNLOAD_FOLDER="${d1}" AU_LOG_DIR=/tmp/au-logs/mrpres \
        AU_PATCH="RU:19.33,MRP" AU_GOLD_IMAGE=NO \
        -- -config "${ENGINE_DIR}/etc/au_patch.cfg" -patch -mode download -noconsole; then
        keep_logs /tmp/au-logs/mrpres "${ev}/aulogs-resolve"
        result gimrp "FAIL" "download RU:19.33,MRP (no gold image) failed, see gimrp/resolve_download.log"
        return 1
    fi
    find "${d1}" -maxdepth 1 -type f -printf '%f %s\n' | sort >"${ev}/resolve_listing.txt"
    cp "${d1}/patches_info.json" "${ev}/resolve_patches_info.json" 2>/dev/null || true
    mrp=$(python3 -I -c 'import json,sys
d=json.load(open(sys.argv[1]))
print(" ".join(str(p["patchId"]) for p in d.get("patches",[]) if "MRP" in p.get("includedPatchApply",[]) or "MONTHLY" in p.get("description","").upper()))' \
        "${d1}/patches_info.json" 2>"${ev}/resolve_json.err" || true)
    mrp="${mrp%% *}"
    echo "mrp_patch_id=${mrp}" >"${ev}/mrp_id.txt"
    [[ "${mrp}" =~ ^[0-9]+$ ]] || { result gimrp "OPEN" "no MRP entry in patches_info.json of RU:19.33,MRP (see gimrp/resolve_patches_info.json)"; return 1; }
    d2=$(dl_folder gimrp)
    if ! au_engine "${ev}/download.log" AU_DOWNLOAD_FOLDER="${d2}" AU_LOG_DIR=/tmp/au-logs/gimrp \
        AU_PATCH="RU:19.33,OPATCH,${mrp}" AU_GOLD_IMAGE=YES \
        -- -config "${ENGINE_DIR}/etc/au_patch.cfg" -patch -mode download -noconsole; then
        keep_logs /tmp/au-logs/gimrp "${ev}/aulogs"
        result gimrp "FAIL" "download gold image + MRP ${mrp} failed, see gimrp/download.log"
        return 1
    fi
    find "${d2}" -maxdepth 1 -type f -printf '%f %s\n' | sort >"${ev}/folder_listing.txt"
    cp "${d2}/patches_info.json" "${ev}/" 2>/dev/null || true
    au_engine "${ev}/create_home.log" AU_DOWNLOAD_FOLDER="${d2}" AU_LOG_DIR=/tmp/au-logs/gimrp \
        AU_PATCH="$(sed -n 's/^AU_PATCH=//p' "${d2}/au_patch.env" 2>/dev/null || echo "RU:19.33,OPATCH,${mrp}")" \
        AU_GOLD_IMAGE=YES AU_EDITION=EE AU_TARGET_HOME="${home}" \
        -- -config "${ENGINE_DIR}/etc/au_patch.cfg" -patch -mode create_home -noconsole || rc=$?
    keep_logs /tmp/au-logs/gimrp "${ev}/aulogs"
    if [[ "${rc}" -ne 0 || ! -x "${home}/bin/oracle" ]]; then
        result gimrp "FAIL" "create_home gold image + MRP ${mrp} rc=${rc}, see gimrp/create_home.log"
        return 1
    fi
    runuser -u oracle -- env ORACLE_HOME="${home}" "${home}/OPatch/opatch" lspatches >"${ev}/lspatches.txt" 2>&1 || true
    if grep -q "^${mrp};" "${ev}/lspatches.txt"; then
        result gimrp "CONFIRMED" "gold image + MRP ${mrp} as separate zip -> MRP applied (opatch lspatches); zips: $(grep -c '\.zip ' "${ev}/folder_listing.txt")"
    else
        result gimrp "DONE" "create_home ok, MRP ${mrp} not listed by its own number - compare gimrp/lspatches.txt with gise/lspatches.txt"
    fi
}

redact() {
    local user files f
    [[ -d "${EVIDENCE}" && -s /run/secrets/mos_user ]] || return 0
    user=$(tr -d '\r\n' </run/secrets/mos_user)
    [[ -n "${user}" ]] || return 0
    files=$(grep -rlF -- "${user}" "${EVIDENCE}" 2>/dev/null || true)
    while IFS= read -r f; do
        [[ -n "${f}" ]] || continue
        sed -i "s|${user//|/\\|}|<MOS_USER>|g" "${f}" || true
    done <<<"${files}"
    if grep -rqF -- "${user}" "${EVIDENCE}" 2>/dev/null; then
        rm -rf "${EVIDENCE:?}"/* || true
        echo "evidence removed: MOS user still present after redaction" >"${SUMMARY}"
    fi
    chmod -R a+rX "${EVIDENCE}" 2>/dev/null || true
}

on_exit() {
    local rc=$?
    rm -f "${STAGE_KEYSTORE}/.ks_pass"
    if [[ "${rc}" -ne 0 && -d "${EVIDENCE}" ]]; then echo "verify_au.sh ended with rc=${rc}" >>"${SUMMARY}"; fi
    redact
}

main() {
    parse_args "$@"
    if [[ "${DRY_RUN}" == "TRUE" ]]; then
        log_info "DRY-RUN: items ${ITEMS} on ${ARCH} (${PLATFORM}), engine ${ENGINE_VERSION}"
        return 0
    fi
    trap on_exit EXIT
    setup
    prepare_keystore
    if has_item pin; then item_pin; elif has_item pin26; then item_pin26; fi
    if has_item opts; then item_opts || true; fi
    if has_item cgi; then item_cgi_bad || true; fi
    if has_item gise; then item_gise || true; fi
    if has_item gimrp; then item_gimrp || true; fi
    if has_item ks; then item_ks || true; fi
    log_info "summary:"
    cat "${SUMMARY}"
    # only /evidence is exported; the homes would only bloat the local build cache
    rm -rf "${ORACLE_BASE}/product/verify" "${ENGINE_DIR}" /tmp/au-logs /tmp/odb.tgz
}

main "$@"
# --- EOF ----------------------------------------------------------------------
