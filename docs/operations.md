# Production Operations Runbook

## 1. Daily Operations Commands

```bash
make status         # Inspect nodes, pods, services, ingress, HPA and PVCs
make doctor         # Full cluster diagnostics, disk/memory/GPU & recent warning events
make smoke-test     # Run end-to-end auth, local/cloud inference, streaming & metrics checks
make backup         # Dump and compress PostgreSQL LiteLLM metadata (retains latest 7)
```

## 2. Multi-Tenant Virtual Key Management

Never distribute `LITELLM_MASTER_KEY` to external applications. Issue scoped Virtual Keys instead:

```bash
# Create a tenant key with 30 RPM, 60k TPM, $10 budget, valid for 30 days
bash scripts/manage-keys.sh create \
  --alias app-prod \
  --rpm 30 \
  --tpm 60000 \
  --budget 10 \
  --models ai-default,cloud-default \
  --duration 30d

# List all virtual keys
bash scripts/manage-keys.sh list

# Revoke a compromised key immediately
bash scripts/manage-keys.sh revoke sk-xxxx
```

## 3. Configuring / Updating Cloud Hybrid Routing & Fallback

Add or rotate any OpenAI-compatible external cloud API (OpenAI, DeepSeek, AMD Radeon Cloud, vLLM remote, etc.):

```bash
bash scripts/configure-cloud.sh \
  --base-url "https://api.example.com/v1" \
  --api-key "YOUR_CLOUD_API_KEY" \
  --model "DeepSeek-V4.1-Flash,Qwen3.8-Flash-Next" \
  --enable-fallback true
```

- `ai-default` routes to the local Kubernetes inference pod first and automatically falls back to `cloud-default` on error/timeout.
- Callers can also explicitly target `local-llm`, `cloud-default`, or any registered cloud model ID directly.

## 4. Backup & Disaster Recovery

```bash
# Manual backup (saved to ~/.local/share/ai-platform/backups/ with chmod 600)
bash scripts/backup.sh backup

# Restore from backup archive
bash scripts/backup.sh restore ~/.local/share/ai-platform/backups/litellm-YYYYMMDD-HHMMSS.sql.gz
```

Recommended cron entry for automated daily backups (02:30 UTC):

```cron
30 2 * * * /bin/bash /data/workspace/ai-platform/scripts/backup.sh backup >/dev/null 2>&1
```

## 5. Switching Models on CPU / GPU-Ollama

```bash
# Pull and switch to a different local model cleanly (re-running install.sh is idempotent)
bash scripts/install.sh --mode cpu --model qwen2.5:3b
```

## 6. Troubleshooting

- **LiteLLM stuck in CrashLoopBackOff**: Check `kubectl -n ai-platform logs deploy/litellm --tail=100`. Common cause is PostgreSQL not ready yet or invalid `config.yaml` indentation.
- **Model pull slow or timed out**: Watch `kubectl -n ai-platform logs -f job/ollama-model-loader`. Re-run `kubectl -n ai-platform delete job ollama-model-loader && kubectl apply -f k8s/overlays/cpu/model-loader-job.yaml`.
- **Port 80 conflict on VPS**: Stop host nginx/apache (`systemctl disable --now nginx`) before running `install.sh`, or deploy with `--skip-k3s` on an existing cluster.
