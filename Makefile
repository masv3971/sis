# ==============================================================================
# Configuration Variables
# ==============================================================================

NAME                    := sis
# Both must stay above the include at the end: they turn on the shared docker-* and start/stop/restart targets.
IMAGE                   = docker.sunet.se/iam_vc/sis
COMPOSE_FILES           = docker-compose.yaml
# The local test target takes GOTEST_FLAGS; drop this when central#13 lands.
CENTRAL_SKIP            = test

# ==============================================================================
# Phony Targets Declaration
# ==============================================================================

.PHONY: pki vc-integration vscode \
	build test vet fmt-check \
	swagger swagger-restadmin swagger-fmt swagger-check \
	web-install web-dev web-build web web-ci web-e2e \
	diagram

# ==============================================================================
# Code Quality & Security
# ==============================================================================

# Versions that `make tools-install` installs and CI uses.
STATICCHECK_VERSION ?= v0.8.2
GOVULNCHECK_VERSION ?= v1.9.0

lint: fmt-check vet staticcheck vulncheck swagger-check ## Run every CI check


# ==============================================================================
# Docker Compose Operations
# ==============================================================================

pki: ## Create the development CA and TLS certificates in developer_tools/pki (keeps existing ones)
	$(info Creating development PKI)
	./developer_tools/scripts/create_pki.sh

# Adds pki as a prerequisite of the shared start.
start: pki

# Needs the SUNET/vc images (docker.sunet.se/iam_vc/{apigw,issuer,registry}; pin with VC_IMAGE_TAG)
# and a vc build whose Edu-API client reads Edu-API v1.0 Final: with an older
# one the tests fail, unless SIS_VC_SKIP_PRE_FINAL=1 turns that into a skip.
# --build makes the run test the current checkout, not a cached sis image.
vc-integration: pki ## Issue a credential from SIS through SUNET/vc (needs the vc images)
	$(info Starting SIS and the SUNET/vc stack)
	docker compose -f docker-compose.yaml -f docker-compose.vc.yaml up -d --build --remove-orphans --wait
	SIS_VC_APIGW_URL=https://172.28.0.20:8080 SIS_VC_SIS_URL=https://172.28.0.10:8080 SIS_VC_MELLON_URL=https://172.28.0.11:8443 SIS_VC_STUDENTS_URL=https://172.28.0.12:8443 \
		go test -tags vcintegration -count=1 -v ./internal/vcintegration/

vscode: gh-install central-sync-install tools-install ## Set up VS Code development environment
	$(info Installing APT packages)
	sudo apt-get update && sudo apt-get install -y \
		protobuf-compiler \
		netcat-openbsd \
		plantuml \
		cmake \
		pkg-config \
		nodejs \
		npm
	$(info Installing yq)
	sudo wget https://github.com/mikefarah/yq/releases/latest/download/yq_linux_amd64 -O /usr/local/bin/yq &&\
    sudo chmod +x /usr/local/bin/yq
	$(info Installing act for local GitHub Actions testing)
	curl -sfL https://raw.githubusercontent.com/nektos/act/master/install.sh | sudo bash -s -- -b /usr/local/bin
	$(info Installing web SPA dependencies)
	cd web && npm install
	$(info )
	$(info ==> vscode setup complete.)
	$(info     'make build' and 'make docker-build' now work out of the box.)

# ==============================================================================
# Swagger Documentation
# ==============================================================================
# swag is pinned as a Go tool in go.mod (`go tool swag`), so the generator
# always matches the github.com/swaggo/swag library the docs package imports.
# --parseFuncBody picks up the free-standing per-entity blocks in
# restadmin/swagger.go (the generic handlers are mounted once per entity).

SWAG         := go tool swag
# The Dockerfile build stage runs `make swagger` before `go build`.
SWAGGER_OPTS := --packageName restadmin --parseInternal --parseFuncBody --quiet

swagger: swagger-fmt swagger-restadmin swagger-oeapi swagger-eduapi ## Generate all Swagger docs

swagger-fmt: ## Format Swagger annotations
	$(SWAG) fmt -d internal/adapter/inbound/restadmin,internal/adapter/inbound/convertapi -g swagger.go
	$(SWAG) fmt -d internal/adapter/inbound/oeapi/apidoc -g swagger.go
	$(SWAG) fmt -d internal/adapter/inbound/eduapi/apidoc -g swagger.go

swagger-restadmin: ## Generate /api/v1 Swagger docs into docs/restadmin
	$(info Generating /api/v1 Swagger docs)
	$(SWAG) init -d internal/adapter/inbound/restadmin,internal/adapter/inbound/convertapi,internal/command,internal/readmodel,internal/core/domain,internal/auth,pkg/helpers \
		-g swagger.go --output docs/restadmin $(SWAGGER_OPTS)

# OEAPI and Edu-API are separate swag instances, so the UI can switch between
# the three documents.
swagger-oeapi: ## Generate /oeapi Swagger docs into docs/oeapi
	$(info Generating /oeapi Swagger docs)
	$(SWAG) init -d internal/adapter/inbound/oeapi/apidoc,pkg/oeapi,internal/core/domain,internal/auth,pkg/helpers \
		-g swagger.go --output docs/oeapi --packageName oeapi --instanceName oeapi \
		--parseInternal --parseFuncBody --quiet

swagger-eduapi: ## Generate Edu-API Swagger docs into docs/eduapi
	$(info Generating Edu-API Swagger docs)
	$(SWAG) init -d internal/adapter/inbound/eduapi/apidoc,pkg/eduapi,internal/core/domain,internal/auth,pkg/helpers \
		-g swagger.go --output docs/eduapi --packageName eduapi --instanceName eduapi \
		--parseInternal --parseFuncBody --quiet

swagger-check: swagger ## Fail if the committed Swagger docs are stale
	@out="$$(git status --porcelain -- docs/ internal/adapter/inbound/restadmin/ internal/adapter/inbound/oeapi/apidoc/ internal/adapter/inbound/eduapi/apidoc/)"; \
	if [ -n "$$out" ]; then \
		echo "$$out"; git --no-pager diff -- docs/ internal/adapter/inbound/restadmin/ internal/adapter/inbound/oeapi/apidoc/ internal/adapter/inbound/eduapi/apidoc/; \
		echo "Swagger docs are stale: run 'make swagger' and commit the result"; exit 1; \
	fi

# ==============================================================================
# Diagrams
# ==============================================================================
# PlantUML sources live in docs/diagrams/*.puml; each renders to a PNG next
# to its source. plantuml is installed by 'make vscode'.

diagram: ## Generate PlantUML diagrams
	plantuml -charset UTF-8 -tpng docs/diagrams/*.puml

# ==============================================================================
# Build & Test
# ==============================================================================

build: ## Build the sis binary into ./bin
	$(info Building $(NAME))
	CGO_ENABLED=0 go build -o ./bin/$(NAME) ./cmd/sis

# Extra `go test` flags, e.g. GOTEST_FLAGS="-race -count=1" (CI). The
# Postgres and AMQP integration tests run only when SIS_TEST_DATABASE_URL /
# SIS_TEST_AMQP_URL are set.
GOTEST_FLAGS ?=

test: ## Run all Go tests (override GOTEST_FLAGS)
	$(info Running tests)
	go test $(GOTEST_FLAGS) ./...

vet: ## Run go vet
	go vet ./...

fmt-check: ## Fail if any Go file is not gofmt-formatted
	@out="$$(gofmt -l .)"; if [ -n "$$out" ]; then \
		echo "Not gofmt-formatted (run 'gofmt -w .'):"; echo "$$out"; exit 1; \
	fi

# ==============================================================================
# Web (React + TypeScript SPA)
# ==============================================================================

web-install: ## Install web SPA dependencies
	cd web && npm install

web-dev: pki ## Run the SPA dev server (its proxy trusts the dev CA)
	cd web && npm run dev

web-build: ## Build the SPA for production
	cd web && npm run build

web: web-install web-build ## Install SPA dependencies and build (one-shot)

web-ci: ## Install SPA dependencies from the lockfile and build (CI, as in the Dockerfile)
	cd web && npm ci && npm run build

# CI sets this empty. On the runner --with-deps only adds fonts, and its
# apt-get step fails whenever the Ubuntu mirrors are unreachable.
PLAYWRIGHT_DEPS ?= --with-deps

web-e2e: ## Build the SPA and run the browser tests against a local SIS (needs Go and Node)
	cd web && npm ci && npm run build && npx playwright install $(PLAYWRIGHT_DEPS) chromium && npx playwright test

-include .central/common.mk
