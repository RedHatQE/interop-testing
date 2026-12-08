BINARY  := ote--interop
# Version symbols live in the OTE framework module, not this one.
OTE_PKG := github.com/openshift-eng/openshift-tests-extension

# The --component identifier for this extension (product:kind:name).
COMPONENT := acm:layered-product:interop-test

# Runtime location of per-product test-suite assets. Exported so the binary
# (and the subprocesses the adapter execs) inherit it. Override with
# `make OTE__TS__DIR=/some/path ...`.
export OTE__TS__DIR ?= $(CURDIR)/test-suites

GIT_COMMIT := $(shell git rev-parse --short HEAD 2>/dev/null || echo "unknown")
BUILD_DATE := $(shell date -u +'%Y-%m-%dT%H:%M:%SZ')
GIT_TREE_STATE := $(shell if git diff --quiet 2>/dev/null; then echo clean; else echo dirty; fi)

LDFLAGS := -X '$(OTE_PKG)/pkg/version.CommitFromGit=$(GIT_COMMIT)' \
           -X '$(OTE_PKG)/pkg/version.BuildDate=$(BUILD_DATE)' \
           -X '$(OTE_PKG)/pkg/version.GitTreeState=$(GIT_TREE_STATE)'

.PHONY: build test test-suite list validate clean

build:
	# GO_COMPLIANCE_POLICY="exempt_all" is for test binaries only (disables FIPS
	# policies for this compile); do not set it globally.
	GO_COMPLIANCE_POLICY="exempt_all" go build -ldflags "$(LDFLAGS)" -o $(BINARY) ./cmd/ote--interop/...

# Unit tests (adapter: timeouts, TERM traps, skip exit code, expansion) plus
# the regression test for the sourced test-suite shell library.
test:
	go test ./...
	bash test-suites/utils/roll-deployment-to-digest.test.sh

# Cluster-facing smoke: runs a real suite against the current kubeconfig.
test-suite: build
	./$(BINARY) run-suite preset//acm//opp

list: build
	./$(BINARY) list tests --component $(COMPONENT)

validate: build
	@echo "==> info"
	./$(BINARY) info --component $(COMPONENT)
	@echo "==> list tests"
	./$(BINARY) list tests --component $(COMPONENT) --output names
	@echo "==> list suites"
	./$(BINARY) list suites --component $(COMPONENT)
	@echo "==> cclm suite order"
	@set -e; \
	expected=$$(mktemp); actual=$$(mktemp); \
	trap 'rm -f "$$expected" "$$actual"' EXIT; \
	printf '%s\n' \
		'[sig--acm--cclm-2spoke] Two-spoke execute' \
		'[sig--acm--cclm-2spoke] Two-spoke verify' \
		'[sig--acm--cclm-2spoke] Two-spoke execute return' \
		'[sig--acm--cclm-2spoke] Two-spoke verify return' > "$$expected"; \
	./$(BINARY) list tests --component $(COMPONENT) --suite preset//acm//cclm--2spoke --output names > "$$actual"; \
	diff -u "$$expected" "$$actual"; \
	printf '%s\n' \
		'[sig--acm--cclm-hub-spoke] Hub-spoke execute' \
		'[sig--acm--cclm-hub-spoke] Hub-spoke verify' \
		'[sig--acm--cclm-hub-spoke] Hub-spoke execute return' \
		'[sig--acm--cclm-hub-spoke] Hub-spoke verify return' > "$$expected"; \
	./$(BINARY) list tests --component $(COMPONENT) --suite preset//acm//cclm--hub-spoke --output names > "$$actual"; \
	diff -u "$$expected" "$$actual"
	@echo "==> Validation passed."

clean:
	rm -f $(BINARY)
