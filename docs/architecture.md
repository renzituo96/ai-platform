# Architecture & Security Design

## 1. High-Level Overview

`ai-platform` is a production-oriented Kubernetes AI inference and API gateway operations platform designed for **universal Linux VPS portability** (CPU-only and NVIDIA GPU servers).

### Control & Data Plane Separation

1. **Ingress Layer (`kube-system` / Traefik)**
   - Exposes a single unified entrypoint on ports `80/443` (or `instabox-port` in sandboxes):
     - `/v1/*` — OpenAI-compatible inference API (Chat Completions, SSE Streaming, Models, Embeddings)
     - `/ui` — LiteLLM Enterprise Admin Dashboard
     - `/grafana` — Grafana Observability Portal
   - Enforces security headers (`X-Content-Type-Options`, `X-Frame-Options`, `Referrer-Policy`) via Traefik `Middleware`.
   - Supports automated Let's Encrypt TLS via `cert-manager` when `--domain` and `--email` are provided.

2. **Enterprise AI Gateway (`ai-platform` / LiteLLM Proxy)**
   - Built on `ghcr.io/berriai/litellm-database` with PostgreSQL 16 (virtual keys, teams, budgets, spend logs, dynamic model catalog) and Redis 7 (distributed RPM/TPM rate limiting, response caching, router cooldown tracking).
   - Configured with `HorizontalPodAutoscaler` (CPU-driven scaling), `PodDisruptionBudget`, and dedicated startup/readiness/liveness probes (`/health/liveliness`, `/health/readiness`).
   - Supports **hybrid routing & automatic failover**: local inference (`ai-default` / `local-llm`) serves traffic first, and can automatically fall back to configured external OpenAI-compatible cloud endpoints (`cloud-default`) if local inference times out or fails.

3. **Hardware-Adaptive Inference Layer (`k8s/overlays/*`)**
   - `cpu`: Ollama CPU with persistent PVC model cache (`ollama-models-pvc`) and memory-tuned default model selection (`qwen2.5:0.5b` / `qwen2.5:1.5b` / `qwen2.5:7b`).
   - `gpu-ollama`: Ollama GPU with NVIDIA `RuntimeClass`, `nvidia-device-plugin` DaemonSet, and `nvidia.com/gpu: 1` scheduling (ideal for 6–16 GiB VRAM GPUs).
   - `gpu-vllm`: vLLM OpenAI-compatible engine with PagedAttention, continuous batching, shared memory (`/dev/shm`), HuggingFace cache PVC, and NVIDIA DCGM Exporter (ideal for ≥16 GiB VRAM GPUs).

4. **Observability Stack (`monitoring`)**
   - Prometheus scrapes LiteLLM `/metrics`, Kubernetes cAdvisor container metrics, vLLM `/metrics`, and NVIDIA DCGM Exporter `:9400/metrics`.
   - Pre-configured alerting rules cover gateway availability, 5xx error rate, P95 latency, memory pressure, and GPU temperature.
   - Grafana loads Prometheus datasource and two dashboards automatically via ConfigMaps.

## 2. Zero-Trust Security Model

| Layer | Control |
| :--- | :--- |
| **Network Isolation** | Kubernetes `NetworkPolicy` restricts PostgreSQL (`5432`), Redis (`6379`), and Inference Engines (`11434`/`8000`) to `ai-platform` gateway pods only. External clients can never bypass LiteLLM authentication. |
| **Authentication** | Every `/v1/*` request requires a valid Bearer API key (Master Key or PostgreSQL-backed Virtual Key with per-key RPM/TPM/budget quotas). |
| **Secrets Hygiene** | Zero secrets are stored in Git. `install.sh` generates cryptographically random secrets at install time into K8s Secrets and saves an operator copy to `~/.config/ai-platform/credentials.env` with `chmod 600`. |
| **Workload Least Privilege** | Workload `ServiceAccount` objects disable API token automounting (`automountServiceAccountToken: false`). Namespace `ResourceQuota` and `LimitRange` guard against noisy-neighbor exhaustion. |
