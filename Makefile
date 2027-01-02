.PHONY: test lint coverage clean test-native test-darwin-cc stage-xsh-release test-release-gate test-ci-filter test-vm mutate-xsh compare-zxsh

# The interpreter the native targets run on: xsh is the pinned Rust XSH, and `RUNTIME=zxsh` on the
# command line opts one invocation into the experimental ZXSH revision of bootstrap/zxsh.lock. The
# environment cannot select it, and a failure is never run again on the other one. See docs/zxsh.md.
RUNTIME = xsh
ifeq ($(filter xsh zxsh,$(RUNTIME)),)
$(error RUNTIME must be xsh or zxsh)
endif

# Acquires RUNTIME and copies it into .work/tmp/$(1), named `pair`, as the siblings xsht expects.
define pair
pair="$$root/.work/tmp/$(1)"; \
	mkdir -p "$$pair"; \
	bootstrap/$(RUNTIME)-products "$$pair-provenance.json" > "$$pair-products.env"; \
	. "$$pair-products.env"; \
	cp "$$XSH" "$$pair/xsh"; \
	cp "$$XSHT" "$$pair/xsht"; \
	if [ "$(RUNTIME)" = zxsh ]; then cp "$$XSH" "$$pair/zxsh"; fi
endef

test: test-native

lint:
	@set -eu; \
	root=$$PWD; \
	$(call pair,lint-pair); \
	xsht="$$pair/xsht"; \
	(cd "$$root/src/buildlib/xsh" && "$$xsht" check .); \
	(cd "$$root/scripts" && "$$xsht" check darwin_sdk.xsh darwin_cc.xsh tasks.xsh package_xsh.xsh stage_xsh_release.xsh mutate_xsh.xsh compare_zxsh.xsh); \
	(cd "$$root/tests/xsh" && "$$xsht" check .); \
	XSH_MODULE_PATH="$$root/src/buildlib/xsh" "$$xsht" check "$$root/tests/qualification/darwin_cc.xsh"

# Real cross-link qualification; callers supply the locked Zig cache and a Rust toolchain with
# the matching Darwin target standard library. No Apple SDK or host tools are used.
test-darwin-cc:
	@set -eu; \
	root=$$PWD; \
	$(call pair,darwin-cc-pair); \
	XSH_MODULE_PATH="$$root/src/buildlib/xsh" TMPDIR="$$root/.work/tmp" \
	  "$$pair/xsh" "$$root/tests/qualification/darwin_cc.xsh" -- \
	  "$(DARWIN_CC_LOCK)" "$(DARWIN_CC_CACHE)" "$(DARWIN_CC_SYSROOT)" "$(DARWIN_CC_RUSTC)" "$(DARWIN_CC_LLD)"

coverage:
	@set -eu; \
	root=$$PWD; \
	mkdir -p "$$root/.work/coverage"; \
	$(call pair,coverage-pair); \
	cd "$$root/src/buildlib/xsh" && TMPDIR="$$root/.work/tmp" "$$pair/xsht" test --cov --cov-json "$$root/.work/coverage/coverage.json" -j 1 _test.xsh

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
	$(call pair,xsht-pair); \
	cd "$$root/src/buildlib/xsh" && TMPDIR="$$root/.work/tmp" "$$pair/xsht" test $(TESTS)

JOBS ?= 4

# Disable each refusal in the shipped XSH modules on scratch copies and run the native tests.
mutate-xsh:
	@set -eu; \
	root=$$PWD; \
	$(call pair,mutate-xsh-pair); \
	args="--jobs $(JOBS)"; \
	if [ -n "$(BASE)" ]; then args="$$args --base \"$(BASE)\""; fi; \
	cd "$$root" && eval TMPDIR="$$root/.work/tmp" XSH="$$pair/xsh" XSHT="$$pair/xsht" "$$pair/xsh" "$$root/scripts/mutate_xsh.xsh" -- $$args

# Runs Buildlib's native tests and its commands under the pinned XSH and the ZXSH build, each in its own
# clone of HEAD, and fails when a difference is not listed in scripts/zxsh-differences.txt.
compare-zxsh:
	@set -eu; \
	root=$$PWD; \
	mkdir -p "$$root/.work/tmp"; \
	bootstrap/xsh-products "$$root/.work/tmp/compare-xsh.json" > "$$root/.work/tmp/compare-xsh.env"; \
	bootstrap/zxsh-products "$$root/.work/tmp/compare-zxsh.json" > "$$root/.work/tmp/compare-zxsh.env"; \
	. "$$root/.work/tmp/compare-zxsh.env"; zxsh=$$XSH zxsht=$$XSHT; \
	. "$$root/.work/tmp/compare-xsh.env"; \
	TMPDIR="$$root/.work/tmp" "$$XSH" "$$root/scripts/compare_zxsh.xsh" -- "$$XSH" "$$XSHT" "$$zxsh" "$$zxsht"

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
