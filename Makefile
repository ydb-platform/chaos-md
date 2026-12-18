# Сборка Chaos MD и упаковка релизного архива.
#
# Для сборки нужен Docker (без rustup, без cross).
# На Apple Silicon сборка aarch64 нативная, x86_64 — через Rosetta 2 в Docker Desktop.
# На Intel Mac — наоборот.
#
# Цели:
#   make orch     — собрать оба Linux-бинарника + Mac + лаунчер в dist/ (нужен Docker)
#   make package  — orch + bash-архив (вызывает build.sh)
#   make dev / mac — собрать нативный бинарник для ./chaos-md.sh без Docker
#   make clean    — удалить dist/ и target/ Rust

ORCH    := chaos-md
DIST    := dist
IMAGE   := rust:slim    # Debian-based, glibc → добавим musl target внутри

# Cargo cache — именованные Docker volumes, чтобы не скачивать зависимости каждый раз.
CACHE_X86   := chaos-md-cargo-x86
CACHE_ARM64 := chaos-md-cargo-arm64
MAC_ARCH    := $(shell uname -m)

CARGO_TARGET_DIR ?= out/target
export CARGO_TARGET_DIR
CARGO_SOURCES := $(shell find $(ORCH)/src -name '*.rs' 2>/dev/null) $(ORCH)/Cargo.toml Cargo.toml Cargo.lock
WORKSPACE_MOUNTS := -v "$(abspath Cargo.toml)":/work/Cargo.toml:ro \
                    -v "$(abspath Cargo.lock)":/work/Cargo.lock:ro \
                    -v "$(abspath $(ORCH)/Cargo.toml)":/work/$(ORCH)/Cargo.toml:ro \
                    -v "$(abspath $(ORCH)/src)":/work/$(ORCH)/src:ro

.PHONY: all orch package dev mac clean check-docker

all: orch

check-docker:
	@command -v docker >/dev/null 2>&1 || { echo "Нужен Docker: https://docs.docker.com/get-docker/"; exit 1; }

# ── x86_64 musl ─────────────────────────────────────────────────────────────
$(DIST)/$(ORCH).x86_64: $(CARGO_SOURCES) check-docker
	mkdir -p $(DIST)
	docker run --rm --platform linux/amd64 \
	    $(WORKSPACE_MOUNTS) \
	    -v "$(abspath $(DIST))":/dist \
	    -v "$(CACHE_X86)":/root/.cargo/registry \
	    -w /work \
	    $(IMAGE) \
	    sh -c "apt-get update -qq && apt-get install -y -qq musl-tools > /dev/null \
	        && rustup target add x86_64-unknown-linux-musl 2>/dev/null \
	        && CARGO_TARGET_DIR=/tmp/target \
	           cargo build --locked --release --target x86_64-unknown-linux-musl \
	        && cp /tmp/target/x86_64-unknown-linux-musl/release/$(ORCH) /dist/$(ORCH).x86_64"
	@echo "Собран: $(DIST)/$(ORCH).x86_64 ($$(wc -c < $(DIST)/$(ORCH).x86_64 | tr -d ' ') байт)"

# ── aarch64 musl ─────────────────────────────────────────────────────────────
$(DIST)/$(ORCH).aarch64: $(CARGO_SOURCES) check-docker
	mkdir -p $(DIST)
	docker run --rm --platform linux/arm64 \
	    $(WORKSPACE_MOUNTS) \
	    -v "$(abspath $(DIST))":/dist \
	    -v "$(CACHE_ARM64)":/root/.cargo/registry \
	    -w /work \
	    $(IMAGE) \
	    sh -c "apt-get update -qq && apt-get install -y -qq musl-tools > /dev/null \
	        && rustup target add aarch64-unknown-linux-musl 2>/dev/null \
	        && CARGO_TARGET_DIR=/tmp/target \
	           cargo build --locked --release --target aarch64-unknown-linux-musl \
	        && cp /tmp/target/aarch64-unknown-linux-musl/release/$(ORCH) /dist/$(ORCH).aarch64"
	@echo "Собран: $(DIST)/$(ORCH).aarch64 ($$(wc -c < $(DIST)/$(ORCH).aarch64 | tr -d ' ') байт)"

# ── macOS нативный бинарник (текущая архитектура Mac) ────────────────────────
$(DIST)/$(ORCH).darwin_$(MAC_ARCH): $(CARGO_SOURCES)
	mkdir -p $(DIST)
	cargo build --locked --release
	cp "$(CARGO_TARGET_DIR)/release/$(ORCH)" $(DIST)/$(ORCH).darwin_$(MAC_ARCH)
	@echo "Собран: $(DIST)/$(ORCH).darwin_$(MAC_ARCH) ($$(wc -c < $(DIST)/$(ORCH).darwin_$(MAC_ARCH) | tr -d ' ') байт)"

# ── Лаунчер ──────────────────────────────────────────────────────────────────
$(DIST)/$(ORCH): $(ORCH)/launcher.sh
	mkdir -p $(DIST)
	cp $(ORCH)/launcher.sh $@
	chmod +x $@

# ── Главные цели ─────────────────────────────────────────────────────────────
orch: $(DIST)/$(ORCH).x86_64 $(DIST)/$(ORCH).aarch64 $(DIST)/$(ORCH).darwin_$(MAC_ARCH) $(DIST)/$(ORCH)

# Локальная сборка без Docker. На macOS лаунчер использует нативный бинарник из dist/.
ifeq ($(shell uname -s),Darwin)
dev: $(DIST)/$(ORCH).darwin_$(MAC_ARCH)
else
dev:
	cargo build --locked --release
endif

# Синоним dev (удобно искать по слову mac).
mac: dev

# Релизный архив.
package: orch
	./build.sh

clean:
	cargo clean || true
	rm -f $(DIST)/$(ORCH) $(DIST)/$(ORCH).* $(DIST)/$(ORCH).darwin_*

# Удалить и Docker cache-тома.
clean-all: clean
	docker volume rm $(CACHE_X86) $(CACHE_ARM64) 2>/dev/null || true
