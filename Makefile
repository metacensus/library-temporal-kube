.PHONY: help static install-tools proto mocks gen lint-proto-check breaking fmt vet test test-race test-integration lint tidy-check check release latest

.DEFAULT_GOAL := help

# Read out of go.mod so no copy can drift from what CI's setup-go uses.
GEN_TOOLCHAIN := go$(shell sed -n 's/^go //p' go.mod | head -1)
ifeq ($(GEN_TOOLCHAIN),go)
$(error could not read the Go version from go.mod; refusing to run unpinned)
endif
TOOL_PATH := PATH="$(CURDIR)/.bin:$$PATH"

TWF_VERSION := 0.16.0

help:
	@awk -F' — ' '/^## /{ sub(/^## /, ""); printf "  make %-22s %s\n", $$1, $$2 }' $(MAKEFILE_LIST)

## install-tools — install buf, the protoc plugins, mockery, golangci-lint and workflowcheck from tools/go.mod into .bin
install-tools:
	@mkdir -p .bin
	@cd tools && GOWORK=off GOTOOLCHAIN=$(GEN_TOOLCHAIN) GOBIN=$(CURDIR)/.bin go install tool

## proto — regenerate protobuf code
proto: install-tools
	@$(TOOL_PATH) buf generate

## mocks — regenerate mocks
mocks: install-tools
	@GOWORK=off GOTOOLCHAIN=$(GEN_TOOLCHAIN) $(TOOL_PATH) mockery

## gen — proto + mocks
gen: proto mocks

## lint-proto-check — buf lint and format check
lint-proto-check: install-tools
	@$(TOOL_PATH) buf lint
	@$(TOOL_PATH) buf format -d --exit-code

## breaking — buf breaking against origin/main
breaking: install-tools
	@$(TOOL_PATH) buf breaking --against '.git#ref=origin/main'

## fmt — rewrite with gofmt (skip gen/)
fmt:
	@gofmt -w $$(git ls-files '*.go' | grep -v '^gen/')

## vet — go vet, integration-tagged code included
vet:
	@GOTOOLCHAIN=$(GEN_TOOLCHAIN) go vet -tags=integration ./...

## test — unit tests
test:
	@GOTOOLCHAIN=$(GEN_TOOLCHAIN) go test ./...

## test-race — unit tests under the race detector
test-race:
	@GOTOOLCHAIN=$(GEN_TOOLCHAIN) go test -race -count=1 ./...

## test-integration — unit tests and those that start a cluster in a container, under the race detector (needs Docker)
test-integration:
	@GOTOOLCHAIN=$(GEN_TOOLCHAIN) go test -race -tags=integration -count=1 ./...

## lint — proto lint, fmt check, vet, golangci-lint, workflowcheck
lint: lint-proto-check install-tools vet
	@test -z "$$(gofmt -l $$(git ls-files '*.go' | grep -v '^gen/') | tee /dev/stderr)"
	@GOTOOLCHAIN=$(GEN_TOOLCHAIN) $(TOOL_PATH) golangci-lint run ./...
	@GOTOOLCHAIN=$(GEN_TOOLCHAIN) $(TOOL_PATH) workflowcheck ./...

## tidy-check — go mod tidy leaves both modules unchanged
tidy-check:
	@GOTOOLCHAIN=$(GEN_TOOLCHAIN) go mod tidy
	@cd tools && GOTOOLCHAIN=$(GEN_TOOLCHAIN) go mod tidy
	@git diff --exit-code -- go.mod go.sum tools/go.mod tools/go.sum || (echo 'go.mod dirty; run go mod tidy' && exit 1)

## static — generated code fresh, tidy, lint, twf: every gate that needs no cluster
static: install-tools
	@$(TOOL_PATH) buf generate
	@git diff --exit-code -- gen proto || (echo 'proto gen dirty; run make proto' && exit 1)
	@GOWORK=off GOTOOLCHAIN=$(GEN_TOOLCHAIN) $(TOOL_PATH) mockery
	@git diff --exit-code -- mocks || (echo 'mocks dirty; run make mocks' && exit 1)
	@$(MAKE) tidy-check
	@$(MAKE) lint
	@npx -y @temporal-architect/twf@$(TWF_VERSION) check twf

## check — everything CI gates but breaking: static, then unit and integration tests
check: static test-integration

## release — tag and push VERSION=x.y.z or the next TYPE=major|minor|patch; prompts unless YES=1
release:
	@set -e; \
	git fetch -q --tags origin main; \
	VERSION=$$(./scripts/version.sh "$(VERSION)" "$(TYPE)"); \
	TAG="v$$VERSION"; \
	if git ls-remote --exit-code --tags origin "refs/tags/$$TAG" >/dev/null 2>&1; then \
		echo "Error: Tag $$TAG already exists on origin"; \
		exit 1; \
	fi; \
	if [ -n "$$(git status --porcelain)" ]; then \
		echo "Error: working tree is dirty; commit or clean it before releasing"; \
		exit 1; \
	fi; \
	if ! git merge-base --is-ancestor HEAD origin/main; then \
		echo "Error: HEAD is not on origin/main; refusing to tag"; \
		exit 1; \
	fi; \
	echo "About to tag and push $$TAG, which consumers pin in go.mod."; \
	if [ "$(YES)" != "1" ]; then \
		if [ -t 0 ]; then \
			printf "Proceed? [y/N] "; read -r reply; \
			case "$$reply" in y|Y|yes|YES) ;; *) echo "Aborted."; exit 1;; esac; \
		else \
			echo "Refusing to release non-interactively; pass YES=1 if you mean it."; \
			exit 1; \
		fi; \
	fi; \
	git tag -a "$$TAG" -m "Release $$VERSION" && \
	git push origin "$$TAG" && \
	echo "Released: $$TAG"

## latest — print the most recent version tag
latest:
	@bash -c '. scripts/version.sh && v=$$(get_latest_version) && [ -n "$$v" ] && echo v$$v || true'
