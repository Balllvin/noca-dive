export PATH := /opt/homebrew/bin:/usr/local/bin:$(HOME)/.local/bin:$(HOME)/.cargo/bin:$(PATH)

PYTHON ?= $(shell command -v /opt/homebrew/bin/python3 || command -v python3)
ROOT := $(abspath $(dir $(lastword $(MAKEFILE_LIST))))

.PHONY: build test test-legacy bundle run dry-run status stop clean bench

build:
	@if [ -f $(ROOT)/bridge-rs/Cargo.toml ]; then \
		echo "==> Building Rust bridge (bridge-rs/)"; \
		(cd $(ROOT)/bridge-rs && cargo build --release); \
	fi
	@if [ -f $(ROOT)/asr/Cargo.toml ]; then \
		echo "==> Building TinyASR (asr/)"; \
		(cd $(ROOT)/asr && cargo build --release); \
	fi
	@if [ -f $(ROOT)/tts-native/Makefile ]; then \
		echo "==> Building native C11 NeuTTS (tts-native/)"; \
		$(MAKE) -C $(ROOT)/tts-native all; \
	fi
	@if [ -f $(ROOT)/tts/bin/noca-neutts.mjs ]; then \
		echo "==> Checking NeuTTS WASM fallback (tts/)"; \
		node --check $(ROOT)/tts/bin/noca-neutts.mjs; \
	fi
	@if [ -f $(ROOT)/desktop/Package.swift ]; then \
		echo "==> Building desktop app (desktop/)"; \
		swift build --package-path $(ROOT)/desktop -c release; \
	fi

test:
	@if [ -f $(ROOT)/bridge-rs/Cargo.toml ]; then \
		echo "==> Running Rust bridge tests"; \
		(cd $(ROOT)/bridge-rs && cargo test --release); \
	fi
	@if [ -f $(ROOT)/asr/Cargo.toml ]; then \
		echo "==> Running TinyASR tests"; \
		(cd $(ROOT)/asr && cargo test --release); \
	fi
	@if [ -f $(ROOT)/tts-native/Makefile ]; then \
		echo "==> Running native C11 NeuTTS tests"; \
		$(MAKE) -C $(ROOT)/tts-native test check-deps; \
	fi
	@if [ -f $(ROOT)/tts/package.json ]; then \
		echo "==> Running NeuTTS WASM fallback tests"; \
		(cd $(ROOT)/tts && npm test); \
	fi
	@if [ -f $(ROOT)/desktop/Package.swift ]; then \
		echo "==> Running desktop tests"; \
		swift test --package-path $(ROOT)/desktop; \
	fi

test-legacy:
	@echo "==> Running legacy Python bridge tests"
	@$(PYTHON) -m unittest discover -s $(ROOT)/bridge/tests -v

bench:
	@echo "==> noca-dive-core microbenchmarks"
	@$(ROOT)/bridge-rs/target/release/noca-dive-core --bench-fast-path
	@echo "==> NOCA Dive desktop microbenchmarks"
	@"$(ROOT)/desktop/dist/NOCA Dive.app/Contents/MacOS/NocaDive" --bench --no-audio

bundle:
	@$(ROOT)/desktop/scripts/build-app.sh release

run:
	@$(ROOT)/scripts/start-noca-dive.sh

dry-run:
	@$(ROOT)/scripts/start-noca-dive.sh --dry-run

status:
	@$(ROOT)/scripts/start-noca-dive.sh --status

stop:
	@$(ROOT)/scripts/start-noca-dive.sh --stop

clean:
	@if [ -f $(ROOT)/bridge-rs/Cargo.toml ]; then \
		(cd $(ROOT)/bridge-rs && cargo clean); \
	fi
	@if [ -f $(ROOT)/desktop/Package.swift ]; then \
		rm -rf $(ROOT)/desktop/.build; \
	fi
	@if [ -f $(ROOT)/asr/Cargo.toml ]; then \
		(cd $(ROOT)/asr && cargo clean); \
	fi
	@if [ -f $(ROOT)/tts-native/Makefile ]; then \
		$(MAKE) -C $(ROOT)/tts-native clean; \
	fi
