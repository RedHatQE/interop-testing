BINARY := acm-virt-tests
GO_PKG_NAME := github.com/RedHatQE/interop-testing/interop/test/ote
COMPONENT_ACM := acm:layered-product:interop-test
COMPONENT_CNV := cnv:layered-product:interop-test

.PHONY: build test run-suite validate clean

build:
	CGO_ENABLED=0 go build -o $(BINARY) ./cmd/acm-virt-tests/...

test:
	go test ./...

run-suite: build
	./$(BINARY) run-suite preset//acm//cclm

validate: build
	@echo "==> Validating the default ACM component..."
	./$(BINARY) info --component $(COMPONENT_ACM)
	./$(BINARY) list tests --component $(COMPONENT_ACM) --output names
	./$(BINARY) list suites --component $(COMPONENT_ACM)
	@echo "==> Validating the CNV component..."
	./$(BINARY) info --component $(COMPONENT_CNV)
	./$(BINARY) list tests --component $(COMPONENT_CNV) --suite preset//cnv//upgrade --output names
	./$(BINARY) list suites --component $(COMPONENT_CNV)
	@echo "==> Validation passed."

clean:
	rm -f $(BINARY)
