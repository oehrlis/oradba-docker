# ------------------------------------------------------------------------------
# OraDBA - Oracle Database Infrastructure and Security, 5630 Muri, Switzerland
# ------------------------------------------------------------------------------
# Name.......: Makefile
# Author.....: Stefan Oehrli (oes) stefan.oehrli@oradba.ch
# Purpose....: Build, test and lint the oradba-docker images
# Notes......: make build RU=19.33 EDITION=EE   (MOS credentials from 1Password)
# License....: Apache License Version 2.0
# ------------------------------------------------------------------------------
SHELL := /bin/bash
.DEFAULT_GOAL := help

VERSION  := $(shell cat VERSION)
RELEASE  ?= 19
RU       ?= 19.33
EDITION  ?= EE
ARCH     ?= $(shell uname -m | sed -e 's/aarch64/arm64/' -e 's/x86_64/amd64/')
IMAGE    ?= oradba/database
TAG      ?= $(RU)-$(shell echo $(EDITION) | tr '[:upper:]' '[:lower:]')
# 1Password item with MOS username/password (read inside the recipe only)
MOS_ITEM ?= op://Secrets/Oracle-MOS
# 19c needs Oracle Linux 8 (19.19 ARM installer needs libnsl.so.2), 26ai OL9.
# OL8 pinned by digest: a new oraclelinux:8 rebuilds every stage (home included)
OL8_IMAGE ?= oraclelinux:8@sha256:05d79f2609e834b409117d2f7c1656aac3bb8264df69fac0f2d45b61a2afccda
OL_IMAGE ?= $(if $(filter 19,$(RELEASE)),$(OL8_IMAGE),oraclelinux:9)
# image change test: the older image the data is created with (make test-upgrade)
FROM_RU  ?=
WORK     ?= .work

SHELL_FILES := $(wildcard bin/*.sh database/build/*.sh database/runtime/*.sh database/test/*.sh)

.PHONY: help
help: ## Show this help
	@grep -E '^[a-z-]+:.*## ' $(MAKEFILE_LIST) | awk -F ':.*## ' '{printf "  %-16s %s\n", $$1, $$2}'
	@echo "  variables: RELEASE=$(RELEASE) RU=$(RU) EDITION=$(EDITION) ARCH=$(ARCH) IMAGE=$(IMAGE):$(TAG) OL_IMAGE=$(OL_IMAGE)"

.PHONY: check-software
check-software: ## Verify the base release zip in software/ (name, size, SHA256)
	@bin/check_software.sh --release $(RELEASE) --arch $(ARCH)

.PHONY: build
build: check-software ## Build IMAGE:TAG (RELEASE, RU, EDITION, ARCH); MOS login from 1Password
	@d=$$(mktemp -d); trap 'rm -rf "$$d"' EXIT; \
	op read "$(MOS_ITEM)/username" --out-file "$$d/mos_user" >/dev/null || { echo "ERROR: op read failed - unlock 1Password or run: eval \$$(op signin)" >&2; exit 1; }; \
	op read "$(MOS_ITEM)/password" --out-file "$$d/mos_pass" >/dev/null || { echo "ERROR: op read failed" >&2; exit 1; }; \
	echo "build $(IMAGE):$(TAG) - $(RELEASE) RU $(RU) $(EDITION) linux/$(ARCH) on $(OL_IMAGE)"; \
	docker buildx build --load --platform "linux/$(ARCH)" -f database/Dockerfile \
		--build-context software=./software \
		--secret id=mos_user,src="$$d/mos_user" --secret id=mos_pass,src="$$d/mos_pass" \
		--build-arg OL_IMAGE=$(OL_IMAGE) --build-arg ORACLE_RELEASE=$(RELEASE) \
		--build-arg ORACLE_RU=$(RU) --build-arg ORACLE_EDITION=$(EDITION) --build-arg IMAGE_VERSION=$(VERSION) \
		-t $(IMAGE):$(TAG) .

.PHONY: test test-image test-runtime test-upgrade test-tcps
test: test-image test-runtime ## Image checks + runtime lifecycle (create, restart, stop, hook error; ~25 min)

test-image: ## Check IMAGE:TAG from inside (RU, uniaud_on, root scripts, oradba, no build leftovers) and its size
	@docker image inspect $(IMAGE):$(TAG) >/dev/null 2>&1 || { echo "ERROR: image $(IMAGE):$(TAG) not found - run make build" >&2; exit 1; }
	@docker run --rm -v "$(CURDIR)/database/build/check_image.sh:/tmp/check_image.sh:ro" $(IMAGE):$(TAG) bash /tmp/check_image.sh $(RU)
	@echo "image size: $$(docker image inspect $(IMAGE):$(TAG) --format '{{.Size}}' | awk '{printf "%.1f GB", $$1/1e9}')"

test-runtime: ## Lifecycle from outside: empty dir -> create + setup/, restart + startup/, clean stop, hook error
	@database/test/test_runtime.sh --image $(IMAGE):$(TAG) --work $(WORK)

test-tcps: ## TCPS: create with ENABLE_TCPS=true, login over TCPS, restart keeps the certificate, disable (~25 min)
	@database/test/test_runtime.sh --image $(IMAGE):$(TAG) --tcps --work $(WORK)

test-upgrade: ## Image change FROM_RU -> RU on the same data, datapatch on start (make test-upgrade FROM_RU=19.32)
	@[ -n "$(FROM_RU)" ] || { echo "ERROR: FROM_RU missing (e.g. make test-upgrade FROM_RU=19.32)" >&2; exit 1; }
	@database/test/test_runtime.sh --image $(IMAGE):$(TAG) --from $(IMAGE):$(FROM_RU)-$(shell echo $(EDITION) | tr '[:upper:]' '[:lower:]') --work $(WORK)

.PHONY: lint lint-shell lint-docker lint-markdown
lint: lint-shell lint-docker lint-markdown ## Run all linters

lint-shell: ## shellcheck all shell scripts
	@shellcheck --shell=bash $(SHELL_FILES)
	@echo "shellcheck: $(words $(SHELL_FILES)) files clean"

lint-docker: ## hadolint the Dockerfiles
	@hadolint database/Dockerfile
	@echo "hadolint: clean"

lint-markdown: ## markdownlint all Markdown files
	@markdownlint '**/*.md'
	@echo "markdownlint: clean"

# CI tool versions (.github/workflows/lint.yml) - local brew versions can differ:
# hadolint 2.12 (old action) flagged DL3006 on FROM ${OL_IMAGE}, 2.15 does not
SHELLCHECK_IMAGE   ?= koalaman/shellcheck:v0.11.0
HADOLINT_IMAGE     ?= hadolint/hadolint:v2.15.1
MARKDOWNLINT_CLI   ?= markdownlint-cli@0.50.1

.PHONY: lint-ci
lint-ci: ## Lint with exactly the CI tool versions (pinned containers / npx)
	@docker run --rm -v "$(CURDIR):/mnt" -w /mnt $(SHELLCHECK_IMAGE) --shell=bash $(SHELL_FILES)
	@echo "shellcheck ($(SHELLCHECK_IMAGE)): clean"
	@docker run --rm -i $(HADOLINT_IMAGE) < database/Dockerfile
	@echo "hadolint ($(HADOLINT_IMAGE)): clean"
	@npx --yes $(MARKDOWNLINT_CLI) '**/*.md'
	@echo "markdownlint ($(MARKDOWNLINT_CLI)): clean"

.PHONY: secrets
secrets: ## gitleaks over the working tree and the git history
	@gitleaks detect --source . --no-banner --redact
	@# working tree incl. untracked files; skip files over 10 MB (software zip)
	@gitleaks detect --source . --no-git --no-banner --redact --max-target-megabytes 10
	@echo "gitleaks: .work/ excluded (.gitleaks.toml - local test runs, gitignored)"

.PHONY: check
check: lint secrets ## Lint + secret scan (run before every commit and tag)

.PHONY: tag
tag: check lint-ci ## Tag v$(VERSION) and push branch + tag (CI tool versions first)
	@git diff --quiet && git diff --cached --quiet || { echo "ERROR: working tree not clean" >&2; exit 1; }
	@git tag -a "v$(VERSION)" -m "oradba-docker v$(VERSION)"
	@git push origin "$$(git rev-parse --abbrev-ref HEAD)"
	@git push origin "v$(VERSION)"
	@echo "pushed branch and tag v$(VERSION)"
