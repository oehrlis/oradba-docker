# syntax=docker/dockerfile:1.7
# ------------------------------------------------------------------------------
# OraDBA - Oracle Database Infrastructure and Security, 5630 Muri, Switzerland
# ------------------------------------------------------------------------------
# Name.......: Dockerfile
# Author.....: Stefan Oehrli (oes) stefan.oehrli@oradba.ch
# Editor.....: Stefan Oehrli
# Date.......: 2026-12-17
# Version....: 0.3.0
# Purpose....: Small tools image for Oracle AutoUpgrade without an Oracle home:
#              Oracle Linux 9 slim, a headless JRE and the public autoupgrade.jar.
#              For -version, -help and offline config validation (odb_autoupgrade
#              make validate-cfg), not for patching a database.
# Notes......: Build with "make au-tools-build" (linux/amd64 by default).
#              The jar is pinned by version and sha256. Oracle replaces the file
#              behind the public URL with every release, so a new jar fails the
#              checksum on purpose: "make au-tools-pin" prints the new pin.
#              An older jar from disk: --build-context aujar=<dir with autoupgrade.jar>
#              (the sha256 and version checks below still apply).
# Reference..: https://github.com/oehrlis/oradba-docker
# License....: Apache License Version 2.0, January 2004 as shown
#              at http://www.apache.org/licenses/
# ------------------------------------------------------------------------------

# pinned by digest (multi-arch index): a new upstream slim image is a deliberate bump
ARG OL_IMAGE=oraclelinux:9-slim@sha256:4ac8fed5b0ea2aa5c23abf70b22eb49adadaa13cf3d557365e476b6403a48e37
# the one pin of the jar (make au-tools-build / au-tools-pin read these two lines)
ARG AU_VERSION=26.7.3.261211
ARG AU_SHA256=9b50729088acfa4ce19a4ba7b02a4345e3dfc5cd1794dd916c78c9c95631028d

# ------------------------------------------------------------------------------
# Stage aujar: the public autoupgrade.jar, checked against the pinned sha256.
# A named build context "aujar" replaces this stage (local jar file).
# ------------------------------------------------------------------------------
FROM scratch AS aujar
ARG AU_SHA256
ADD --checksum=sha256:${AU_SHA256} https://download.oracle.com/otn-pub/otn_software/autoupgrade.jar /autoupgrade.jar

# ------------------------------------------------------------------------------
# Stage aulicense: the Oracle license and third-party notices shipped inside the
# jar, extracted as plain files so they sit visibly next to the jar in the image
# (Oracle Free Use Terms: redistribution includes a copy of the license).
# unzip stays in this stage.
# ------------------------------------------------------------------------------
FROM ${OL_IMAGE} AS aulicense
# hadolint ignore=DL3041
RUN microdnf -y install --nodocs --setopt=install_weak_deps=0 unzip && microdnf clean all
COPY --from=aujar /autoupgrade.jar /tmp/autoupgrade.jar
RUN mkdir -p /license \
    && unzip -p /tmp/autoupgrade.jar resources/Oracle/LICENSE.txt > /license/LICENSE.txt \
    && unzip -p /tmp/autoupgrade.jar resources/Oracle/THIRD_PARTY_LICENSES.txt > /license/THIRD_PARTY_LICENSES.txt \
    && test -s /license/LICENSE.txt && test -s /license/THIRD_PARTY_LICENSES.txt

# ------------------------------------------------------------------------------
# Stage final: OS, JRE, jar, license files, non-root user
# ------------------------------------------------------------------------------
FROM ${OL_IMAGE} AS final
ARG AU_VERSION
ARG AU_SHA256
# AutoUpgrade refuses Java > 21 (JavaVersionValidation); 8 to 21 pass the checks
ARG JAVA_PACKAGE=java-21-openjdk-headless
ARG IMAGE_VERSION=0.3.0
SHELL ["/bin/bash", "-o", "pipefail", "-c"]
# shadow-utils for useradd only, removed again; gettext for envsubst (config rendering).
# Packages unpinned on purpose: the base is pinned by digest, a rebuild takes the
# current JRE security updates (the Java major is fixed by JAVA_PACKAGE).
# hadolint ignore=DL3041
RUN microdnf -y install --nodocs --setopt=install_weak_deps=0 "${JAVA_PACKAGE}" gettext shadow-utils \
    && groupadd -g 54321 oinstall \
    && useradd -u 54321 -g oinstall -m -d /home/oracle oracle \
    && microdnf -y remove shadow-utils \
    && install -d -m 0755 /opt/autoupgrade \
    && microdnf clean all \
    && rm -rf /var/cache/yum /var/cache/dnf /var/lib/dnf/history* /var/log/dnf* /tmp/*
# the directory exists already: COPY --chmod would also set 0644 on a directory it creates
COPY --from=aujar --chmod=0644 /autoupgrade.jar /opt/autoupgrade/autoupgrade.jar
COPY --from=aulicense --chmod=0644 /license/LICENSE.txt /license/THIRD_PARTY_LICENSES.txt /opt/autoupgrade/
# Same checks for the downloaded and for a local jar: sha256 and the version AutoUpgrade reports
RUN echo "${AU_SHA256}  /opt/autoupgrade/autoupgrade.jar" | sha256sum -c - \
    && v=$(java -jar /opt/autoupgrade/autoupgrade.jar -version | awk '$1 == "build.version" {print $2}') \
    && if [ "${v}" != "${AU_VERSION}" ]; then echo "ERROR: jar reports ${v:-no version}, AU_VERSION is ${AU_VERSION}" >&2; exit 1; fi \
    && echo "autoupgrade.jar ${v} ok"
ENV AU_JAR=/opt/autoupgrade/autoupgrade.jar
LABEL org.opencontainers.image.title="oradba AutoUpgrade tools ${AU_VERSION}" \
      org.opencontainers.image.description="Oracle Linux 9 slim, headless JRE and the public autoupgrade.jar - config validation without an Oracle home" \
      org.opencontainers.image.version="${AU_VERSION}" \
      org.opencontainers.image.source="https://github.com/oehrlis/oradba-docker" \
      org.opencontainers.image.licenses="Apache-2.0 (build code); autoupgrade.jar under Oracle license terms, see /opt/autoupgrade/LICENSE.txt" \
      com.oradba.image.version="${IMAGE_VERSION}" \
      com.oradba.autoupgrade.version="${AU_VERSION}" \
      com.oradba.autoupgrade.sha256="${AU_SHA256}" \
      com.oradba.java.package="${JAVA_PACKAGE}"
USER 54321:54321
WORKDIR /home/oracle
# docker run <image> -version | -help | -patch -config <cfg> -mode download -noconsole
ENTRYPOINT ["java", "-jar", "/opt/autoupgrade/autoupgrade.jar"]
CMD ["-version"]
