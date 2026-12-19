.PHONY: help test verify install-hooks

help: ## List available targets
	@grep -hE '^[a-zA-Z0-9_-]+:.*?## ' $(MAKEFILE_LIST) | \
		awk 'BEGIN {FS = ":.*?## "} {printf "  %-14s %s\n", $$1, $$2}'

test: ## Run the full debrief test suite
	@bash scripts/run-tests.sh

verify: ## Run the full verification suite and stamp clean HEAD for pre-push
	@bash .githooks/pre-push --stamp

install-hooks: ## Wire repository pre-push verification hook via core.hooksPath
	@git config core.hooksPath .githooks
	@echo "Installed .githooks (pre-push verification active)."
