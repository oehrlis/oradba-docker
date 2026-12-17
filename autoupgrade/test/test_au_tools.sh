#!/usr/bin/env bash
# ------------------------------------------------------------------------------
# OraDBA - Oracle Database Infrastructure and Security, 5630 Muri, Switzerland
# ------------------------------------------------------------------------------
# Name.......: test_au_tools.sh
# Author.....: Stefan Oehrli (oes) stefan.oehrli@oradba.ch
# Editor.....: Stefan Oehrli
# Date.......: 2026-12-17
# Version....: 0.3.0
# Purpose....: Check the AutoUpgrade tools image from outside: jar version vs
#              label, non-root user, Java <= 21, no package manager leftovers,
#              and offline config validation (a valid config reaches the MOS
#              keystore stage, a broken one stops with its VCP message).
# Notes......: Configs go in over stdin (no bind mount - works on Docker Desktop
#              without file sharing and on CI runners). All runs --network none.
#              AutoUpgrade ends both validation runs with exit code 1 - the
#              verdict comes from the message, each with its counter-pattern.
# Reference..: https://github.com/oehrlis/oradba-docker
# License....: Apache License Version 2.0, January 2004 as shown
#              at http://www.apache.org/licenses/
# ------------------------------------------------------------------------------
# CHANGE LOG:
# 2026-12-17  oes  Initial release                                    0.3.0
# ------------------------------------------------------------------------------
set -euo pipefail
SCRIPT_NAME=$(basename "$0")
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
IMAGE=""
PLATFORM="linux/amd64"
FAILURES=0
# AutoUpgrade messages the verdicts rely on (AutoUpgrade 26.7)
MSG_KEYSTORE="requires MOS credentials to be loaded into keystore"
MSG_CSPU="CSPU patches are not available for Linux"

usage() {
    cat <<EOF
Usage: ${SCRIPT_NAME} --image <name:tag> [--platform linux/amd64]

  Check the AutoUpgrade tools image (make au-tools-test).

Options:
  -i, --image     Image to check (required)
  -p, --platform  Platform to run (default linux/amd64)
  -d, --dry-run   Accepted for the OraDBA flag set (the test changes nothing)
  -y, --yes       Accepted for the OraDBA flag set
      --delete    Accepted for the OraDBA flag set (nothing to delete)
  -h, --help      Show this help
EOF
}

parse_args() {
    while [[ $# -gt 0 ]]; do
        case "$1" in
            -i | --image) IMAGE="${2:?--image needs a value}"; shift 2 ;;
            -p | --platform) PLATFORM="${2:?--platform needs a value}"; shift 2 ;;
            -d | --dry-run | -y | --yes | --delete) shift ;;
            -h | --help) usage; exit 0 ;;
            *) echo "ERROR: unknown option $1" >&2; usage >&2; exit 2 ;;
        esac
    done
    if [[ -z "${IMAGE}" ]]; then
        echo "ERROR: --image missing" >&2
        exit 2
    fi
}

ok() { echo "OK    $*"; }
fail() {
    echo "FAIL  $*" >&2
    FAILURES=$((FAILURES + 1))
}

# run one bash command line in the image (offline, stdin passed through)
run_sh() {
    docker run --rm -i --platform "${PLATFORM}" --network none --entrypoint bash "${IMAGE}" -c "$1"
}

# validate one config (stdin) the way odb_autoupgrade does offline: -mode download
validate_cfg() {
    local cfg="$1"
    # shellcheck disable=SC2016 # ${AU_JAR} expands inside the container, not here
    run_sh 'mkdir -p /tmp/au/logs /tmp/au/keystore /tmp/au/patches && cat >/tmp/au/x.cfg \
        && java -jar "${AU_JAR}" -patch -config /tmp/au/x.cfg -mode download -noconsole' <"${cfg}" 2>&1 || true
}

check_version() {
    local label out version
    label=$(docker image inspect "${IMAGE}" --format '{{ index .Config.Labels "com.oradba.autoupgrade.version" }}')
    # default CMD is -version
    out=$(docker run --rm --platform "${PLATFORM}" --network none "${IMAGE}")
    version=$(awk '$1 == "build.version" {print $2}' <<<"${out}")
    if [[ -n "${version}" && "${version}" == "${label}" ]]; then
        ok "autoupgrade.jar -version ${version} = label com.oradba.autoupgrade.version"
    else
        fail "jar reports '${version}', label says '${label}'"
    fi
}

check_runtime() {
    local out uid java_major
    out=$(run_sh 'id -u; java -version 2>&1 | head -n 1; command -v useradd microdnf dnf yum || true; ls /var/cache/dnf /var/cache/yum 2>/dev/null || true')
    uid=$(head -n 1 <<<"${out}")
    java_major=$(sed -n -E '2s/.*version "([0-9]+).*/\1/p' <<<"${out}")
    if [[ "${uid}" == "54321" ]]; then ok "runs as uid 54321 (oracle)"; else fail "runs as uid '${uid}'"; fi
    if [[ -n "${java_major}" && "${java_major}" -ge 8 && "${java_major}" -le 21 ]]; then
        ok "Java ${java_major} (AutoUpgrade accepts 8 to 21)"
    else
        fail "Java major '${java_major}' - AutoUpgrade refuses Java > 21"
    fi
    if grep -q useradd <<<"${out}"; then fail "useradd left in the image"; else ok "no useradd (shadow-utils removed)"; fi
    if grep -qE '/(dnf|yum)$' <<<"${out}"; then fail "dnf/yum present"; else ok "no dnf/yum (slim base)"; fi
}

check_license() {
    local out
    # shellcheck disable=SC2016  # $f expands inside the container shell
    out=$(run_sh 'for f in LICENSE.txt THIRD_PARTY_LICENSES.txt; do test -s "/opt/autoupgrade/$f" && echo "present $f"; done; head -n 5 /opt/autoupgrade/LICENSE.txt')
    if grep -qx "present LICENSE.txt" <<<"${out}" && grep -qx "present THIRD_PARTY_LICENSES.txt" <<<"${out}" \
        && grep -qi "oracle" <<<"${out}"; then
        ok "Oracle license and third-party notices next to the jar (/opt/autoupgrade)"
    else
        fail "license files missing or empty in /opt/autoupgrade:"
        printf '%s\n' "${out}" >&2
    fi
}

check_valid_cfg() {
    local out
    out=$(validate_cfg "${SCRIPT_DIR}/valid_download.cfg")
    if grep -qF "${MSG_KEYSTORE}" <<<"${out}" && ! grep -qE 'VCP_|ConfigurationError|not available|Consider' <<<"${out}"; then
        ok "valid config passes the checks and stops at the MOS keystore (offline)"
    else
        fail "valid config did not reach the keystore stage:"
        printf '%s\n' "${out}" >&2
    fi
}

check_broken_cfg() {
    local out
    out=$(validate_cfg "${SCRIPT_DIR}/broken_cspu.cfg")
    if grep -qF "${MSG_CSPU}" <<<"${out}" && ! grep -qF "${MSG_KEYSTORE}" <<<"${out}"; then
        ok "broken config (CSPU on Linux 19c) stops in the config check"
    else
        fail "broken config was not refused:"
        printf '%s\n' "${out}" >&2
    fi
}

main() {
    parse_args "$@"
    if ! docker image inspect "${IMAGE}" >/dev/null 2>&1; then
        echo "ERROR: image ${IMAGE} not found - run make au-tools-build" >&2
        exit 1
    fi
    echo "check ${IMAGE} (${PLATFORM})"
    check_version
    check_runtime
    check_license
    check_valid_cfg
    check_broken_cfg
    echo "image size: $(docker image inspect "${IMAGE}" --format '{{.Size}}' | awk '{printf "%.0f MB", $1/1e6}')"
    if [[ "${FAILURES}" -gt 0 ]]; then
        echo "ERROR: ${FAILURES} check(s) failed" >&2
        exit 1
    fi
    echo "all checks passed"
}

main "$@"
