# Changelog

All notable changes to this project are documented here. Format:
[Keep a Changelog](https://keepachangelog.com/en/1.1.0/), versions: [SemVer](https://semver.org/).

## [Unreleased]

### Added

- Runtime test: stuck archiver (`make test-runtime`) - recovery area limit set below usage, forced log switches; the
  probe must return exit 6 and the healthcheck must not be healthy, after restoring the limit both are 0 again.
  Needs a built image, not run yet
- AutoUpgrade tools image (`autoupgrade/Dockerfile`, odb_autoupgrade issue #21): Oracle Linux 9 slim (digest
  pinned), `java-21-openjdk-headless`, the public `autoupgrade.jar` 26.7.3.261211 pinned by sha256, user `oracle`
  (54321), `envsubst`, no package manager left. Entry point `java -jar autoupgrade.jar`, default `-version`.
  Image name `ghcr.io/oehrlis/oradba-au-tools:<AutoUpgrade version>`, built locally only. A local jar replaces the
  download through the named build context `aujar` (same sha256 and version check). The Oracle license and the
  third-party notices from the jar sit as plain files next to it (`/opt/autoupgrade/LICENSE.txt`,
  `THIRD_PARTY_LICENSES.txt`), extracted in a separate stage so `unzip` stays out of the image
- `make au-tools-build`, `make au-tools-test` (`autoupgrade/test/test_au_tools.sh`: jar version = label, uid,
  Java <= 21, no `useradd`/`dnf`, license files present, a valid download config reaches the MOS keystore stage
  offline, a broken one - CSPU on Linux 19c - stops in the config check; configs go in over stdin, runs with
  `--network none`) and `make au-tools-pin` (public jar against the pin, changes nothing)
- `.github/workflows/au-tools-publish.yml`: build, test and push to ghcr.io, manual start only, push off by default
- `make verify-au` (`database/verify/`, odb_autoupgrade issue #20): AutoUpgrade lab checks in the builder
  environment of the image (same OS stage, builder packages, secret/tmpfs/cache mounts) - patch pin from
  `patches_info.json` (19c, 26ai), binary options from `source_home`, `create_gold_image` value form, key pair check
  with `mkstore`/`orapki`, SE2 from an Oracle gold image, gold image plus MRP by patch number (the last two
  `ARCH=amd64`). Only the evidence leaves the build (`--output` to `.work/verify-au-<arch>-<time>`); the MOS user
  is replaced in every file and `make` checks the exported tree for it again. A failed item never stops the run.
  Optional: no other target calls it
- `SOFTWARE` (default `./software`): directory of the base release zip for `build`, `check-software` and
  `verify-au` - a worktree points it to the main checkout

### Changed

- `ORADBA_VERSION` 1.2.0 -> 1.3.1 (both Dockerfile stages) and `ORADBA_SHA256` pin moved along
  (`cbf6593e...`, checked against the release's `.sha256` asset): `oradba_dbctl.sh status --check` returns exit 6 for an
  open database that is stuck (archiver STOPPED/FAILED, destination in ERROR, recovery area full, instance not
  ACTIVE; oradba issue 246). The healthcheck already treats every non-zero probe as unhealthy; with exit 6 the
  container stays up (pmon runs, no alert-log tail kill). `checkDBStatus.sh` documents the new code
- `make lint`, `make lint-ci` and the lint workflow cover `autoupgrade/Dockerfile` and `autoupgrade/test/*.sh`

## [0.2.0] - 2026-12-14

### Added

- `ENABLE_TCPS=true` (default `false`): `configTcps.sh` in `/opt/oracle` with the interface of the Oracle image
  script (arguments `[PORT] [HOSTNAME] [WALLET_PWD]` and `disable`, `TCPS_PORT` default 2484,
  `TCPS_CERTS_LOCATION` with `cert.crt` + `client.key`; server wallet `oradata/dbconfig/<SID>/.tls-wallet`, client
  wallet `oradata/clientWallet/<SID>`). `runOracle.sh` calls it on every start after create/start, before
  `DATABASE IS READY TO USE!`. Unlike Oracle the wallet and certificate are kept (finding from the seclab TCPS
  work: Oracle rebuilds both on every start and clients lose the trust); a new one only with `--force`, after the
  self-signed certificate expired, or when the mounted certificate files changed. `oradba_tcps.info` in the wallet
  records source and SHA256 fingerprint. `ENABLE_TCPS=false` with an existing endpoint logs that it stays.
  `TCPS_PORT` 1521 or not a number stops the container. `EXPOSE 2484`, label `port.tcps`
- `make test-tcps` (`test_runtime.sh --tcps`): create with `ENABLE_TCPS=true`, `tnsping` and SYSTEM login over TCPS
  (`NETWORK_PROTOCOL=tcps`), restart -> same fingerprint and the client wallet copied before the restart still
  connects, start with `ENABLE_TCPS=false` -> endpoint stays, `configTcps.sh disable` -> listener without TCPS.
  `check_image.sh`: `configTcps.sh` present, `orapki` present, unknown `ENABLE_TCPS` and `TCPS_PORT=1521` are errors

### Changed

- `test_runtime.sh`: the cleanup removes only the containers of its own mode, so `make test`, `make test-tcps` and
  `make test-upgrade` can run at the same time
- `make secrets`: `.gitleaks.toml` (default rules) excludes `.work/` - `make test-tcps` leaves test wallets
  (`ewallet.p12`) there and the working-tree scan failed on them; the run prints that `.work/` is excluded. A
  PKCS12 file outside `.work/` is still found (checked 2026-12-14)

## [0.1.0] - 2026-12-13

### Security

- Public repo: `tasks/`, `.claude/aitk.toml`, `CLAUDE.local.md`, `prompts/` and `.mcp.json` gitignored, `tasks/`
  and `aitk.toml` untracked (files stay local, no history rewrite); private references moved from `CLAUDE.md`
  to `CLAUDE.local.md` (Rule claude-code "Public Repos")
- `tasks` can be a symlink to a local working-notes folder; `.gitignore` matches `tasks` without the trailing
  slash, which only matches directories, not the symlink

### Added

- Repository scaffold: Makefile (`build`, `test`, `check-software`, `lint`, `secrets`, `check`, `tag`), lint CI,
  aitk integration
- `database/Dockerfile` with three stages: `base` (Oracle Linux, preinstall RPM), `builder` (Oracle home via the
  odb_autoupgrade engine: MOS keystore in tmpfs, patch download in a cache mount, `create_home`, relink
  `uniaud_on`, slim) and `final` (home, inventory, root scripts, labels - no build tools)
- 19c RU 19.33 on Linux ARM: profile with RU, OJVM, OPatch, Data Pump bundle and CSPU 19.33.0.0.261117; base
  release 19.19 ARM from `software/` with pinned SHA256
- `database/build/check_image.sh`: image test (RU, patches, Unified Auditing pure mode, root scripts, no build
  leftovers)
- Database runtime with the interface of the Oracle Database images (labs-M2): `runOracle.sh` as PID 1 (`CMD`
  without `ENTRYPOINT`, bash with `trap` and `wait`), `runUserScripts.sh`, `checkDBStatus.sh`,
  `checkDBLockStatus.sh`, `setPassword.sh`, `startUp.sh`, `shutDown.sh` in `/opt/oracle`. The work is done by
  OraDBA 1.2.0 (new `oradba` stage, release tarball pinned by sha256): create with `oradba_dbca.sh` (template
  `dbt`, components from build argument `DB_COMPONENTS`, default `security`), start with `oradba_dbctl.sh`,
  `oradba_datapatch.sh --apply` on start (`AUTO_DATAPATCH`), probe `oradba_dbctl.sh status --check`. Lock chain
  `create_lck`/`exist_lck`/`.nochk` with `flock`; healthcheck interval 30 s, start period 30 min; hooks stop at
  the first error with script and exit code (`HOOK_ERROR`); password from `/run/secrets/oracle_pwd` or
  `ORACLE_PWD`, passed on stdin; unknown switch values stop the container
- `database/test/test_runtime.sh` and `make test-runtime` (part of `make test`): create on an empty directory
  with `setup/` hook, restart with `startup/` hook, `docker stop` with clean shutdown in the alert log, failing
  hook; `make test-upgrade FROM_RU=19.32`: image change on the same data with datapatch
- 19c RU 19.32 ARM profile (previous RU, for the image change test)
- `check_image.sh`: runtime checks (OraDBA, entrypoint scripts, dry run, unknown switch value, healthcheck)
- Engine odb_autoupgrade 0.6.4 (published asset, sha256 `6da75fd5...c09e`; 0.6.3 fixed the keystore defects
  found here, 0.6.4 the AU_PATCH validation on -version and -load_password); the interim 0.6.1 workarounds and
  perl in the builder are gone, `--check --allow-unverified` replaces the exit-2 handling. Every engine call
  gets AU_PLATFORM, AU_TARGET_VERSION and AU_GOLD_IMAGE from the profile (download, create_home and deploy
  validate AU_PATCH, also from the pin file of the download cache - CSPU is valid on ARM only)

### Changed

- `oraclelinux:8` pinned by digest (`OL8_IMAGE` in the Makefile): a new upstream image invalidated every stage
  including the 9-minute home build
- `make test` = `test-image` (former `test`) + `test-runtime`

### Fixed

- CI lint was red on every push: the hadolint action v3.1.0 ships hadolint 2.12.0, which flags DL3006 on
  `FROM ${OL_IMAGE}`; locally 2.15.1 is clean. CI now runs pinned containers with the local versions (shellcheck
  0.11.0, hadolint 2.15.1, markdownlint-cli 0.50.1), every step runs even after a failure, and `make lint-ci`
  runs the same versions locally (`make tag` depends on it)

### Measured

- 2026-12-02, Docker Desktop arm64: `make build RU=19.33 EDITION=EE` green - builder RUN 8.9 min (download from
  cache, `create_home` 8.7 min, relink `uniaud_on` 7 s), slim 8.1 -> 5.9 GB; image `oradba/database:19.33-ee`
  10.2 GB (layers: OS 307 MB, preinstall 347 MB, home 6.23 GB); `make test` 17/17 green. gcc stays as dependency
  of the Oracle preinstall RPM
- 2026-12-02, engine 0.6.3: build green again (`create_home` 7.8 min), `make test` all checks passed, 10.2 GB
- 2026-12-03, engine 0.6.4: build green, no [ERROR] line in the full build log, `make test` all checks passed
- 2026-12-11, runtime: dbt create with `security` (CATALOG, CATPROC, XDB, OWM, OLS, DV - all VALID; the 19.27
  `dbmsdg.sql` defect of `trivadis/ora_db` is not in the own 19.33 home) 17-20 min on arm64 with 4 GB; restart
  with `datapatch -prereq` 25-30 s; `docker stop` clean in 20-50 s, no ORA-00600 with bash as PID 1 (no tini
  needed); `make test` 53 checks green. `make build RU=19.32` 19.32 image (home layer from scratch) green
