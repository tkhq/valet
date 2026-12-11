# Valet Makefile
# ==============
#
# Local development, tests, end-to-end validation and the local Kubernetes
# environment for Valet. Run `make help` to list the targets.

.PHONY: help install \
        dev-api-node dev-web dev-local dev-stop dev-restart dev-clean dev-keycloak dev-keycloak-down \
        smoke-session smoke-orchestrator eval e2e e2e-clean post-deploy \
        test test-unit test-integration test-pg \
        lint typecheck generate-registries \
        k8s-sandbox-install k8s-sandbox-uninstall k8s-build k8s-build-api k8s-build-fast k8s-up k8s-down k8s-logs

DOCKER_COMPOSE = docker compose
PNPM = pnpm

# Colors for output
GREEN = \033[0;32m
YELLOW = \033[0;33m
RED = \033[0;31m
NC = \033[0m # No Color

# Default target
help: ## Show this help message
	@echo "Valet"
	@echo "========================================"
	@echo ""
	@echo "Usage: make [target]"
	@echo ""
	@echo "Targets:"
	@grep -E '^[a-zA-Z_-]+:.*?## .*$$' $(MAKEFILE_LIST) | sort | awk 'BEGIN {FS = ":.*?## "}; {printf "  $(GREEN)%-20s$(NC) %s\n", $$1, $$2}'

# ==========================================
# Setup & Installation
# ==========================================

install: ## Install all dependencies
	@echo "$(GREEN)Installing dependencies...$(NC)"
	$(PNPM) install

# ==========================================
# Development Servers
# ==========================================

# ── Greenfield Node API + web (agent-loop only) ──
# Runs @valet/api + @valet/web together. Requires ANTHROPIC_API_KEY in your environment.
#
# dev-api-node keeps dev state worktree-local: when VALET_DATA_DIR,
# VALET_PG_DATA_DIR, and DATABASE_URL are all unset, it exports
# VALET_DATA_DIR=./.valet-dev (PGlite at .valet-dev/pg, blobs at
# .valet-dev/blobs). Rationale and caveats: CLAUDE.md "The dev loop".

dev-api-node: ## Start the new Node API (@valet/api) on :8788
	@echo "$(GREEN)Starting @valet/api on :8788$(NC)"
	@set -a; [ -f .env ] && . ./.env; set +a; \
	if [ -z "$$ANTHROPIC_API_KEY" ]; then echo "$(RED)ANTHROPIC_API_KEY is required (env or .env)$(NC)"; exit 1; fi; \
	if [ -z "$$BETTER_AUTH_SECRET" ] && [ -z "$$VALET_LOCAL_AUTH" ]; then export VALET_LOCAL_AUTH=1; fi; \
	if [ -f config/valet.dev.yaml ] && [ -z "$$VALET_CONFIG" ]; then export VALET_CONFIG="$$(pwd)/config/valet.dev.yaml"; fi; \
	if [ -z "$$VALET_DATA_DIR" ] && [ -z "$$VALET_PG_DATA_DIR" ] && [ -z "$$DATABASE_URL" ]; then export VALET_DATA_DIR="$$(pwd)/.valet-dev"; fi; \
	cd packages/api && PORT=8788 $(PNPM) run dev

dev-web: ## Start the new web client (@valet/web) on :5173
	@echo "$(GREEN)Starting @valet/web on :5173 (proxy → :8788)$(NC)"
	cd packages/web && $(PNPM) run dev

dev-local: ## Start API + web together (greenfield agent-loop stack)
	@echo "$(GREEN)Starting greenfield API + web. Open http://localhost:5173$(NC)"
	@make -j2 dev-api-node dev-web

dev-stop: ## Stop the dev stack on :8788/:5173 gracefully (flushes PGlite, no corruption)
	@echo "$(GREEN)Stopping the dev stack on :8788/:5173$(NC)"
	@# SIGTERM the whole ancestry of each port listener — leaf first so the api
	@# node closes PGlite cleanly (a SIGKILL mid-write corrupts the data dir).
	@# Killing `make dev-local` alone does NOT reap its tsx-spawned node children,
	@# which is why they used to orphan and thrash the database.
	@for port in 8788 5173; do \
		for pid in $$(lsof -nP -iTCP:$$port -sTCP:LISTEN -t 2>/dev/null); do \
			chain="$$pid"; cur=$$pid; \
			for _ in 1 2 3 4 5 6; do \
				case "$$(ps -o command= -p $$cur 2>/dev/null)" in *"make dev-local"*) break;; esac; \
				pp=$$(ps -o ppid= -p $$cur 2>/dev/null | tr -d ' '); \
				if [ -z "$$pp" ] || [ "$$pp" = "1" ]; then break; fi; \
				chain="$$chain $$pp"; cur=$$pp; \
			done; \
			kill -TERM $$chain 2>/dev/null || true; \
		done; \
	done
	@# Wait up to 10s for a clean release, then SIGKILL whatever still holds a port.
	@for _ in 1 2 3 4 5 6 7 8 9 10; do \
		[ -z "$$(lsof -nP -iTCP:8788 -iTCP:5173 -sTCP:LISTEN -t 2>/dev/null)" ] && break; \
		sleep 1; \
	done
	@for port in 8788 5173; do \
		pids=$$(lsof -nP -iTCP:$$port -sTCP:LISTEN -t 2>/dev/null); \
		[ -n "$$pids" ] && { echo "$(RED)force-killing stuck listener on :$$port$(NC)"; kill -9 $$pids 2>/dev/null; } || true; \
	done
	@echo "$(GREEN)Stopped.$(NC)"

dev-restart: ## Stop then start the dev stack cleanly (dev-stop + dev-local)
	@make dev-stop
	@make dev-local

dev-clean: ## Delete this worktree's dev data (.valet-dev: PGlite db + blobs)
	rm -rf .valet-dev
	@echo "$(GREEN)Removed ./.valet-dev. The next 'make dev-local' starts a fresh database.$(NC)"

dev-keycloak: ## Start local Keycloak (:8081) for testing the auth-v2 OIDC/SSO path
	@echo "$(GREEN)Starting Keycloak on http://localhost:8081 (admin/admin)$(NC)"
	$(DOCKER_COMPOSE) --profile keycloak up -d keycloak
	@echo "Waiting for the valet realm to come up..."
	@i=0; until curl -sf http://localhost:8081/realms/valet/.well-known/openid-configuration >/dev/null 2>&1; do \
		i=$$((i+1)); \
		if [ $$i -ge 60 ]; then echo "$(RED)Keycloak didn't come up after 120s — check '$(DOCKER_COMPOSE) logs keycloak'$(NC)"; exit 1; fi; \
		sleep 2; \
	done
	@echo "$(GREEN)Keycloak ready.$(NC) Add to .env, then run 'make dev-local':"
	@echo "  BETTER_AUTH_SECRET=dev-only-secret-change-me"
	@echo "  AUTH_OIDC_ISSUER=http://localhost:8081/realms/valet"
	@echo "  AUTH_TRUSTED_ORIGINS=http://localhost:8081"
	@echo "  AUTH_OIDC_CLIENT_ID=valet"
	@echo "  AUTH_OIDC_CLIENT_SECRET=valet-dev-secret"
	@echo "  AUTH_OIDC_DOMAIN=valet.test"
	@echo "  AUTH_OIDC_NAME=Keycloak"
	@echo "  AUTH_TRUSTED_ORIGINS=http://localhost:8081  # sso plugin trusts the issuer's discovery URL"
	@echo "$(YELLOW)Comment out VALET_LOCAL_AUTH in .env first$(NC) — the stub identity is an admin, so"
	@echo "the api refuses to boot with real auth and the stub together."
	@echo "Test users: alice@valet.test / bob@valet.test, password 'password'"
	@echo "No extra variables are needed for teams: the realm emits group membership"
	@echo "as the 'groups' claim, plus a 'groups_asserted' marker claim."
	@echo "  alice -> /platform/admins      = member and admin of team 'platform'"
	@echo "  bob   -> /platform, /research  = member of both teams"
	@echo "$(YELLOW)Keycloak imports a realm only when that realm is absent. After you edit"
	@echo "docker/keycloak/valet-realm.json, run 'make dev-keycloak-down && make dev-keycloak'.$(NC)"

dev-keycloak-down: ## Stop the local Keycloak container
	$(DOCKER_COMPOSE) --profile keycloak down keycloak

smoke-session: ## Full-stack session smoke: real Anthropic + Docker sandbox round-trip
	@set -a; [ -f .env ] && . ./.env; set +a; \
	if [ -z "$$ANTHROPIC_API_KEY" ]; then echo "$(RED)ANTHROPIC_API_KEY is required (env or .env)$(NC)"; exit 1; fi; \
	$(PNPM) --filter @valet/api smoke:session

smoke-orchestrator: ## Orchestrator smoke: ensure + one real Anthropic turn (no Docker)
	@set -a; [ -f .env ] && . ./.env; set +a; \
	if [ -z "$$ANTHROPIC_API_KEY" ]; then echo "$(RED)ANTHROPIC_API_KEY is required (set it in .env or the environment)$(NC)"; exit 1; fi; \
	$(PNPM) --filter @valet/api smoke:orchestrator

eval: ## Run the eval suite through the engine (real LLM). EVAL_ARGS="--filter x --save-baseline --json ..."
	@set -a; [ -f .env ] && . ./.env; set +a; \
	if [ -z "$$ANTHROPIC_API_KEY" ]; then echo "$(RED)ANTHROPIC_API_KEY is required (set it in .env or the environment)$(NC)"; exit 1; fi; \
	$(PNPM) --filter @valet/eval start $(EVAL_ARGS)

e2e: ## Unified e2e scorecard (see docs/specs/2026-07-25-e2e-runner-design.md). E2E_ARGS="--list|--doctor|--only <ids>|--json|--verbose"
	$(PNPM) exec tsx scripts/e2e.ts $(E2E_ARGS)

post-deploy: ## Run real user journeys against a deployed Valet (runbook: docs/testing/post-deploy-journeys.md). POST_DEPLOY_ARGS="--list|--only <ids>|--json|--sweep"
	$(PNPM) exec tsx scripts/post-deploy.ts $(POST_DEPLOY_ARGS)

e2e-clean: ## Sweep state leaked by crashed e2e runs. Idempotent. NOTE: removes ALL local valet-sandbox-* containers, including dev-local session sandboxes (they are recreated on demand).
	@echo "$(YELLOW)Removing valet sandbox containers…$(NC)"
	@for c in $$(docker ps -aq --filter "name=valet-sandbox-" 2>/dev/null); do docker rm -f $$c; done
	@echo "$(YELLOW)Stopping e2e keycloak…$(NC)"
	-@$(DOCKER_COMPOSE) --profile keycloak rm -sf keycloak 2>/dev/null || true
	@echo "$(YELLOW)Removing fullstack scratch dir…$(NC)"
	rm -rf /tmp/valet-e2e-fullstack
	@echo "$(YELLOW)Removing the valet-e2e helm release + namespaces (rancher-desktop only)…$(NC)"
	-@if command -v helm >/dev/null && kubectl --context rancher-desktop config get-contexts rancher-desktop >/dev/null 2>&1; then \
		helm --kube-context rancher-desktop -n valet-e2e uninstall valet-e2e 2>/dev/null || true; \
		kubectl --context rancher-desktop delete namespace valet-e2e valet-e2e-sandboxes --ignore-not-found --wait=false; \
	else echo "  (no rancher-desktop context — skipping k8s cleanup)"; fi
	@echo "$(GREEN)e2e state clean.$(NC)"

# ==========================================
# agent-sandbox (vendored, Rancher Desktop only)
# ==========================================
# CONTEXT SAFETY: the machine's default kubectl context may point at a
# PRODUCTION cluster. Every command below pins --context rancher-desktop
# explicitly and never touches the ambient current-context. See
# deploy/agent-sandbox/README.md.

AGENT_SANDBOX_VERSION ?= v0.5.1
AGENT_SANDBOX_MANIFEST = deploy/agent-sandbox/$(AGENT_SANDBOX_VERSION)/manifest.yaml
KUBECTL_RANCHER = kubectl --context rancher-desktop

# Image tags — concrete (never `:latest`) so the chart's
# `imagePullPolicy: IfNotPresent` never tries a registry pull; k3s (cri-
# dockerd, moby mode) sees images built straight into the local Docker
# daemon's image store. See docs/specs/2026-07-15-kubernetes-deployment-design.md
# decision 2.
K8S_API_IMAGE ?= valet-api:dev
K8S_SANDBOX_IMAGE ?= valet-sandbox:dev

# BuildKit is what enables the pnpm-store cache mount in Dockerfile.api;
# every k8s-build* target enables it explicitly so behavior is stable
# regardless of the developer's DOCKER_BUILDKIT env setting.
K8S_BUILD_ENV = DOCKER_BUILDKIT=1
# Moby build-cache cap: after each docker build the prune step keeps at most
# this many GB, preventing disk exhaustion from repeated local bakes.
VALET_PREBUILD_BUILD_CACHE_GB ?= 10

k8s-build: ## Build BOTH the api and sandbox images (full rebuild). Slower — prefer k8s-build-api when only the api/web changed.
	@docker info >/dev/null 2>&1 || { \
	  echo "$(YELLOW)docker daemon not reachable.$(NC) This target uses plain 'docker build'"; \
	  echo "  because our reference env runs Rancher Desktop in MOBY mode (decision 2)."; \
	  echo "  If you switched Rancher Desktop to CONTAINERD mode, there is no docker socket —"; \
	  echo "  build with 'nerdctl --namespace k8s.io build -f docker/Dockerfile.api -t $(K8S_API_IMAGE) .'"; \
	  echo "  (and likewise for docker/Dockerfile.sandbox-k8s) so the images reach k3s pods."; \
	  exit 1; }
	@echo "$(GREEN)Building $(K8S_API_IMAGE) from docker/Dockerfile.api$(NC)"
	$(K8S_BUILD_ENV) docker build -f docker/Dockerfile.api -t $(K8S_API_IMAGE) .
	docker builder prune -f --keep-storage=$(VALET_PREBUILD_BUILD_CACHE_GB)GB || true
	@echo "$(GREEN)Building $(K8S_SANDBOX_IMAGE) from docker/Dockerfile.sandbox-k8s$(NC)"
	$(K8S_BUILD_ENV) docker build -f docker/Dockerfile.sandbox-k8s -t $(K8S_SANDBOX_IMAGE) .
	docker builder prune -f --keep-storage=$(VALET_PREBUILD_BUILD_CACHE_GB)GB || true
	docker tag $(K8S_SANDBOX_IMAGE) localhost:30500/$(K8S_SANDBOX_IMAGE)
	docker push localhost:30500/$(K8S_SANDBOX_IMAGE)
	@echo "$(GREEN)Built $(K8S_API_IMAGE) and $(K8S_SANDBOX_IMAGE)$(NC)"

k8s-build-api: ## Build ONLY the api image (skip sandbox). Use for iteration when sandbox contents haven't changed.
	@docker info >/dev/null 2>&1 || { echo "$(RED)docker daemon not reachable$(NC)"; exit 1; }
	@echo "$(GREEN)Building $(K8S_API_IMAGE) from docker/Dockerfile.api$(NC)"
	$(K8S_BUILD_ENV) docker build -f docker/Dockerfile.api -t $(K8S_API_IMAGE) .
	docker builder prune -f --keep-storage=$(VALET_PREBUILD_BUILD_CACHE_GB)GB || true

k8s-build-fast: ## Build ONLY the api image WITHOUT the workspace typecheck. Fastest inner loop; run `pnpm typecheck` yourself first.
	@docker info >/dev/null 2>&1 || { echo "$(RED)docker daemon not reachable$(NC)"; exit 1; }
	@echo "$(GREEN)Building $(K8S_API_IMAGE) (SKIP_TYPECHECK=1)$(NC)"
	$(K8S_BUILD_ENV) docker build --build-arg SKIP_TYPECHECK=1 -f docker/Dockerfile.api -t $(K8S_API_IMAGE) .
	docker builder prune -f --keep-storage=$(VALET_PREBUILD_BUILD_CACHE_GB)GB || true
	@echo "$(YELLOW)Containerd-mode note:$(NC) this target uses plain 'docker build' (Rancher"
	@echo "  Desktop in moby mode, our default — see decision 2 in the k8s design doc)."
	@echo "  If you've switched Rancher Desktop to containerd mode instead, these images"
	@echo "  won't be visible to k3s pods; use 'nerdctl --namespace k8s.io build' in place"
	@echo "  of 'docker build' above (documented as a variant, not the default)."
	@echo "$(YELLOW)Full-profile smoke check (manual, after 'make k8s-up' with a full-profile"
	@echo "  session):$(NC) exec into the sandbox pod and run 'ps aux' — expect code-server,"
	@echo "  ttyd, and 'node /gateway/dist/bin.js' all present. A headless-profile pod should"
	@echo "  show none of the three. Full end-to-end coverage: make e2e (fullstack-k8s step)."
	@echo "$(YELLOW)Docker-backend gateway testing:$(NC) 'make dev-local' defaults to a plain"
	@echo "  sandbox image with no gateway/ttyd/code-server. To exercise the gateway against"
	@echo "  the docker backend, point VALET_SANDBOX_IMAGE at $(K8S_SANDBOX_IMAGE) (or an"
	@echo "  equivalent build of docker/Dockerfile.sandbox-k8s) for a full-profile session."

k8s-sandbox-install: ## Install vendored agent-sandbox controller + CRD + webhook into Rancher Desktop
	@if ! kubectl config get-contexts rancher-desktop >/dev/null 2>&1; then \
		echo "$(RED)No 'rancher-desktop' kubectl context found. Enable Kubernetes in Rancher Desktop first.$(NC)"; \
		exit 1; \
	fi
	@echo "$(GREEN)Applying $(AGENT_SANDBOX_MANIFEST) to context rancher-desktop$(NC)"
	$(KUBECTL_RANCHER) apply -f $(AGENT_SANDBOX_MANIFEST)
	@echo "$(GREEN)Waiting for agent-sandbox-controller Deployment to be Available$(NC)"
	$(KUBECTL_RANCHER) -n agent-sandbox-system rollout status deployment/agent-sandbox-controller --timeout=120s
	$(KUBECTL_RANCHER) -n agent-sandbox-system wait --for=condition=Available deployment/agent-sandbox-controller --timeout=120s
	@echo "$(GREEN)Waiting for agent-sandbox-webhook-service to have endpoints (webhook Ready)$(NC)"
	@for i in $$(seq 1 30); do \
		EP=$$($(KUBECTL_RANCHER) -n agent-sandbox-system get endpoints agent-sandbox-webhook-service -o jsonpath='{.subsets[*].addresses[*].ip}' 2>/dev/null); \
		if [ -n "$$EP" ]; then echo "$(GREEN)Webhook Ready ($$EP)$(NC)"; exit 0; fi; \
		sleep 2; \
	done; \
	echo "$(RED)Timed out waiting for agent-sandbox-webhook-service endpoints$(NC)"; exit 1

k8s-sandbox-uninstall: ## Remove vendored agent-sandbox controller + CRD + webhook from Rancher Desktop
	@if ! kubectl config get-contexts rancher-desktop >/dev/null 2>&1; then \
		echo "$(RED)No 'rancher-desktop' kubectl context found. Enable Kubernetes in Rancher Desktop first.$(NC)"; \
		exit 1; \
	fi
	@echo "$(YELLOW)Deleting $(AGENT_SANDBOX_MANIFEST) from context rancher-desktop$(NC)"
	$(KUBECTL_RANCHER) delete -f $(AGENT_SANDBOX_MANIFEST) --ignore-not-found

# ==========================================
# Local k3s reference environment (Rancher Desktop)
# ==========================================
# CONTEXT SAFETY: same rule as above — every kubectl/helm invocation below
# pins --context/--kube-context rancher-desktop explicitly. Never operate on
# the ambient current-context (it may be a production cluster).

K8S_NAMESPACE ?= valet
HELM_RELEASE ?= valet
HELM_RANCHER = helm --kube-context rancher-desktop

k8s-up: ## Install agent-sandbox (if needed) + helm upgrade --install the valet chart onto Rancher Desktop
	@if ! kubectl config get-contexts rancher-desktop >/dev/null 2>&1; then \
		echo "$(RED)No 'rancher-desktop' kubectl context found. Enable Kubernetes in Rancher Desktop first.$(NC)"; \
		exit 1; \
	fi
	@$(MAKE) k8s-sandbox-install
	@set -a; [ -f .env ] && . ./.env; set +a; \
	if [ -z "$$ANTHROPIC_API_KEY" ]; then echo "$(RED)ANTHROPIC_API_KEY is required (env or .env)$(NC)"; exit 1; fi; \
	echo "$(GREEN)helm upgrade --install $(HELM_RELEASE) onto context rancher-desktop, namespace $(K8S_NAMESPACE)$(NC)"; \
	$(HELM_RANCHER) upgrade --install $(HELM_RELEASE) deploy/chart/valet \
	  --namespace $(K8S_NAMESPACE) --create-namespace \
	  --set api.secrets.anthropicApiKey="$$ANTHROPIC_API_KEY" \
	  --set api.auth.methods=password \
	  $(HELM_EXTRA_ARGS) \
	  --wait --timeout 5m
	@echo "$(GREEN)Deployed. Port-forward with:$(NC) kubectl --context rancher-desktop -n $(K8S_NAMESPACE) port-forward svc/$(HELM_RELEASE)-api 8080:80"
	@echo "  or add '127.0.0.1 valet.localdev' to /etc/hosts and open https://valet.localdev (self-signed cert)."

k8s-down: ## helm uninstall the valet release from Rancher Desktop (PVCs survive — see deploy/chart/valet/README.md for a full reset)
	@if ! kubectl config get-contexts rancher-desktop >/dev/null 2>&1; then \
		echo "$(RED)No 'rancher-desktop' kubectl context found. Enable Kubernetes in Rancher Desktop first.$(NC)"; \
		exit 1; \
	fi
	@echo "$(YELLOW)helm uninstall $(HELM_RELEASE) from context rancher-desktop, namespace $(K8S_NAMESPACE)$(NC)"
	-$(HELM_RANCHER) uninstall $(HELM_RELEASE) --namespace $(K8S_NAMESPACE)
	@echo "$(YELLOW)Note: bundled-postgres PVCs and any leftover Sandbox CRs survive by design.$(NC)"
	@echo "  Full reset: kubectl --context rancher-desktop -n $(K8S_NAMESPACE) delete pvc -l app.kubernetes.io/instance=$(HELM_RELEASE)"
	@echo "  kubectl --context rancher-desktop delete ns $(K8S_NAMESPACE) --ignore-not-found"

k8s-logs: ## Tail the valet api pod logs on Rancher Desktop
	$(KUBECTL_RANCHER) -n $(K8S_NAMESPACE) logs -l app.kubernetes.io/instance=$(HELM_RELEASE),app.kubernetes.io/component=api -f --tail=200

# Manual kill-mid-turn recovery proof (Engine v2 Phase 1 exit criterion).
# The automated cross-process SIGKILL test lives at
# packages/engine/test/kill-mid-turn.test.ts. To reproduce it by hand against a
# real Anthropic + Docker stack:
#   1. make dev-local            # API :8788 + web :5173 (needs ANTHROPIC_API_KEY + Docker)
#   2. In the web UI, send a prompt that runs a slow tool (e.g. a long shell/build).
#   3. While the tool is executing, kill the API process:  kill -9 <api pid>
#   4. Restart:  make dev-local
#   5. Confirm on reload: the turn completes, and the transcript shows the
#      interrupted tool call repaired to an "interrupted — result lost in
#      restart" error followed by the model's recovery — with NO duplicated tool
#      side effect. This is a human-visible pass, not a CI gate.
#
# Manual kill-mid-gate recovery proof (Engine v2 Phase 2 exit criterion).
# The automated cross-process SIGKILL test lives at
# packages/engine/test/kill-mid-gate.test.ts. To reproduce it by hand against a
# real Anthropic + Docker stack:
#   1. make dev-local            # API :8788 + web :5173 (needs ANTHROPIC_API_KEY + Docker)
#   2. In the web UI, send a prompt that triggers an approval decision gate
#      (a tool that calls requestDecision). Wait until the gate shows PENDING and
#      the turn is parked waiting on your approval.
#   3. While the gate is pending, kill the API process:  kill -9 <api pid>
#   4. Restart:  make dev-local
#   5. Confirm on reload: the browser resumes from its last event offset with NO
#      refetch flash, and the SAME pending gate is still shown (reconciliation
#      re-armed it — no duplicate/twin gate).
#   6. Resolve the gate from the web UI (approve). Confirm the suspended turn
#      replays and completes via the durable event log — the tool result and the
#      model's continuation stream in, and the submission settles completed. This
#      is a human-visible pass, not a CI gate.

# ==========================================
# Code Quality
# ==========================================

lint: ## Run linter
	@echo "$(GREEN)Running linter...$(NC)"
	$(PNPM) run lint 2>/dev/null || echo "$(YELLOW)No lint script configured$(NC)"

typecheck: generate-registries ## Run TypeScript type checking
	@echo "$(GREEN)Running type check...$(NC)"
	$(PNPM) run typecheck

# ==========================================
# Testing
# ==========================================

test: test-unit ## Run the root v2 test suite; use make e2e for release validation

test-unit: ## Run unit tests
	@echo "$(GREEN)Running unit tests...$(NC)"
	$(PNPM) run test:unit

test-integration: ## Run integration tests
	@echo "$(GREEN)Running integration tests...$(NC)"
	$(PNPM) exec tsx scripts/e2e.ts --only integration-core

test-pg: ## Run store-postgres conformance against ephemeral postgres:17
	@set -eu; \
	pg_container=$$(docker run --rm -d -p 127.0.0.1::5432 \
		-e POSTGRES_USER=valet -e POSTGRES_PASSWORD=valet -e POSTGRES_DB=valet_test postgres:17); \
	trap 'docker stop "$$pg_container" >/dev/null 2>&1 || true' EXIT INT TERM; \
	for i in $$(seq 1 30); do \
		docker exec "$$pg_container" pg_isready -U valet >/dev/null 2>&1 && break; \
		sleep 1; \
	done; \
	docker exec "$$pg_container" pg_isready -U valet >/dev/null; \
	pg_port=$$(docker port "$$pg_container" 5432/tcp | cut -d: -f2); \
	export TEST_DATABASE_URL="postgres://valet:valet@127.0.0.1:$$pg_port/valet_test"; \
	status=0; status2=0; \
	$(PNPM) --filter @valet/store-postgres test || status=$$?; \
	$(PNPM) --filter @valet/api test pg-store credential-store || status2=$$?; \
	if [ $$status -ne 0 ]; then exit $$status; fi; \
	exit $$status2

generate-registries: ## Generate auto-discovered plugin registry files
	@pnpm tsx scripts/generate-v2-registry.ts
