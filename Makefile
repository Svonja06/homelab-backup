.PHONY: check test shellcheck

SHELLCHECK_FLAGS := -x --shell=bash

# Source directives are relative to the repository root. Run this from there.
shellcheck:
	shellcheck $(SHELLCHECK_FLAGS) \
		bin/homelab-backup \
		lib/common.sh \
		lib/commands.sh \
		lib/hooks.sh \
		lib/notify.sh \
		scripts/restore-drill.sh \
		tests/helpers.sh \
		tests/stubs/curl \
		tests/stubs/docker

test:
	python3 -m pytest -q
	bats tests

check: shellcheck test
