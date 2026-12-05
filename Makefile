.PHONY: check test shellcheck

# Source directives are relative to the repository root. Libraries are linted
# from the entrypoints that source them, not as standalone roots.
shellcheck:
	./scripts/run-shellcheck.sh

test:
	python3 -m pytest -q
	bats tests

check: shellcheck test
