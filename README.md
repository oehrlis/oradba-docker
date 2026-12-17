# oradba-docker

Container images for Oracle Database **Enterprise Edition and Standard Edition 2, 19c and 26ai**, each with a
defined release update, CSPU or MRP level - also on **Linux ARM**, where Oracle publishes no images with current
release updates. From outside the images behave like the Oracle container images (same environment variables,
paths, hooks and healthcheck), so a lab switches with one line. Differences: the patch level you choose and the
[OraDBA](https://github.com/oehrlis/oradba) tools for interactive work.

Status: **0.1.0 in progress** - 19c EE on Linux ARM builds and runs: the database runtime creates, starts and
stops the database like the Oracle images and runs `datapatch` on start after an image change.

## How the image is built

<!-- markdownlint-disable MD013 MD060 -->
| Stage | Content | In the final image |
| --- | --- | --- |
| `base` | Oracle Linux (8 for 19c, 9 for 26ai), preinstall RPM, user `oracle` (54321), `/opt/oracle` layout | yes |
| `builder` | [odb_autoupgrade](https://github.com/oehrlis/odb_autoupgrade) (pinned): MOS keystore in a tmpfs, patch download in a cache mount, AutoUpgrade `create_home`, relink `uniaud_on`, slim | no - only home, inventory and build-info |
| `oradba` | [OraDBA](https://github.com/oehrlis/oradba) release tarball (pinned by sha256), installed to `/opt/oracle/local/oradba` | only the installed tree |
| `final` | Oracle home, inventory, root scripts, OraDBA, runtime (`runOracle.sh` and helpers), labels, healthcheck | - |
<!-- markdownlint-restore -->

The MOS login reaches the build only as BuildKit secret (from 1Password); the keystore exists only in the tmpfs of
one `RUN`; the base release zip comes through a bind mount. `make test` checks that the final image contains no
Java, AutoUpgrade, keystore, zip or compiler.

## Build

Prerequisites: Docker with buildx, 1Password CLI with an item holding the MOS username and password, about 25 GB
free disk, and the base release zip (one-time manual download, see [software/README.md](software/README.md)).

```bash
cp ~/Downloads/LINUX.ARM64_1919000_db_home.zip software/
make build RU=19.33 EDITION=EE      # oradba/database:19.33-ee
make test-image                     # checks inside the image (1 min)
make test                           # plus the lifecycle from outside (about 25 min, see below)
make test-upgrade FROM_RU=19.32     # image change 19.32 -> 19.33 on the same data (needs both images)
```

`MOS_ITEM` selects the 1Password item (default `op://Secrets/Oracle-MOS`, fields `username` and `password`).

## Run

The interface is the one of the Oracle Database images (`container-registry.oracle.com/database/enterprise`):

```bash
docker run -d --name db19 --memory 4g -p 127.0.0.1:1521:1521 \
    -e ORACLE_SID=CDB19 -e ORACLE_PDB=PDB1 -e ENABLE_ARCHIVELOG=true \
    -v "$PWD/oradata:/opt/oracle/oradata" \
    -v "$PWD/setup:/opt/oracle/scripts/setup:ro" -v "$PWD/startup:/opt/oracle/scripts/startup:ro" \
    --secret oracle_pwd ... \
    oradba/database:19.33-ee
docker stop -t 120 db19               # clean SHUTDOWN IMMEDIATE (compose: stop_grace_period: 2m)
```

<!-- markdownlint-disable MD013 MD060 -->
| Item | Behaviour |
| --- | --- |
| Data | `/opt/oracle/oradata` (UID 54321, bind mount of an empty directory works): data files in `<SID>/`, recovery area in `fast_recovery_area/`, spfile, password file, network files and oratab in `dbconfig/<SID>/`, marker `.<SID>.created` |
| Empty data directory | creates the database (`oradba_dbca.sh --template-type dbt`, about 17 min on arm64 with `security`), then `setup/` hooks once, then `startup/` hooks |
| Existing database | starts it (`oradba_dbctl.sh start -p`), `datapatch` when the SQL patch level differs from the home (`oradba_datapatch.sh --apply`), then `startup/` hooks |
| Partial database | a create that failed leaves `oradata/<SID>` without marker in place for inspection; the next start stops with a hint instead of deleting it (Oracle deletes it) |
| Hooks | `*.sh` (bash, as `oracle`) and `*.sql` (`sqlplus / as sysdba`) in sort order, from `/opt/oracle/scripts/{setup,startup}` (= `/docker-entrypoint-initdb.d/...`). The first failing hook stops the container with script name and exit code (`HOOK_ERROR=stop`); a SQL hook reports errors through its own `WHENEVER SQLERROR EXIT` |
| Password | `/run/secrets/oracle_pwd` or `ORACLE_PWD` for SYS, SYSTEM and PDBADMIN; without one a password is generated and printed once. Change it later with `setPassword.sh` |
| Healthcheck | lock chain of the EE images (`checkDBLockStatus.sh`): no database connect while the create or start runs, then `oradba_dbctl.sh status --check` (exit codes of `checkDBStatus.sh`); interval 30 s, start period 30 min |
| Stop | SIGTERM/SIGINT -> `SHUTDOWN IMMEDIATE` (abort after `ORADBA_SHUTDOWN_TIMEOUT`, 90 s), listener stop, exit 0. Maintenance without ending the container: `shutDown.sh immediate` / `startUp.sh` |
| Log lines | `DATABASE IS READY TO USE!`, `DATABASE SETUP WAS NOT SUCCESSFUL!` and the alert log tail as in the Oracle images, own lines start with `ORADBA:` |
<!-- markdownlint-restore -->

Environment (Oracle names): `ORACLE_SID` (ORCLCDB), `ORACLE_PDB` (ORCLPDB1), `ORACLE_PWD`, `ORACLE_CHARACTERSET`
(AL32UTF8), `ENABLE_ARCHIVELOG`, `ENABLE_FORCE_LOGGING`, `INIT_SGA_SIZE` / `INIT_PGA_SIZE` (MB, both or none).
Additions:

<!-- markdownlint-disable MD013 MD060 -->
| Variable | Values | Default |
| --- | --- | --- |
| `AUTO_DATAPATCH` | `true` / `false` - datapatch on start after an image change | `true` |
| `DB_TEMPLATE` | `auto` / `dbt` / `seed` / `clone` - `auto` is `clone` when an RMAN backup of `oradba_dbclone.sh` (with `oradba_clone.info`) is mounted below `/opt/oracle/templates`, else `dbt` | `auto` |
| `DB_COMPONENTS` | `minimal` / `security` (+ Label Security, Database Vault installed, not enabled) / `full` | build argument, `security` |
| `HOOK_ERROR` | `stop` / `continue` | `stop` |
| `ENABLE_TCPS` | `true` / `false` - TCPS endpoint on every start (`configTcps.sh`), wallet and certificate kept | `false` |
| `TCPS_PORT` | TCPS port inside the container (not 1521) | `2484` |
| `TCPS_HOSTNAME` | certificate CN and `HOST` in the client `tnsnames.ora` | `localhost` |
| `TCPS_CERTS_LOCATION` | directory with `cert.crt` (server certificate, then chain) and `client.key` instead of a self-signed certificate | - |
<!-- markdownlint-restore -->

An unknown value of any switch stops the container with an error - never a silent default.

**TCPS** (`ENABLE_TCPS=true`) works like the Oracle images - server wallet in `oradata/dbconfig/<SID>/.tls-wallet`,
client wallet with `tnsnames.ora` and `sqlnet.ora` in `oradata/clientWallet/<SID>`, `configTcps.sh` with the
Oracle arguments (`[PORT] [HOSTNAME] [WALLET_PWD]`, `disable`) - with one difference: the wallet and the
certificate are **kept** across starts, clients keep trusting the same certificate. Oracle's script builds both
again on every call. A new wallet comes only with `configTcps.sh --force`, when the self-signed certificate has
expired (warning 30 days before), or when the files in `TCPS_CERTS_LOCATION` changed (rotation). Each start logs
the certificate subject and SHA256 fingerprint. `ENABLE_TCPS=false` on a database with TCPS removes nothing (a log
line says so); `docker exec <container> /opt/oracle/configTcps.sh disable` removes it. The client `sqlnet.ora`
points to `./` like Oracle's: use it from the wallet directory, or set `WALLET_LOCATION` on the client. Publish
the port with `-p 127.0.0.1:2484:2484`.

**Image change only upwards.** A new image with a higher RU on existing data runs `datapatch` on start. The way
back does not work: a database on a higher RU uses a newer time zone file, and the lower home fails with
ORA-01804 - keep a backup of `oradata` before switching. A different major release (19c -> 26ai) is an upgrade
and is refused.

**Podman:** build with `--format docker` (the OCI format drops the healthcheck); rootless with
`--userns keep-id:uid=54321,gid=54321` so the bind-mounted data directory belongs to `oracle`.

## Available levels

<!-- markdownlint-disable MD013 MD060 -->
| Release | Platform | RU | Patches | Base release |
| --- | --- | --- | --- | --- |
| 19c | Linux ARM | 19.33 | OJVM, OPatch, Data Pump bundle, CSPU 19.33.0.0.261117 | 19.19 ARM zip (`software/`) |
| 19c | Linux ARM | 19.32 | OJVM, OPatch, Data Pump bundle (previous RU, for the image change test) | 19.19 ARM zip (`software/`) |
<!-- markdownlint-restore -->

Profiles: `database/config/<release>/<ru>.<arch>.profile` (odb_autoupgrade profile format).

## AutoUpgrade lab checks

`make verify-au` runs AutoUpgrade behaviours that [odb_autoupgrade](https://github.com/oehrlis/odb_autoupgrade)
documents as not yet verified in the builder environment of this image (same OS stage, packages and mounts, MOS
login from 1Password) and exports only the evidence to `.work/verify-au-<arch>-<time>/` (`SUMMARY.txt` plus logs
per item). No image is loaded. The target is optional: `make build`, `test`, `check` and `tag` never call it. Run
it when the pinned AutoUpgrade or engine release changes and odb_autoupgrade needs new evidence.

```bash
make verify-au VERIFY_ITEMS=pin,opts,cgi,ks              # arm64: patch pin, source_home options, create_gold_image, key pair
make verify-au ARCH=amd64 VERIFY_ITEMS=gise,gimrp        # LINUX.X64 gold images: SE2, MRP by patch number (emulated)
```

## AutoUpgrade tools image

A second, small image for Oracle AutoUpgrade **without an Oracle home**: Oracle Linux 9 slim, a headless JRE 21 and
the public `autoupgrade.jar` (no MOS login). It serves `-version`, `-help` and the offline validation of
AutoUpgrade configs, e.g. for [odb_autoupgrade](https://github.com/oehrlis/odb_autoupgrade) `make validate-cfg`.
It does not patch or upgrade databases.

```bash
make au-tools-build        # ghcr.io/oehrlis/oradba-au-tools:<AutoUpgrade version>, linux/amd64
make au-tools-test         # -version = label, uid 54321, Java <= 21, valid and broken config (offline)
make au-tools-pin          # version and sha256 of the jar behind the public URL against the pin
docker run --rm ghcr.io/oehrlis/oradba-au-tools:26.7.3.261211              # -version
docker run --rm -i --network none --entrypoint bash ghcr.io/oehrlis/oradba-au-tools:26.7.3.261211 \
    -c 'mkdir -p /tmp/au/logs /tmp/au/keystore /tmp/au/patches && cat >/tmp/au/x.cfg &&
        java -jar "$AU_JAR" -patch -config /tmp/au/x.cfg -mode download -noconsole' < my_download.cfg
```

<!-- markdownlint-disable MD013 MD060 -->
| Item | Behaviour |
| --- | --- |
| Jar | pinned by version and sha256 (`ARG AU_VERSION` / `AU_SHA256` at the top of `autoupgrade/Dockerfile`); the version is also the image tag and the label `com.oradba.autoupgrade.version`. Oracle replaces the file behind the public URL with every release: the build then fails on the checksum, `make au-tools-pin` prints the new values |
| Older jar | `make au-tools-build AU_JAR_DIR=<dir with autoupgrade.jar>` uses a local file (named build context `aujar`); the sha256 and version checks still apply |
| Java | `java-21-openjdk-headless` (build argument `JAVA_PACKAGE`). AutoUpgrade refuses Java above 21; the documentation names 8 to 11, 17 and 21 pass the checks |
| Platform | `linux/amd64` by default (`AU_PLATFORM`), emulated on Apple Silicon; the jar itself is platform independent |
| Validation result | AutoUpgrade ends a validation run without MOS credentials with exit code 1 in both cases. Valid: the run reaches the download stage (`Operation requires MOS credentials to be loaded into keystore`). Invalid: it stops while processing the config with its message (e.g. `CSPU patches are not available for Linux ...`) and never reaches the keystore line |
| License | `autoupgrade.jar` is distributed under the Oracle Free Use Terms and Conditions. The image carries the license and the third-party notices from the jar as plain files next to it: `/opt/autoupgrade/LICENSE.txt` and `THIRD_PARTY_LICENSES.txt` (`make au-tools-test` checks them) |
| Content | jar in `/opt/autoupgrade` (`AU_JAR`), `envsubst` for rendering templates, user `oracle` (54321), no package manager, no Oracle software besides the jar; about 550 MB, 205 MB of it the JRE |
| Registry | the name fits `ghcr.io`; `.github/workflows/au-tools-publish.yml` builds, tests and pushes, started by hand only (`workflow_dispatch`). Consumers pin the digest |
<!-- markdownlint-restore -->

## License

Build code: Apache License 2.0 ([LICENSE](LICENSE)). The Oracle software in a built image is subject to the Oracle
license terms; built database images are not published. The AutoUpgrade tools image contains only the public
`autoupgrade.jar` and its Oracle license files (see above).
