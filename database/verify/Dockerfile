# syntax=docker/dockerfile:1.7
# ------------------------------------------------------------------------------
# OraDBA - Oracle Database Infrastructure and Security, 5630 Muri, Switzerland
# ------------------------------------------------------------------------------
# Name.......: Dockerfile
# Author.....: Stefan Oehrli (oes) stefan.oehrli@oradba.ch
# Editor.....: Stefan Oehrli
# Date.......: 2026-12-17
# Version....: 0.3.0
# Purpose....: Lab verification of AutoUpgrade behaviours (odb_autoupgrade #20)
#              in the builder environment of the database image: same OS stage,
#              same builder packages, same secret/tmpfs/cache mounts. The only
#              output is the evidence directory (make verify-au exports it to
#              .work/verify-au-<arch>); no image is loaded.
# Notes......: Build context = repo root (.dockerignore keeps database/ only).
# Reference..: https://github.com/oehrlis/oradba-docker
# License....: Apache License Version 2.0, January 2004 as shown
#              at http://www.apache.org/licenses/
# ------------------------------------------------------------------------------

ARG OL_IMAGE=oraclelinux:8

FROM ${OL_IMAGE} AS base
ENV ORACLE_BASE=/opt/oracle \
    ORACLE_INVENTORY=/opt/oracle/oraInventory
COPY database/build/setup_os.sh /opt/oracle/build/setup_os.sh
RUN /opt/oracle/build/setup_os.sh --release 19 \
    && rm -rf /opt/oracle/build

FROM base AS verify
ARG TARGETARCH
ARG VERIFY_ITEMS=pin,opts,cgi,ks
ARG ENGINE_VERSION=0.6.5
ARG ENGINE_SHA256=c9c9fd7432b1efbe4cdd7c0afff0412aa8c1c0cf6d6a6e012a5bce19fc1cbba7
# changes with every make verify-au: the run is never served from the cache
ARG VERIFY_RUN_ID=0
COPY database/build/setup_builder.sh database/verify/verify_au.sh /opt/oracle/build/
RUN /opt/oracle/build/setup_builder.sh
# Same mounts as the image build; the patch cache id is shared with it
RUN --mount=type=secret,id=mos_user,uid=54321,mode=0400 \
    --mount=type=secret,id=mos_pass,uid=54321,mode=0400 \
    --mount=type=tmpfs,target=/stage/keystore \
    --mount=type=cache,id=oradba-au-patches-19-${TARGETARCH},target=/stage/patches,uid=54321,gid=54321 \
    --mount=type=bind,from=software,target=/stage/software,readonly \
    echo "verify run ${VERIFY_RUN_ID}" \
    && { /opt/oracle/build/verify_au.sh --items "${VERIFY_ITEMS}" --arch "${TARGETARCH}" \
        --engine-version "${ENGINE_VERSION}" --engine-sha256 "${ENGINE_SHA256}" \
        || echo "verify_au.sh failed - its exit trap wrote the rc to SUMMARY.txt and redacted the evidence"; }

FROM scratch AS evidence
COPY --from=verify /evidence /
