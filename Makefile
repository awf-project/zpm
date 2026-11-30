.DEFAULT_GOAL := help
.PHONY: help
.PHONY: build release
.PHONY: test functional-test upgrade-test
.PHONY: quality fmt lint
.PHONY: install
.PHONY: clean

INSTALL_DIR ?= $(HOME)/.local/bin

##@ General
help: ## Show available targets
	@printf '%s\n' 'zpm' 'Usage: make [target]'
	@awk -F ':' ' \
		/^##@ / { section = substr($$0, 5) } \
		/^[[:alnum:]_-]+:.*## / { \
			name[++count] = $$1; group[count] = section; \
			sub(/^[^:]+:[^#]*## /, ""); description[count] = $$0; \
			if (length(name[count]) > width) width = length(name[count]); \
		} \
		END { \
			for (i = 1; i <= count; i++) { \
				if (group[i] != group[i-1]) printf "\n%s\n", group[i]; \
				printf "  %-*s  %s\n", width, name[i], description[i]; \
			} \
		}' $(MAKEFILE_LIST)

##@ Build
build: ## Build the server binary (Debug)
	zig build --summary all

release: ## Build optimized binary (safe)
	zig build -Doptimize=safe --summary all

##@ Tests
test: ## Run unit tests
	zig build test --summary all

functional-test: build ## Run end-to-end MCP protocol tests
	bash tests/functional_mcp_server_test.sh
	bash tests/functional_upgrade_test.sh
	bash tests/functional_cli_test.sh

upgrade-test: build ## Run upgrade end-to-end tests
	bash tests/functional_upgrade_test.sh

##@ Code quality
quality: lint test functional-test ## Run all checks

fmt: ## Format source code
	zig fmt build.zig build.zig.zon src

lint: ## Check formatting
	zig fmt --check build.zig build.zig.zon src

##@ Distribution
install: release ## Install optimized binary to $(INSTALL_DIR) (default: ~/.local/bin)
	@mkdir -p $(INSTALL_DIR)
	@install -m 755 zig-out/bin/zpm $(INSTALL_DIR)/zpm
	@echo "zpm installed to $(INSTALL_DIR)/zpm"
	@case ":$$PATH:" in \
		*":$(INSTALL_DIR):"*) ;; \
		*) echo "warning: $(INSTALL_DIR) is not in your PATH"; \
		   echo "  Add to your shell profile: export PATH=\"\$$PATH:$(INSTALL_DIR)\"" ;; \
	esac

##@ Maintenance
clean: ## Remove build artifacts
	rm -rf zig-out .zig-cache
