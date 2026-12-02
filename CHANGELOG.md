# Changelog

All notable changes to this project are documented here. Format:
[Keep a Changelog](https://keepachangelog.com/en/1.1.0/), versions: [SemVer](https://semver.org/).

## [Unreleased]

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
- Workarounds for three keystore defects of odb_autoupgrade 0.6.1, applied only to that version and named in
  the build log
