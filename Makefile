SHELL := /usr/bin/env bash
.DEFAULT_GOAL := help
# The steps of all must run in order.
.NOTPARALLEL:

# The distribution's interpreter: python3-libguestfs is built for it only.
PYTHON := /usr/bin/python3
MIGRATE := bin/petasus-migrate
FIRMWARE_PACKAGE := $(if $(filter aarch64,$(shell uname -m)),edk2-aarch64,edk2-ovmf)
HOST_PACKAGES := guestfs-tools libguestfs-xfs python3-libguestfs python3-pyyaml $(FIRMWARE_PACKAGE) qemu-kvm qemu-img \
	podman xorriso dosfstools gdisk openssh-clients
# RHEL 10 ships no gdisk: x86_64 hosts install EPEL's build stored in files/host.
GDISK_RPM := $(if $(and $(filter 10,$(shell rpm -E %rhel 2>/dev/null)),$(filter x86_64,$(shell uname -m))),$(firstword $(wildcard files/host/gdisk-*.el10*.x86_64.rpm)))

# Commands run in English, with UTF-8 text.
export LC_ALL := C.UTF-8
export SRC SRC_FORMAT NAME OUTPUT TAG
export GENERALIZE NETWORK UEFI_CONVERT MISSING_MOUNTS REPO_URL SKIP_VERIFY
export REGISTRY REPOSITORY REGISTRY_AUTHFILE REGISTRY_CA SOURCE_REF DISTRO_TYPE
export VERIFY_TIMEOUT VERIFY_EXTRA GUEST_STEP_TIMEOUT

##@ Helpers
.PHONY: help
help: ## Display this help
	@awk 'BEGIN {FS = ":.*##"; printf "\nUsage:\n  make \033[36m<target>\033[0m NAME=<image name> [SRC=<source disk>] [VARIABLE=value ...]\n"} \
		/^[a-zA-Z0-9_-]+:.*?##/ { printf "  \033[36m%-10s\033[0m %s\n", $$1, $$2 } \
		/^##@/ { printf "\n\033[1m%s\033[0m\n", substr($$0, 5) }' $(MAKEFILE_LIST)

.PHONY: deps
deps: ## Install the host packages that are missing; refuses a transaction that upgrades installed ones
	@missing=(); for package in $(HOST_PACKAGES); do \
		rpm -q "$$package" >/dev/null 2>&1 && continue; \
		if [ "$$package" = gdisk ] && [ -n "$(GDISK_RPM)" ]; then package=$(GDISK_RPM); fi; \
		missing+=("$$package"); \
	done; \
	if [ $${#missing[@]} -eq 0 ]; then echo "every host package is installed"; exit 0; fi; \
	plan="$$(sudo env LC_ALL=$(LC_ALL) dnf install --assumeno "$${missing[@]}" 2>&1 || true)"; \
	if grep -qE '^(Upgrading|Downgrading|Removing)|^ +replacing ' <<<"$$plan"; then \
		echo "$$plan"; echo "refusing: installing $${missing[*]} would change packages that are already installed" >&2; exit 1; \
	fi; \
	sudo dnf install -y "$${missing[@]}"

##@ Migration
.PHONY: inspect
inspect: ## Report what SRC holds and whether it converts; changes nothing
	$(MIGRATE) inspect

.PHONY: migrate
migrate: ## Convert SRC to output/NAME/disk.qcow2 and verify that it boots as the platform boots it
	$(MIGRATE) migrate

.PHONY: verify
verify: ## Boot output/NAME/disk.qcow2 again and check it
	$(MIGRATE) verify

.PHONY: package
package: ## Build the containerDisk image of the verified disk
	$(MIGRATE) package

.PHONY: push
push: ## Push the containerDisk image to REGISTRY/REPOSITORY:TAG and write output/NAME/image.json
	$(MIGRATE) push

.PHONY: all
all: migrate package push ## migrate, package and push

##@ Development
NODE_EXPORTER_STORE := files/node_exporter
UBUNTU_STORE := files/ubuntu
# What guest/packages.sh installs on Ubuntu; the two lists change together.
UBUNTU_PACKAGES := cloud-init qemu-guest-agent lvm2 xfsprogs openssh-server sudo dosfstools cloud-guest-utils netplan.io \
	grub-efi-amd64

.PHONY: node-exporter
node-exporter: ## Store the amd64 tarball of the node_exporter release VERSION from GitHub in files/node_exporter
	@[[ "$(VERSION)" =~ ^[0-9]+\.[0-9]+\.[0-9]+$$ ]] || { echo "usage: make node-exporter VERSION=<release, e.g. 1.11.1>" >&2; exit 1; }
	@set -euo pipefail; stage=$$(mktemp -d); trap 'rm -rf -- "$$stage"' EXIT; \
	file=node_exporter-$(VERSION).linux-amd64.tar.gz; \
	curl -fsSL -o "$$stage/$$file" https://github.com/prometheus/node_exporter/releases/download/v$(VERSION)/$$file; \
	mkdir -p $(NODE_EXPORTER_STORE); rm -f -- $(NODE_EXPORTER_STORE)/*; mv "$$stage/$$file" $(NODE_EXPORTER_STORE)/; \
	echo "stored node_exporter $(VERSION) in $(NODE_EXPORTER_STORE)"

.PHONY: ubuntu-packages
ubuntu-packages: ## Store the amd64 packages for Ubuntu RELEASE (a codename) and their dependencies in files/ubuntu
	@[[ "$(RELEASE)" =~ ^[a-z]+$$ ]] || { echo "usage: make ubuntu-packages RELEASE=<codename, e.g. noble>" >&2; exit 1; }
	@set -euo pipefail; stage=$$(mktemp -d); trap 'rm -rf -- "$$stage"' EXIT; \
	podman run --rm --arch amd64 -v "$$stage:/out:Z" docker.io/library/ubuntu:$(RELEASE) sh -euc ' \
		export DEBIAN_FRONTEND=noninteractive; \
		apt-get update -qq; \
		mkdir -p /tmp/debs/partial /out/$(RELEASE); \
		apt-get install -qq -y --download-only --no-install-recommends -o Dir::Cache::archives=/tmp/debs $(UBUNTU_PACKAGES); \
		cp /tmp/debs/*.deb /out/$(RELEASE)/; \
		apt-get install -qq -y --no-install-recommends apt-utils >/dev/null; \
		cd /out/$(RELEASE); apt-ftparchive packages . >Packages; apt-ftparchive release . >Release'; \
	mkdir -p $(UBUNTU_STORE); rm -rf -- $(UBUNTU_STORE)/$(RELEASE); mv "$$stage/$(RELEASE)" $(UBUNTU_STORE)/; \
	echo "stored $$(ls $(UBUNTU_STORE)/$(RELEASE)/*.deb | wc -l) packages for $(RELEASE) in $(UBUNTU_STORE)/$(RELEASE)"

.PHONY: test
test: ## Run the unit tests and check the scripts' syntax
	$(PYTHON) -m unittest discover -s tests -v
	@for script in guest/*.sh tests/e2e/preserved.sh; do sh -n "$$script" || exit 1; done
	@bash -n tests/e2e/fixtures.sh
	@$(PYTHON) -m compileall -q pmig

.PHONY: clean
clean: ## Remove output/NAME, or every output when NAME is unset
	rm -rf -- "$${OUTPUT:-output}/$(NAME)"
