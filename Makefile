.PHONY: test lint coverage clean mutants-diff shootout shootout-list shootout-check campaign test-xsh stage-xsh-release test-release-gate test-ci-filter test-vm

test:
	uv run --locked pytest -q

lint:
	uv run --locked ruff check
	uv run --locked ty check

coverage:
	mkdir -p .work/coverage
	uv run --locked coverage erase
	uv run --locked coverage run -m pytest -q
	uv run --locked coverage combine
	uv run --locked coverage report
	uv run --locked coverage json -o .work/coverage/coverage.json

clean:
	@for artifact in ./build ./dist ./.pytest_cache ./.ruff_cache; do \
	  if test -L "$$artifact" || { test -e "$$artifact" && ! test -d "$$artifact"; }; then \
	    printf '%s\n' "make clean: $$artifact must be a local build directory" >&2; exit 1; \
	  fi; \
	done
	rm -rf -- ./build ./dist ./.pytest_cache ./.ruff_cache

# BASE names the comparison commit; SHARD is elf, macho, locks, release, xsh, or other.
mutants-diff:
	@test -n "$(BASE)" -a -n "$(SHARD)" || { printf '%s\n' 'set BASE and SHARD'; exit 2; }
	@if [ "$(SHARD)" = xsh ]; then $(MAKE) mutants-xsh; else uv run --locked python scripts/mutants_gate.py "$(BASE)" "$(SHARD)"; fi

# XSH mutation check: disable one release-gate refusal at a time and require
# its native xsht test to fail. With BASE set, only changed modules run.
mutants-xsh:
	@mkdir -p .work
	@bootstrap/xsh-products .work/xsh-runtime.json > .work/xsh-env.txt
	@set -a; . ./.work/xsh-env.txt; bootstrap/buildlib-xsh mutants-xsh

PYTHON ?= python3.15

stage-xsh-release:
	PYTHON="$(PYTHON)" sh scripts/stage_xsh_release.sh "$(REVISION)" "$(OUT)"

XSH ?=
XSHT ?=
XSH_AREA ?= pilot
XSH_PROVENANCE ?= .work/xsh-runtime.json

test-xsh:
	PYTHONPATH="$(CURDIR)/src" "$(PYTHON)" benchmarks/xsh_check.py --xsh "$(XSH)" --xsht "$(XSHT)" --area "$(XSH_AREA)" --provenance "$(XSH_PROVENANCE)"

# The pure release-gate decision; XSHT is the xsht matching bootstrap/xsh-runtime.lock.
test-release-gate:
	cd src/buildlib/xsh && "$(XSHT)" check release_gate.xsh release_gate_run.xsh release_gate_test.xsh && "$(XSHT)" test ./release_gate_test.xsh

# The CI filter's pure decisions and its entry run against fake gh and real git repositories.
test-ci-filter:
	cd src/buildlib/xsh && "$(XSHT)" check ci_filter.xsh ci_filter_test.xsh && "$(XSHT)" test ./ci_filter_test.xsh

# The VM supervision module against a fake QEMU and a fake guest console; no guest is booted.
test-vm:
	cd src/buildlib/xsh && "$(XSHT)" check vm.xsh vm_test.xsh fixtures/vm/fake_console.xsh fixtures/vm/fake_qmp.xsh && "$(XSHT)" test ./vm_test.xsh

shootout:
	PYTHONPATH="$(CURDIR)/src" "$(PYTHON)" benchmarks/shootout.py $(SHOOTOUT_ARGS)

shootout-list:
	PYTHONPATH="$(CURDIR)/src" "$(PYTHON)" benchmarks/shootout.py --list $(SHOOTOUT_ARGS)

shootout-check:
	PYTHONPATH="$(CURDIR)/src" "$(PYTHON)" benchmarks/shootout.py --controls-only $(SHOOTOUT_ARGS)

# Acquires the pinned xsh and mise, then measures every beat-mise gate on this host.
campaign:
	PYTHONPATH="$(CURDIR)/src" "$(PYTHON)" benchmarks/campaign.py $(CAMPAIGN_ARGS)
