# syntax=docker/dockerfile:1.7
# ------------------------------------------------------------------------------
# OraDBA - Oracle Database Infrastructure and Security, 5630 Muri, Switzerland
# ------------------------------------------------------------------------------
# Name.......: Dockerfile
# Author.....: Stefan Oehrli (oes) stefan.oehrli@oradba.ch
# Editor.....: Stefan Oehrli
# Date.......: 2026-12-14
# Version....: 0.2.0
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
ARG ENGINE_VERSION=0.6.4
ARG ENGINE_SHA256=6da75fd5cd90f30f356ad78664eee64c7de60c970700ef88eed12deffc45c09e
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
# Stage oradba: lifecycle scripts (oradba release tarball, pinned by sha256)
# ------------------------------------------------------------------------------
FROM base AS oradba
ARG ORADBA_VERSION=1.2.0
ARG ORADBA_SHA256=c98ac29665da3fd67fd7606c387ed0b014cc6609c0cce52f210d65a52bae6e76
ADD --checksum=sha256:${ORADBA_SHA256} --chown=54321:54321 \
    https://github.com/oehrlis/oradba/releases/download/v${ORADBA_VERSION}/oradba-${ORADBA_VERSION}.tar.gz /tmp/oradba.tar.gz
USER 54321:54321
WORKDIR /tmp
# the installer refuses to run from inside the tree it installs - extract it alone
RUN tar -xzf oradba.tar.gz ./bin/oradba_install.sh \
    && if ! bash bin/oradba_install.sh --local /tmp/oradba.tar.gz --prefix /opt/oracle/local/oradba \
        --silent --no-update-profile >/tmp/install.log 2>&1; then cat /tmp/install.log; exit 1; fi

# ------------------------------------------------------------------------------
# Stage final: home, inventory, oradba, runtime (Oracle image interface)
# ------------------------------------------------------------------------------
FROM base AS final
ARG ORACLE_RU=19.33
ARG ORACLE_EDITION=EE
ARG IMAGE_VERSION=0.2.0
ARG ORADBA_VERSION=1.2.0
ARG DB_COMPONENTS=security
COPY --from=builder /opt/oracle/product /opt/oracle/product
COPY --from=builder /opt/oracle/oraInventory /opt/oracle/oraInventory
COPY --from=builder /opt/oracle/build-info /opt/oracle/build-info
COPY --from=oradba --chown=54321:54321 /opt/oracle/local/oradba /opt/oracle/local/oradba
COPY --chown=54321:54321 --chmod=0755 database/runtime/*.sh /opt/oracle/
RUN /opt/oracle/oraInventory/orainstRoot.sh >/dev/null \
    && "${ORACLE_HOME}/root.sh" >/dev/null \
    && install -d -o oracle -g oinstall -m 0755 /opt/oracle/scripts/extensions/setup \
        /opt/oracle/scripts/extensions/startup /opt/oracle/admin /opt/oracle/templates \
    && chown oracle:oinstall /opt/oracle/scripts /opt/oracle/scripts/setup /opt/oracle/scripts/startup \
    && ln -s /opt/oracle/scripts /docker-entrypoint-initdb.d \
    && echo "ORADBA_VERSION=${ORADBA_VERSION}" >>/opt/oracle/build-info/build.env \
    && echo "root scripts done"
ENV PATH=/opt/oracle/product/19c/dbhome_1/bin:/opt/oracle/product/19c/dbhome_1/OPatch:/opt/oracle/local/oradba/bin:/usr/sbin:/usr/bin:/sbin:/bin \
    LD_LIBRARY_PATH=/opt/oracle/product/19c/dbhome_1/lib \
    ORADBA_BIN=/opt/oracle/local/oradba/bin \
    ORADBA_LOG=/opt/oracle/local/oradba/log \
    RUN_FILE=runOracle.sh \
    CHECK_DB_FILE=checkDBStatus.sh \
    CHECK_DB_LOCK_FILE=checkDBLockStatus.sh \
    USER_SCRIPTS_FILE=runUserScripts.sh \
    PWD_FILE=setPassword.sh \
    STARTUP_FILE=startUp.sh \
    SHUT_DB_FILE=shutDown.sh \
    CONFIG_TCPS_FILE=configTcps.sh \
    CHECKPOINT_FILE_EXTN=.created \
    ENABLE_ARCHIVELOG=false \
    AUTO_DATAPATCH=true \
    DB_TEMPLATE=auto \
    DB_COMPONENTS=${DB_COMPONENTS} \
    HOOK_ERROR=stop \
    ENABLE_TCPS=false \
    TCPS_PORT=2484
LABEL org.opencontainers.image.title="oradba database ${ORACLE_RU} ${ORACLE_EDITION}" \
      org.opencontainers.image.version="${ORACLE_RU}" \
      org.opencontainers.image.source="https://github.com/oehrlis/oradba-docker" \
      org.opencontainers.image.licenses="Apache-2.0 (build code); Oracle software under Oracle license terms" \
      com.oradba.image.version="${IMAGE_VERSION}" \
      com.oradba.oradba.version="${ORADBA_VERSION}" \
      com.oradba.database.edition="${ORACLE_EDITION}" \
      com.oradba.database.build-info="/opt/oracle/build-info" \
      port.listener="1521" \
      port.oemexpress="5500" \
      port.tcps="2484" \
      volume.data="/opt/oracle/oradata" \
      volume.setup.location1="/opt/oracle/scripts/setup" \
      volume.setup.location2="/docker-entrypoint-initdb.d/setup" \
      volume.startup.location1="/opt/oracle/scripts/startup" \
      volume.startup.location2="/docker-entrypoint-initdb.d/startup"
USER 54321:54321
WORKDIR /home/oracle
EXPOSE 1521 2484 5500
# Interval 30 s; start period 30 min: a dbt create takes 18-23 min on arm64.
# No connect while create_lck is held (dbca), see checkDBLockStatus.sh.
HEALTHCHECK --interval=30s --timeout=30s --start-period=30m --retries=3 \
    CMD ["/bin/bash", "-c", "\"$ORACLE_BASE/$CHECK_DB_LOCK_FILE\" >/dev/null || exit 1"]
# Like the Oracle images: CMD without ENTRYPOINT, PID 1 = runOracle.sh (bash,
# trap + wait). Stop with a grace period: docker stop -t 120 / stop_grace_period: 2m
CMD ["/bin/bash", "-c", "exec $ORACLE_BASE/$RUN_FILE"]
