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
# directory with the base release zip (a worktree points it to the main checkout)
SOFTWARE ?= ./software

# AutoUpgrade tools image (autoupgrade/Dockerfile): version and sha256 of the jar are
# pinned once, as ARG defaults in the Dockerfile - read from there, not repeated here
AU_TOOLS_IMAGE ?= ghcr.io/oehrlis/oradba-au-tools
AU_VERSION     := $(shell sed -n -e 's/^ARG AU_VERSION=//p' autoupgrade/Dockerfile)
AU_SHA256      := $(shell sed -n -e 's/^ARG AU_SHA256=//p' autoupgrade/Dockerfile)
AU_PLATFORM    ?= linux/amd64
# optional: directory with an autoupgrade.jar to use instead of the download
AU_JAR_DIR     ?=
AU_JAR_URL     := https://download.oracle.com/otn-pub/otn_software/autoupgrade.jar

SHELL_FILES := $(wildcard bin/*.sh database/build/*.sh database/runtime/*.sh database/test/*.sh database/verify/*.sh autoupgrade/test/*.sh)
DOCKERFILES := database/Dockerfile database/verify/Dockerfile autoupgrade/Dockerfile
# AutoUpgrade lab verification (odb_autoupgrade #20): pin opts cgi ks (arm64/amd64), gise (amd64)
VERIFY_ITEMS ?= pin,opts,cgi,ks

.PHONY: help
help: ## Show this help
	@grep -E '^[a-z-]+:.*## ' $(MAKEFILE_LIST) | awk -F ':.*## ' '{printf "  %-16s %s\n", $$1, $$2}'
	@echo "  variables: RELEASE=$(RELEASE) RU=$(RU) EDITION=$(EDITION) ARCH=$(ARCH) IMAGE=$(IMAGE):$(TAG) OL_IMAGE=$(OL_IMAGE)"

.PHONY: check-software
check-software: ## Verify the base release zip in software/ (name, size, SHA256)
	@bin/check_software.sh --release $(RELEASE) --arch $(ARCH) --software $(SOFTWARE)

.PHONY: build
build: check-software ## Build IMAGE:TAG (RELEASE, RU, EDITION, ARCH); MOS login from 1Password
	@d=$$(mktemp -d); trap 'rm -rf "$$d"' EXIT; \
	op read "$(MOS_ITEM)/username" --out-file "$$d/mos_user" >/dev/null || { echo "ERROR: op read failed - unlock 1Password or run: eval \$$(op signin)" >&2; exit 1; }; \
	op read "$(MOS_ITEM)/password" --out-file "$$d/mos_pass" >/dev/null || { echo "ERROR: op read failed" >&2; exit 1; }; \
	echo "build $(IMAGE):$(TAG) - $(RELEASE) RU $(RU) $(EDITION) linux/$(ARCH) on $(OL_IMAGE)"; \
	docker buildx build --load --platform "linux/$(ARCH)" -f database/Dockerfile \
		--build-context software=$(SOFTWARE) \
		--secret id=mos_user,src="$$d/mos_user" --secret id=mos_pass,src="$$d/mos_pass" \
		--build-arg OL_IMAGE=$(OL_IMAGE) --build-arg ORACLE_RELEASE=$(RELEASE) \
		--build-arg ORACLE_RU=$(RU) --build-arg ORACLE_EDITION=$(EDITION) --build-arg IMAGE_VERSION=$(VERSION) \
		-t $(IMAGE):$(TAG) .

.PHONY: verify-au
verify-au: ## AutoUpgrade lab checks in the builder (VERIFY_ITEMS, ARCH); evidence -> WORK/verify-au-ARCH
	@d=$$(mktemp -d); trap 'rm -rf "$$d"' EXIT; \
	op read "$(MOS_ITEM)/username" --out-file "$$d/mos_user" >/dev/null || { echo "ERROR: op read failed - unlock 1Password or run: eval \$$(op signin)" >&2; exit 1; }; \
	op read "$(MOS_ITEM)/password" --out-file "$$d/mos_pass" >/dev/null || { echo "ERROR: op read failed" >&2; exit 1; }; \
	out="$(WORK)/verify-au-$(ARCH)-$$(date +%Y%m%d-%H%M%S)"; \
	echo "verify-au items $(VERIFY_ITEMS) linux/$(ARCH) -> $$out"; \
	docker buildx build --platform "linux/$(ARCH)" -f database/verify/Dockerfile --target evidence \
		--build-context software=$(SOFTWARE) \
		--secret id=mos_user,src="$$d/mos_user" --secret id=mos_pass,src="$$d/mos_pass" \
		--build-arg OL_IMAGE=$(OL8_IMAGE) --build-arg VERIFY_ITEMS=$(VERIFY_ITEMS) \
		--build-arg VERIFY_RUN_ID="$$(date +%s)" \
		--output type=local,dest="$$out" . \
	&& { [ -s "$$out/SUMMARY.txt" ] || { echo "ERROR: no SUMMARY.txt in $$out" >&2; exit 1; }; \
		u=$$(tr -d '\r\n' < "$$d/mos_user"); [ -n "$$u" ] || { echo "ERROR: empty MOS user" >&2; exit 1; }; \
		if grep -rqF -- "$$u" "$$out"; then rm -rf "$$out"; echo "ERROR: MOS user found in the evidence - removed $$out" >&2; exit 1; fi; \
		echo "evidence checked: MOS user not present"; cat "$$out/SUMMARY.txt"; }

.PHONY: test test-image test-runtime test-upgrade test-tcps
test: test-image test-runtime ## Image checks + runtime lifecycle (create, restart, stop, hook error; ~25 min)

test-image: ## Check IMAGE:TAG from inside (RU, uniaud_on, root scripts, oradba, no build leftovers) and its size
	@docker image inspect $(IMAGE):$(TAG) >/dev/null 2>&1 || { echo "ERROR: image $(IMAGE):$(TAG) not found - run make build" >&2; exit 1; }
	@docker run --rm -v "$(CURDIR)/database/build/check_image.sh:/tmp/check_image.sh:ro" $(IMAGE):$(TAG) bash /tmp/check_image.sh $(RU)
	@echo "image size: $$(docker image inspect $(IMAGE):$(TAG) --format '{{.Size}}' | awk '{printf "%.1f GB", $$1/1e9}')"

test-runtime: ## Lifecycle from outside: empty dir -> create + setup/, restart + startup/, clean stop, stuck archiver (probe 6), hook error
	@database/test/test_runtime.sh --image $(IMAGE):$(TAG) --work $(WORK)

test-tcps: ## TCPS: create with ENABLE_TCPS=true, login over TCPS, restart keeps the certificate, disable (~25 min)
	@database/test/test_runtime.sh --image $(IMAGE):$(TAG) --tcps --work $(WORK)

test-upgrade: ## Image change FROM_RU -> RU on the same data, datapatch on start (make test-upgrade FROM_RU=19.32)
	@[ -n "$(FROM_RU)" ] || { echo "ERROR: FROM_RU missing (e.g. make test-upgrade FROM_RU=19.32)" >&2; exit 1; }
	@database/test/test_runtime.sh --image $(IMAGE):$(TAG) --from $(IMAGE):$(FROM_RU)-$(shell echo $(EDITION) | tr '[:upper:]' '[:lower:]') --work $(WORK)

.PHONY: au-tools-build au-tools-test au-tools-pin
au-tools-build: ## Build the AutoUpgrade tools image AU_TOOLS_IMAGE:AU_VERSION (no MOS, AU_PLATFORM linux/amd64)
	@[ -n "$(AU_VERSION)" ] && [ -n "$(AU_SHA256)" ] || { echo "ERROR: AU_VERSION/AU_SHA256 not found in autoupgrade/Dockerfile" >&2; exit 1; }
	@[ -z "$(AU_JAR_DIR)" ] || [ -f "$(AU_JAR_DIR)/autoupgrade.jar" ] || { echo "ERROR: $(AU_JAR_DIR)/autoupgrade.jar not found" >&2; exit 1; }
	@echo "build $(AU_TOOLS_IMAGE):$(AU_VERSION) - $(AU_PLATFORM), jar $(if $(AU_JAR_DIR),from $(AU_JAR_DIR),from $(AU_JAR_URL))"
	@docker buildx build --load --platform "$(AU_PLATFORM)" \
		$(if $(AU_JAR_DIR),--build-context aujar=$(AU_JAR_DIR)) \
		--build-arg IMAGE_VERSION=$(VERSION) \
		-t $(AU_TOOLS_IMAGE):$(AU_VERSION) autoupgrade

au-tools-test: ## Check the tools image: -version = label, uid, Java <= 21, valid and broken config (offline)
	@autoupgrade/test/test_au_tools.sh --image $(AU_TOOLS_IMAGE):$(AU_VERSION) --platform $(AU_PLATFORM)

au-tools-pin: ## Show version and sha256 of the jar behind the public URL against the pin (changes nothing)
	@d=$$(mktemp -d); trap 'rm -rf "$$d"' EXIT; \
	curl -sSfL -o "$$d/autoupgrade.jar" "$(AU_JAR_URL)" || { echo "ERROR: download failed: $(AU_JAR_URL)" >&2; exit 1; }; \
	v=$$(unzip -p "$$d/autoupgrade.jar" META-INF/MANIFEST.MF | tr -d '\r' | sed -n -e 's/^Implementation-Version: //p'); \
	s=$$(shasum -a 256 "$$d/autoupgrade.jar" | cut -d ' ' -f 1); \
	echo "public jar: AU_VERSION=$$v AU_SHA256=$$s"; \
	echo "pinned:     AU_VERSION=$(AU_VERSION) AU_SHA256=$(AU_SHA256)"; \
	if [ "$$s" = "$(AU_SHA256)" ]; then echo "pin is current"; \
	else echo "NEW JAR: set ARG AU_VERSION and ARG AU_SHA256 at the top of autoupgrade/Dockerfile, then make au-tools-build au-tools-test"; fi

.PHONY: lint lint-shell lint-docker lint-markdown
lint: lint-shell lint-docker lint-markdown ## Run all linters

lint-shell: ## shellcheck all shell scripts
	@shellcheck --shell=bash $(SHELL_FILES)
	@echo "shellcheck: $(words $(SHELL_FILES)) files clean"

lint-docker: ## hadolint the Dockerfiles
	@hadolint $(DOCKERFILES)
	@echo "hadolint: $(words $(DOCKERFILES)) files clean"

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
	@for f in $(DOCKERFILES); do docker run --rm -i $(HADOLINT_IMAGE) < "$$f" || exit 1; done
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
