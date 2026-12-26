SHELL := /bin/sh

CARGO ?= cargo
RELEASE_FEATURES := --features vzctl/packaged
SWIFT ?= swift
SWIFT_FLAGS ?=
CARGO_OUTPUT := $(or $(CARGO_TARGET_DIR),target)
ifeq ($(filter /%,$(firstword $(CARGO_OUTPUT))),)
CARGO_OUTPUT := $(CURDIR)/$(CARGO_OUTPUT)
endif
CARGO_DEBUG_BIN := $(CARGO_OUTPUT)/debug
CARGO_RELEASE_BIN := $(CARGO_OUTPUT)/release
VZCTL_TEST_CLI ?= $(CARGO_DEBUG_BIN)/vzctl
GO ?= go
GO_TEST_FLAGS ?=
NPM ?= npm
PREFIX ?= $(HOME)/.local
BINDIR ?= $(PREFIX)/bin
LAUNCH_AGENTS_DIR ?= $(HOME)/Library/LaunchAgents
LOG_DIR ?= $(HOME)/Library/Logs/vzctl
STATE_DIR ?= $(HOME)/Library/Application Support/vzctl
RUNTIME_BIN ?= $(STATE_DIR)/bin
APPLICATIONS_DIR ?= $(HOME)/Applications
ACTIVATE ?= 1

CADDY_VENDOR := daemon/Vendor/caddy/caddy
DEX_VENDOR := daemon/Vendor/dex/dex
QEMU_IMG_VENDOR := daemon/Vendor/qemu-img/qemu-img
QEMU_IMG_LIBEXEC := $(STATE_DIR)/libexec/qemu-img

.DEFAULT_GOAL := help

.PHONY: help build build-cli build-daemon build-agent ci release \
	test test-cli test-daemon test-native test-agent test-agent-linux test-packaging \
	fmt fmt-check doctor doctor-json sign-helper \
	vendor vendor-caddy vendor-dex vendor-qemu-img install-vendor install-qemu-img \
	validate validate-edge-dmz validate-k3s \
	smoke-split-dns \
	package package-ui \
	third-party-licenses check-third-party-licenses corresponding-source \
	lint clippy vet-agent audit \
	install clean

help: ## Verfügbare Targets anzeigen
	@awk 'BEGIN {FS = ":.*## "; print "vzctl targets:"} /^[a-zA-Z0-9_-]+:.*## / {printf "  %-18s %s\n", $$1, $$2}' $(MAKEFILE_LIST)

build: build-cli build-daemon ## CLI, Supervisor und Helper bauen

build-cli: ## Rust-CLI bauen
	$(CARGO) build --workspace

build-daemon: ## Swift-Supervisor und -Helper bauen
	$(SWIFT) build $(SWIFT_FLAGS) --package-path daemon

build-agent: ## Guest-Agent (Go) bauen
	$(GO) build -C guest-agent -o bin/vzctl-agent ./cmd/vzctl-agent

ci: fmt-check test build validate ## Verträge, Tests, Builds und Schema prüfen

release: ## Release-Binaries bauen und signieren (Developer ID via APPLE_SIGNING_IDENTITY, sonst ad hoc)
	$(CARGO) build --workspace --release $(RELEASE_FEATURES)
	$(SWIFT) build $(SWIFT_FLAGS) --package-path daemon --configuration release
	scripts/sign-macos.sh binaries

vendor: vendor-caddy vendor-dex vendor-qemu-img ## Caddy-, Dex- und qemu-img-Binaries fetchen

vendor-caddy: ## Gepinntes Caddy-Binary nach daemon/Vendor/caddy/
	./scripts/fetch-caddy.sh

vendor-dex: ## Gepinntes Dex-Binary nach daemon/Vendor/dex/
	./scripts/fetch-dex.sh

vendor-qemu-img: ## Relokierbares qemu-img nach daemon/Vendor/qemu-img/ (Release: QEMU_IMG_BUILD=source)
	./scripts/fetch-qemu-img.sh

corresponding-source: ## GPL/LGPL-Quellarchiv für qemu-img + dylibs nach dist/ (braucht RELEASE_TAG)
	./scripts/corresponding-source.sh "$(RELEASE_TAG)"

third-party-licenses: ## dist/native/THIRD_PARTY_LICENSES aus Cargo/Go/SwiftPM erzeugen
	$(SWIFT) package --package-path apps/vzctl-macos resolve --force-resolved-versions
	@mkdir -p dist/native
	python3 scripts/third-party-licenses.py --native --output dist/native/THIRD_PARTY_LICENSES

check-third-party-licenses: ## Lizenz-Metadaten aller ausgelieferten Dependencies prüfen
	python3 scripts/third-party-licenses.py --check

install-vendor: ## Vendor-Binaries nach Application Support/vzctl kopieren
	@mkdir -p "$(RUNTIME_BIN)"
	@if [ -x "$(CADDY_VENDOR)" ]; then \
		install -m 755 "$(CADDY_VENDOR)" "$(RUNTIME_BIN)/caddy" && \
		echo "installed: $(RUNTIME_BIN)/caddy"; \
	else \
		echo "missing $(CADDY_VENDOR) — run: make vendor-caddy" >&2; \
		exit 3; \
	fi
	@if [ -x "$(DEX_VENDOR)" ]; then \
		install -m 755 "$(DEX_VENDOR)" "$(RUNTIME_BIN)/dex" && \
		echo "installed: $(RUNTIME_BIN)/dex"; \
	else \
		echo "missing $(DEX_VENDOR) — run: make vendor-dex" >&2; \
		exit 3; \
	fi
	$(MAKE) install-qemu-img

install-qemu-img: ## Vendored qemu-img nach Application Support/vzctl/libexec/ kopieren
	@if [ ! -x "$(QEMU_IMG_VENDOR)" ]; then \
		$(MAKE) vendor-qemu-img; \
	fi
	@test -x "$(QEMU_IMG_VENDOR)" || { echo "missing $(QEMU_IMG_VENDOR)" >&2; exit 3; }
	@mkdir -p "$(QEMU_IMG_LIBEXEC)"
	@ditto daemon/Vendor/qemu-img "$(QEMU_IMG_LIBEXEC)"
	@echo "installed: $(QEMU_IMG_LIBEXEC)/qemu-img"

install: RELEASE_FEATURES :=
install: export VZCTL_LOCAL_SIGNING_IDENTITY ?= auto
install: release package-ui ## CLI, Daemons und native App installieren/aktualisieren
	PREFIX="$(PREFIX)" BINDIR="$(BINDIR)" \
		LAUNCH_AGENTS_DIR="$(LAUNCH_AGENTS_DIR)" LOG_DIR="$(LOG_DIR)" \
		ACTIVATE="$(ACTIVATE)" MCP_SOURCE="$(CARGO_RELEASE_BIN)/vzctl-mcp" daemon/scripts/install.sh \
		"$(CARGO_RELEASE_BIN)/vzctl" \
		daemon/.build/release/vz-net \
		daemon/.build/release/vz-edge \
		daemon/.build/release/vz-supervisor \
		daemon/.build/release/vz-helper \
		daemon/.build/release/vz-dns-bind
	@mkdir -p "$(RUNTIME_BIN)"
	@if [ -x "$(CARGO_RELEASE_BIN)/vzctl-oidc-simple" ]; then \
		install -m 755 "$(CARGO_RELEASE_BIN)/vzctl-oidc-simple" "$(RUNTIME_BIN)/vzctl-oidc-simple" && \
		echo "installed: $(RUNTIME_BIN)/vzctl-oidc-simple"; \
	fi
	@if [ -x "$(CADDY_VENDOR)" ] && [ -x "$(DEX_VENDOR)" ]; then \
		$(MAKE) install-vendor; \
	else \
		echo "note: skip Caddy/Dex vendor (run make vendor && make install-vendor for Ingress/OIDC)"; \
		$(MAKE) install-qemu-img; \
	fi
	@app=$$(./scripts/package-macos.sh --app-path) && \
		{ test -d "$$app" || { echo "missing app bundle: $$app" >&2; exit 3; }; } && \
		mkdir -p "$(APPLICATIONS_DIR)" && \
		. ./packaging/macos/installer-common.sh && replace_app_bundle "$$app" "$(APPLICATIONS_DIR)"
	@# replace_app_bundle must stay last in its && list: set -e is ignored elsewhere.
	@echo "installed: $(APPLICATIONS_DIR)/vzctl.app"
	@echo "note: guest DNS :53 → sudo $(BINDIR)/vzctl dns install-bind-helper"

test: test-cli test-daemon test-native test-agent test-packaging ## Alle Tests ausführen

test-cli: build-cli ## Rust-Tests und MCP-CLI-Vertrag ausführen
	$(CARGO) test --workspace
	python3 -B crates/vzctl-mcp/tests/skills.py "$(CARGO_DEBUG_BIN)/vzctl-mcp" "$(VZCTL_TEST_CLI)"
	python3 -B crates/vzctl-mcp/tests/stack_workloads.py "$(CARGO_DEBUG_BIN)/vzctl-mcp" "$(VZCTL_TEST_CLI)"
	python3 -B crates/vzctl-mcp/tests/diagnostics.py "$(CARGO_DEBUG_BIN)/vzctl-mcp" "$(VZCTL_TEST_CLI)"
	python3 -B crates/vzctl-mcp/tests/project_scope.py "$(CARGO_DEBUG_BIN)/vzctl-mcp" "$(VZCTL_TEST_CLI)"

test-daemon: build-cli ## Swift- und Daemon-Script-Tests mit echtem CLI-Vertrag ausführen
	# Match CI so blocking socket fixtures leave dispatch workers available.
	LIBDISPATCH_COOPERATIVE_POOL_STRICT="$${LIBDISPATCH_COOPERATIVE_POOL_STRICT:-1}" \
		VZCTL_TEST_CLI="$(VZCTL_TEST_CLI)" $(SWIFT) test $(SWIFT_FLAGS) --disable-xctest --enable-swift-testing --package-path daemon
	daemon/scripts/test-stop-vz-helpers.sh

test-native: ## SwiftUI-App und Supervisor-Client testen
	$(SWIFT) test $(SWIFT_FLAGS) --package-path apps/vzctl-macos

test-agent: ## Guest-Agent-Tests ausführen (GO_TEST_FLAGS=-race in CI)
	$(GO) test -C guest-agent $(GO_TEST_FLAGS) ./...

vet-agent: ## go vet für den Guest-Agent (Linux-Target)
	GOOS=linux $(GO) vet -C guest-agent ./...

clippy: ## Rust-Workspace mit clippy -D warnings prüfen
	$(CARGO) clippy --workspace --all-targets -- -D warnings

lint: clippy vet-agent ## clippy (Workspace) und go vet

audit: ## cargo audit/deny (Workspace), npm audit (Docs), govulncheck
	cargo audit
	cargo deny --locked check
	$(NPM) --prefix apps/docs audit --audit-level=moderate
	cd guest-agent && GOOS=linux govulncheck ./...

GO_LINUX_IMAGE ?= golang:1.26

test-agent-linux: ## Guest-Agent-Tests unter Linux mit -race (Docker, Image GO_LINUX_IMAGE)
	docker run --rm -v "$(CURDIR)/guest-agent:/src" -w /src $(GO_LINUX_IMAGE) go test -race ./...

test-packaging: ## Paket-Payload und Installer isoliert mit Fake-Diensten prüfen
	python3 scripts/test-package-macos.py

validate: validate-edge-dmz validate-k3s ## hypernetwork-Beispiele validieren

validate-edge-dmz: ## examples/edge-dmz gegen Schema prüfen
	$(CARGO) run -q -p vzctl -- validate -C examples/edge-dmz --format json

validate-k3s: ## K3s samt Stack-Manifestreferenzen gegen Schema prüfen
	$(CARGO) run -q -p vzctl -- validate -C examples/k3s --format json

smoke-split-dns: ## Privilegierter Split-Horizon Multi-Net/Docker-Smoke-Test
	scripts/smoke-split-horizon-dns.sh

fmt: ## Rust-Code formatieren
	$(CARGO) fmt --all

fmt-check: ## Rust-Formatierung prüfen
	$(CARGO) fmt --all --check

doctor: ## Host-Checks als Text ausführen
	$(CARGO) run -q -p vzctl -- doctor

doctor-json: ## Host-Checks als JSON ausführen
	$(CARGO) run -q -p vzctl -- doctor --format json

sign-helper: build-daemon ## Helper für lokale Entwicklung ad-hoc signieren
	daemon/scripts/codesign-helper.sh daemon/.build/debug/vz-helper

package-ui: third-party-licenses ## Native Paket-App mit Lizenzen aus den Lockfiles bauen
	apps/vzctl-macos/build-app.sh --production

package: release package-ui vendor ## tar.gz + .pkg + .dmg mit nativer App bauen
	scripts/sign-macos.sh vendor
	scripts/sign-macos.sh verify "$$(./scripts/package-macos.sh --app-path)"
	RELEASE_TAG="$(RELEASE_TAG)" ./scripts/package-macos.sh

clean: ## Rust- und Swift-Build-Artefakte entfernen
	$(CARGO) clean
	$(SWIFT) package --package-path daemon clean
	rm -rf guest-agent/bin dist
