# software - base release zips (not in git)

AutoUpgrade downloads release updates, OJVM, OPatch, Data Pump bundle and CSPU/MRP itself (MOS login from
1Password). It never downloads the **19c base release**, and Oracle Update Advisor gold images exist for x86-64
only. Until the builds switch to gold images, the base release zip is a one-time manual download into this
directory. `make build` checks name, size and SHA256 (`bin/check_software.sh`) and names the download page if the
file is missing.

<!-- markdownlint-disable MD013 MD060 -->
| Release | Platform | File | Size (bytes) | Source |
| --- | --- | --- | --- | --- |
| 19c (19.19) | Linux ARM (aarch64) | `LINUX.ARM64_1919000_db_home.zip` | 2'415'583'176 | [Oracle 19c for Linux ARM](https://www.oracle.com/database/technologies/oracle19c-linux-arm64-downloads.html) (Oracle login, license acceptance) |
<!-- markdownlint-restore -->

SHA256 values: `database/config/<release>/base.<arch>.env`.

```bash
cp ~/Downloads/LINUX.ARM64_1919000_db_home.zip software/
make check-software
```

The zip reaches the build only through the named build context `software` (bind mount in the builder stage) - it
is never copied into an image layer.
