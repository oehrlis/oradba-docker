# oradba-docker

Container images for Oracle Database **Enterprise Edition and Standard Edition 2, 19c and 26ai**, each with a
defined release update, CSPU or MRP level - also on **Linux ARM**, where Oracle publishes no images with current
release updates. From outside the images behave like the Oracle container images (same environment variables,
paths, hooks and healthcheck), so a lab switches with one line. Differences: the patch level you choose and the
[OraDBA](https://github.com/oehrlis/oradba) tools for interactive work.

Status: **0.1.0 in progress** - the Oracle home image for 19c EE on Linux ARM builds; the database runtime
(create, start, stop, healthcheck like the Oracle images, automatic `datapatch` after an image switch) follows
with the OraDBA lifecycle release.

## How the image is built

<!-- markdownlint-disable MD013 MD060 -->
| Stage | Content | In the final image |
| --- | --- | --- |
| `base` | Oracle Linux (8 for 19c, 9 for 26ai), preinstall RPM, user `oracle` (54321), `/opt/oracle` layout | yes |
| `builder` | [odb_autoupgrade](https://github.com/oehrlis/odb_autoupgrade) (pinned): MOS keystore in a tmpfs, patch download in a cache mount, AutoUpgrade `create_home`, relink `uniaud_on`, slim | no - only home, inventory and build-info |
| `final` | Oracle home, inventory, root scripts, labels | - |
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
make test
```

`MOS_ITEM` selects the 1Password item (default `op://Secrets/Oracle-MOS`, fields `username` and `password`).

## Available levels

<!-- markdownlint-disable MD013 MD060 -->
| Release | Platform | RU | Patches | Base release |
| --- | --- | --- | --- | --- |
| 19c | Linux ARM | 19.33 | OJVM, OPatch, Data Pump bundle, CSPU 19.33.0.0.261117 | 19.19 ARM zip (`software/`) |
<!-- markdownlint-restore -->

Profiles: `database/config/<release>/<ru>.<arch>.profile` (odb_autoupgrade profile format).

## License

Build code: Apache License 2.0 ([LICENSE](LICENSE)). The Oracle software in a built image is subject to the Oracle
license terms; built images are not published.
