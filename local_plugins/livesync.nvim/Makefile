.PHONY: test check install-engine

test:
	node --test tests/*.test.mjs
	nvim --clean --headless -l tests/frontend.lua

check:
	bash -n scripts/install-engine.sh
	find scripts -name '*.mjs' -exec node --check {} \;

install-engine:
	bash scripts/install-engine.sh
