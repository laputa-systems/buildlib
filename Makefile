.PHONY: test lint coverage clean test-native stage-xsh-release test-release-gate test-ci-filter test-vm mutate-xsh

test: test-native

lint:
	@set -eu; \
	root=$$PWD; \
	mkdir -p "$$root/.work/tmp" "$$root/.work/tmp/lint-pair"; \
	bootstrap/xsh-products "$$root/.work/tmp/lint-provenance.json" > "$$root/.work/tmp/lint-products.env"; \
	. "$$root/.work/tmp/lint-products.env"; \
	cp "$$XSH" "$$root/.work/tmp/lint-pair/xsh"; \
	cp "$$XSHT" "$$root/.work/tmp/lint-pair/xsht"; \
	xsht="$$root/.work/tmp/lint-pair/xsht"; \
	(cd "$$root/src/buildlib/xsh" && "$$xsht" check .); \
	(cd "$$root/scripts" && "$$xsht" check tasks.xsh package_xsh.xsh stage_xsh_release.xsh mutate_xsh.xsh); \
	(cd "$$root/tests/xsh" && "$$xsht" check .)

coverage:
	@set -eu; \
	root=$$PWD; \
	mkdir -p "$$root/.work/tmp" "$$root/.work/tmp/coverage-pair" "$$root/.work/coverage"; \
	bootstrap/xsh-products "$$root/.work/tmp/coverage-provenance.json" > "$$root/.work/tmp/coverage-products.env"; \
	. "$$root/.work/tmp/coverage-products.env"; \
	cp "$$XSH" "$$root/.work/tmp/coverage-pair/xsh"; \
	cp "$$XSHT" "$$root/.work/tmp/coverage-pair/xsht"; \
	cd "$$root/src/buildlib/xsh" && TMPDIR="$$root/.work/tmp" "$$root/.work/tmp/coverage-pair/xsht" test --cov --cov-json "$$root/.work/coverage/coverage.json" -j 1 _test.xsh

clean:
	@for artifact in ./build ./dist ./.work/coverage; do \
	  if test -L "$$artifact" || { test -e "$$artifact" && ! test -d "$$artifact"; }; then \
	    printf '%s\n' "make clean: $$artifact must be a local build directory" >&2; exit 1; \
	  fi; \
	done
	rm -rf -- ./build ./dist ./.work/coverage

# Runs every native XSH test, or the files TESTS names from src/buildlib/xsh, under the pinned runtime
# and xsht, acquiring both without Python.
TESTS ?= _test.xsh
test-native:
	@set -eu; \
	root=$$PWD; \
	mkdir -p "$$root/.work/tmp" "$$root/.work/tmp/xsht-pair"; \
	bootstrap/xsh-products "$$root/.work/tmp/test-native-provenance.json" > "$$root/.work/tmp/xsh-products.env"; \
	. "$$root/.work/tmp/xsh-products.env"; \
	cp "$$XSH" "$$root/.work/tmp/xsht-pair/xsh"; \
	cp "$$XSHT" "$$root/.work/tmp/xsht-pair/xsht"; \
	cd "$$root/src/buildlib/xsh" && TMPDIR="$$root/.work/tmp" "$$root/.work/tmp/xsht-pair/xsht" test $(TESTS)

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

# The pure release-gate decision; XSHT is the xsht matching bootstrap/xsh-runtime.lock.
test-release-gate:
	cd src/buildlib/xsh && "$(XSHT)" check release_gate.xsh release_gate_run.xsh release_gate_test.xsh && "$(XSHT)" test ./release_gate_test.xsh

# The CI filter's pure decisions and its entry run against fake gh and real git repositories.
test-ci-filter:
	cd src/buildlib/xsh && "$(XSHT)" check ci_filter.xsh ci_filter_test.xsh && "$(XSHT)" test ./ci_filter_test.xsh

# The VM supervision module against a fake QEMU and a fake guest console; no guest is booted.
test-vm:
	cd src/buildlib/xsh && "$(XSHT)" check vm.xsh vm_test.xsh fixtures/vm/fake_console.xsh fixtures/vm/fake_qmp.xsh && "$(XSHT)" test ./vm_test.xsh
