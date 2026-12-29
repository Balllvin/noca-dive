export PATH := /opt/homebrew/bin:/usr/local/bin:$(HOME)/.local/bin:$(HOME)/.cargo/bin:$(PATH)

PYTHON ?= $(shell command -v /opt/homebrew/bin/python3 || command -v python3)
ROOT := $(abspath $(dir $(lastword $(MAKEFILE_LIST))))

.PHONY: build test bundle run dry-run status stop clean

build:
	@echo "==> Checking bridge syntax"
	@$(PYTHON) -m compileall -q $(ROOT)/bridge/noca_dive_bridge
	@if [ -f $(ROOT)/asr/Cargo.toml ]; then \
		echo "==> Building TinyASR (asr/)"; \
		(cd $(ROOT)/asr && cargo build --release); \
	else \
		echo "==> Skipping asr/ (Cargo.toml not present)"; \
	fi
	@if [ -f $(ROOT)/tts/bin/noca-neutts.mjs ]; then \
		echo "==> Checking NeuTTS (tts/)"; \
		node --check $(ROOT)/tts/bin/noca-neutts.mjs; \
	else \
		echo "==> Skipping tts/ (noca-neutts.mjs not present)"; \
	fi
	@if [ -f $(ROOT)/desktop/Package.swift ]; then \
		echo "==> Building desktop app (desktop/)"; \
		swift build --package-path $(ROOT)/desktop -c release; \
	else \
		echo "==> Skipping desktop/ (Package.swift not present)"; \
	fi

test:
	@echo "==> Running bridge tests"
	@$(PYTHON) -m unittest discover -s $(ROOT)/bridge/tests -v
	@if [ -f $(ROOT)/asr/Cargo.toml ]; then \
		echo "==> Running TinyASR tests"; \
		(cd $(ROOT)/asr && cargo test --release); \
	fi
	@if [ -f $(ROOT)/tts/package.json ]; then \
		echo "==> Running NeuTTS tests"; \
		(cd $(ROOT)/tts && npm test); \
	fi
	@if [ -f $(ROOT)/desktop/Package.swift ]; then \
		echo "==> Running desktop tests"; \
		swift test --package-path $(ROOT)/desktop; \
	fi

bundle:
	@if [ -x $(ROOT)/desktop/scripts/build-app.sh ]; then \
		$(ROOT)/desktop/scripts/build-app.sh release; \
	elif [ -x $(ROOT)/desktop/scripts/bundle-app.sh ]; then \
		$(ROOT)/desktop/scripts/bundle-app.sh; \
	else \
		echo "No desktop bundle script found in desktop/scripts/." >&2; \
		exit 1; \
	fi

run:
	@$(ROOT)/scripts/start-noca-dive.sh

dry-run:
	@$(ROOT)/scripts/start-noca-dive.sh --dry-run

status:
	@$(ROOT)/scripts/start-noca-dive.sh --status

stop:
	@$(ROOT)/scripts/start-noca-dive.sh --stop

clean:
	@rm -rf $(ROOT)/bridge/**/__pycache__ $(ROOT)/bridge/.pytest_cache
	@if [ -f $(ROOT)/desktop/Package.swift ]; then \
		rm -rf $(ROOT)/desktop/.build; \
	fi
	@if [ -f $(ROOT)/asr/Cargo.toml ]; then \
		(cd $(ROOT)/asr && cargo clean); \
	fi
