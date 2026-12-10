# Moka: build, install and test from source.
#   make install     build Moka.app, copy it to /Applications and install the `moka` command
#   make help        every target

APP_DIR ?= /Applications
BINDIR  ?= /usr/local/bin

.DEFAULT_GOAL := help
.PHONY: help app install install-files release uninstall run test test-all clean

help: ## Show this help
	@awk 'BEGIN {FS = ":.*## "} /^[a-z-]+:.*## / {printf "  make %-10s %s\n", $$1, $$2}' $(MAKEFILE_LIST)

app: ## Build dist/Moka.app and dist/moka (release)
	@scripts/build-app.sh

install: app install-files ## Build, then install Moka.app and the `moka` command

install-files:
	@rm -rf "$(APP_DIR)/Moka.app"
	@cp -R dist/Moka.app "$(APP_DIR)/"
	@echo "Installed $(APP_DIR)/Moka.app"
	@if [ -w "$(BINDIR)" ]; then install -m 755 dist/moka "$(BINDIR)/moka"; \
	else echo "Installing $(BINDIR)/moka needs your password:"; sudo install -m 755 dist/moka "$(BINDIR)/moka"; fi
	@echo "Installed $(BINDIR)/moka. Open a project with: moka ~/code/my-project"

release: ## Build a universal app and publish it on GitHub (make release VERSION=0.2.0)
	@scripts/release.sh $(VERSION)

uninstall: ## Remove Moka.app and the `moka` command (your settings stay)
	@rm -rf "$(APP_DIR)/Moka.app"
	@if [ -e "$(BINDIR)/moka" ]; then \
	  if [ -w "$(BINDIR)" ]; then rm -f "$(BINDIR)/moka"; else sudo rm -f "$(BINDIR)/moka"; fi; fi
	@echo "Removed Moka. Settings and data stay in ~/Library/Application Support/Moka."

run: ## Run a debug build (make run ARGS=~/code/project)
	swift run Moka $(ARGS)

test: ## Everyday tests (all but the slow classes)
	scripts/test-fast.sh

test-all: ## Every test, before a merge (over ten minutes)
	swift test

clean: ## Remove build output
	rm -rf dist .build
