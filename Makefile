.PHONY: test lint coverage clean mutants-diff shootout shootout-list shootout-check campaign test-xsh test-native stage-xsh-release test-release-gate test-ci-filter test-vm mutate-xsh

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

# BASE names the comparison commit; SHARD is elf, macho, locks, release, or other.
mutants-diff:
	@test -n "$(BASE)" -a -n "$(SHARD)" || { printf '%s\n' 'set BASE and SHARD'; exit 2; }
	uv run --locked python scripts/mutants_gate.py "$(BASE)" "$(SHARD)"

PYTHON ?= python3.15

# Runs every native XSH test under the pinned runtime and xsht, acquiring both without Python.
test-native:
	@set -eu; \
	root=$$PWD; \
	mkdir -p "$$root/.work/tmp" "$$root/.work/tmp/xsht-pair"; \
	bootstrap/xsh-products "$$root/.work/tmp/test-native-provenance.json" > "$$root/.work/tmp/xsh-products.env"; \
	. "$$root/.work/tmp/xsh-products.env"; \
	cp "$$XSH" "$$root/.work/tmp/xsht-pair/xsh"; \
	cp "$$XSHT" "$$root/.work/tmp/xsht-pair/xsht"; \
	cd "$$root/src/buildlib/xsh" && TMPDIR="$$root/.work/tmp" "$$root/.work/tmp/xsht-pair/xsht" test _test.xsh

JOBS ?= 4

# Disable each refusal in the shipped XSH modules on scratch copies and run the native tests.
mutate-xsh:
	@set -eu; \
	root=$$PWD; \
	mkdir -p "$$root/.work/tmp" "$$root/.work/tmp/mutate-xsh-pair"; \
	bootstrap/xsh-products "$$root/.work/tmp/mutate-xsh-provenance.json" > "$$root/.work/tmp/mutate-xsh-products.env"; \
	. "$$root/.work/tmp/mutate-xsh-products.env"; \
	cp "$$XSH" "$$root/.work/tmp/mutate-xsh-pair/xsh"; \
	cp "$$XSHT" "$$root/.work/tmp/mutate-xsh-pair/xsht"; \
	args="--jobs $(JOBS)"; \
	if [ -n "$(BASE)" ]; then args="$$args --base \"$(BASE)\""; fi; \
	cd "$$root" && eval TMPDIR="$$root/.work/tmp" XSH="$$root/.work/tmp/mutate-xsh-pair/xsh" XSHT="$$root/.work/tmp/mutate-xsh-pair/xsht" "$$root/.work/tmp/mutate-xsh-pair/xsh" "$$root/scripts/mutate_xsh.xsh" -- $$args

stage-xsh-release:
	@set -eu; \
	root=$$PWD; \
	mkdir -p "$$root/.work/tmp"; \
	bootstrap/xsh-products "$$root/.work/tmp/stage-provenance.json" > "$$root/.work/tmp/stage-products.env"; \
	. "$$root/.work/tmp/stage-products.env"; \
	TMPDIR="$$root/.work/tmp" "$$XSH" "$$root/scripts/stage_xsh_release.xsh" -- "$(REVISION)" "$(OUT)"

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
