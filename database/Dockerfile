# syntax=docker/dockerfile:1.7
# ------------------------------------------------------------------------------
# OraDBA - Oracle Database Infrastructure and Security, 5630 Muri, Switzerland
# ------------------------------------------------------------------------------
# Name.......: Dockerfile
# Author.....: Stefan Oehrli (oes) stefan.oehrli@oradba.ch
# Editor.....: Stefan Oehrli
# Date.......: 2026-12-02
# Version....: 0.1.0
# Purpose....: Oracle Database EE/SE2 image with a defined RU/CSPU/MRP level.
#              The Oracle home is built by AutoUpgrade (odb_autoupgrade engine)
#              in a builder stage; nothing of the build lands in the final image.
# Notes......: Build with "make build" (MOS credentials via BuildKit secrets,
#              base release zip via the named build context "software").
#              Stages: base (OS) -> builder (home) -> final (home + runtime).
# Reference..: https://github.com/oehrlis/oradba-docker
# License....: Apache License Version 2.0, January 2004 as shown
#              at http://www.apache.org/licenses/
# ------------------------------------------------------------------------------

ARG OL_IMAGE=oraclelinux:8

# ------------------------------------------------------------------------------
# Stage base: OS, preinstall RPM (oracle user 54321 and groups), directories
# ------------------------------------------------------------------------------
FROM ${OL_IMAGE} AS base
ARG ORACLE_RELEASE=19
ENV ORACLE_BASE=/opt/oracle \
    ORACLE_HOME=/opt/oracle/product/19c/dbhome_1 \
    ORACLE_INVENTORY=/opt/oracle/oraInventory
COPY database/build/setup_os.sh /opt/oracle/build/setup_os.sh
RUN /opt/oracle/build/setup_os.sh --release "${ORACLE_RELEASE}" \
    && rm -rf /opt/oracle/build

# ------------------------------------------------------------------------------
# Stage builder: AutoUpgrade download + create_home, relink, slim
# ------------------------------------------------------------------------------
FROM base AS builder
ARG ORACLE_RELEASE=19
ARG ORACLE_RU=19.33
ARG ORACLE_EDITION=EE
ARG TARGETARCH
ARG ENGINE_VERSION=0.6.1
ARG ENGINE_SHA256=198fbc48fe56d53920aae6e5f5954f26f214f42343409a091efce4bfad37bc8b
COPY database/build/setup_builder.sh database/build/build_home.sh /opt/oracle/build/
COPY database/config/${ORACLE_RELEASE}/ /opt/oracle/build/config/
RUN /opt/oracle/build/setup_builder.sh
# One RUN for keystore, download and create_home: the auto-login keystore is
# host-bound and lives only in the tmpfs of this RUN; MOS credentials come from
# BuildKit secrets; patches are kept in a cache mount, never in a layer.
RUN --mount=type=secret,id=mos_user,uid=54321,mode=0400 \
    --mount=type=secret,id=mos_pass,uid=54321,mode=0400 \
    --mount=type=tmpfs,target=/stage/keystore \
    --mount=type=cache,id=oradba-au-patches-${ORACLE_RELEASE}-${TARGETARCH},target=/stage/patches,uid=54321,gid=54321 \
    --mount=type=bind,from=software,target=/stage/software,readonly \
    /opt/oracle/build/build_home.sh \
        --release "${ORACLE_RELEASE}" --ru "${ORACLE_RU}" --edition "${ORACLE_EDITION}" \
        --arch "${TARGETARCH}" --engine-version "${ENGINE_VERSION}" --engine-sha256 "${ENGINE_SHA256}"

# ------------------------------------------------------------------------------
# Stage final: home and inventory only, root scripts, labels
# ------------------------------------------------------------------------------
FROM base AS final
ARG ORACLE_RU=19.33
ARG ORACLE_EDITION=EE
ARG IMAGE_VERSION=0.1.0
COPY --from=builder /opt/oracle/product /opt/oracle/product
COPY --from=builder /opt/oracle/oraInventory /opt/oracle/oraInventory
COPY --from=builder /opt/oracle/build-info /opt/oracle/build-info
RUN /opt/oracle/oraInventory/orainstRoot.sh >/dev/null \
    && "${ORACLE_HOME}/root.sh" >/dev/null \
    && echo "root scripts done"
ENV PATH=/opt/oracle/product/19c/dbhome_1/bin:/opt/oracle/product/19c/dbhome_1/OPatch:/usr/sbin:/usr/bin:/sbin:/bin \
    LD_LIBRARY_PATH=/opt/oracle/product/19c/dbhome_1/lib
LABEL org.opencontainers.image.title="oradba database ${ORACLE_RU} ${ORACLE_EDITION}" \
      org.opencontainers.image.version="${ORACLE_RU}" \
      org.opencontainers.image.source="https://github.com/oehrlis/oradba-docker" \
      org.opencontainers.image.licenses="Apache-2.0 (build code); Oracle software under Oracle license terms" \
      com.oradba.image.version="${IMAGE_VERSION}" \
      com.oradba.database.edition="${ORACLE_EDITION}" \
      com.oradba.database.build-info="/opt/oracle/build-info"
USER 54321:54321
WORKDIR /home/oracle
# The database runtime (create/start/stop/healthcheck like the Oracle images)
# follows with the oradba lifecycle release; until then the image is the home.
CMD ["/bin/bash"]
