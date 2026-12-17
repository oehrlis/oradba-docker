# oradba-docker - Claude Code Context

## Kontext

Container images for Oracle Database **EE and SE2, 19c and 26ai**, each with a defined RU/MRP/CSPU level, also on
Linux ARM (Oracle publishes no ARM images with current RUs). Oracle Free stays the image Oracle builds - not here.
Layer S2 (images) of the lab architecture; consumers are the labs in `oradba-labs` (`DB19_IMAGE` /
`DB26_IMAGE` in `lab.env`). This repo is **public**: working state (`tasks/`) and private references
(plan, PKM) live in the gitignored `CLAUDE.local.md` and `tasks/`.

## Rules

- From outside the images behave like the Oracle images (Docker and Podman): env variables, paths
  (`/opt/oracle/oradata`, `scripts/setup|startup`, `oradata/dbconfig/<SID>`), markers, log lines, healthcheck.
  Contract: `oradba-labs/docs/setup-contract.md`
- Oracle home only via the `odb_autoupgrade` engine CLI (pinned release + sha256), never `autoupgrade.jar`
  directly and never a hand-made zip install
- DB lifecycle logic (dbca, datapatch, start/stop, status) lives in `oradba` - this repo only has the container
  glue. Reuse across Docker, OCI and Ansible
- Multi-stage: nothing of the build (Java, AutoUpgrade, keystore, zips, compilers) in the final image;
  `make test` proves it
- No binaries, no passwords, no registry namespace/tenancy/PAR in the repo. MOS login only as BuildKit secret
  from 1Password (`op://Secrets/Oracle-MOS`)
- 19c on Oracle Linux 8 (19.19 ARM installer needs `libnsl.so.2`), 26ai on Oracle Linux 9
- `ORACLE_HOME` fixed like Oracle (`/opt/oracle/product/19c/dbhome_1`), RU only in labels and build-info
- `make check` (shellcheck, hadolint, markdownlint, gitleaks) before every commit/tag

## Commands

```bash
make check-software                 # base release zip in software/ (name, size, SHA256)
make build RU=19.33 EDITION=EE      # image oradba/database:19.33-ee (MOS login from 1Password)
make test                           # checks inside the image + size
make au-tools-build au-tools-test   # AutoUpgrade tools image (public jar, no MOS, no Oracle home)
make lint | secrets | check | tag
```

## Task management

`tasks/open-work.md` is the one checkbox file of this repo - `tasks/` is local and gitignored (public repo).

## Rules (always active)

@.claude/rules/shell-scripts.md
@.claude/rules/markdown-lint.md
