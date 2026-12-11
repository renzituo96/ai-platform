SHELL := /usr/bin/env bash
.DEFAULT_GOAL := help

MODE ?= auto
PROFILE ?= auto
MODEL ?=
DOMAIN ?=
EMAIL ?=

.PHONY: help deploy deploy-cpu deploy-gpu-ollama deploy-gpu-vllm status smoke-test doctor backup expose-instabox validate uninstall purge

help: ## Show available operations commands
	@awk 'BEGIN {FS = ":.*##"; printf "\nUsage:\n  make \033[36m<target>\033[0m\n\nTargets:\n"} /^[a-zA-Z0-9_-]+:.*?##/ { printf "  \033[36m%-18s\033[0m %s\n", $$1, $$2 }' $(MAKEFILE_LIST)

deploy: ## Auto-detect hardware (CPU/GPU) and deploy full AI platform
	bash scripts/install.sh --mode $(MODE) --profile $(PROFILE) $(if $(MODEL),--model $(MODEL),) $(if $(DOMAIN),--domain $(DOMAIN),) $(if $(EMAIL),--email $(EMAIL),)

deploy-cpu: ## Deploy explicitly in CPU mode (Ollama)
	bash scripts/install.sh --mode cpu --profile $(PROFILE) $(if $(MODEL),--model $(MODEL),)

deploy-gpu-ollama: ## Deploy explicitly in GPU Ollama mode
	bash scripts/install.sh --mode gpu-ollama --profile $(PROFILE) $(if $(MODEL),--model $(MODEL),)

deploy-gpu-vllm: ## Deploy explicitly in GPU vLLM high-throughput mode
	bash scripts/install.sh --mode gpu-vllm --profile $(PROFILE) $(if $(MODEL),--model $(MODEL),)

status: ## Show pods, services, ingress and HPA status
	@export KUBECONFIG=$${KUBECONFIG:-/etc/rancher/k3s/k3s.yaml}; \
	echo "=== Nodes ==="; kubectl get nodes -o wide; \
	echo ""; echo "=== ai-platform ==="; kubectl -n ai-platform get pods,svc,ingress,hpa,pvc; \
	echo ""; echo "=== monitoring ==="; kubectl -n monitoring get pods,svc,ingress 2>/dev/null || echo "monitoring not deployed"

smoke-test: ## Run end-to-end API, auth, streaming and metrics verification
	bash scripts/smoke-test.sh

doctor: ## Run cluster health, security and resource diagnostics
	bash scripts/doctor.sh

backup: ## Backup PostgreSQL LiteLLM metadata (keys, budgets, teams)
	bash scripts/backup.sh backup

expose-instabox: ## Publish Traefik endpoint via instabox-port for external HTTPS access
	bash scripts/expose-instabox.sh

validate: ## Validate Kustomize manifests across all overlays
	@for ov in k8s/overlays/cpu k8s/overlays/gpu-ollama k8s/overlays/gpu-vllm k8s/monitoring; do \
		echo "Validating $$ov ..."; \
		kubectl kustomize "$$ov" >/dev/null; \
	done; \
	echo "All Kustomize overlays rendered cleanly."

uninstall: ## Remove Kubernetes workloads (keep K3s and persistent data)
	bash scripts/uninstall.sh

purge: ## Completely remove workloads, data directories and K3s
	bash scripts/uninstall.sh --purge
