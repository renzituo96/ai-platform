# NVIDIA GPU VPS Deployment Guide

`ai-platform` automatically detects NVIDIA GPUs via `nvidia-smi` and chooses the optimal inference backend based on available VRAM:

| GPU VRAM | Auto-Selected Mode | Inference Engine | Default Model | Monitoring |
| :--- | :--- | :--- | :--- | :--- |
| **6 – 14 GiB** (e.g. T4 16G shared, RTX 3060/4060/4070) | `gpu-ollama` | Ollama GPU (`RuntimeClass: nvidia`) | `qwen2.5:7b` | LiteLLM + K8s |
| **≥ 15 GiB** (e.g. T4, L4, A10G, RTX 4090, A100) | `gpu-vllm` | vLLM OpenAI Server (PagedAttention) | `Qwen/Qwen2.5-7B-Instruct` | LiteLLM + K8s + **NVIDIA DCGM Exporter** |

## Prerequisites on a Fresh GPU VPS

1. Ensure the host NVIDIA driver is installed and `nvidia-smi` outputs your GPU(s):
   ```bash
   nvidia-smi
   ```
2. Run the one-command installer — it will automatically:
   - Install `nvidia-container-toolkit` (Ubuntu/Debian/Rocky/AlmaLinux)
   - Configure K3s containerd to register the `nvidia` runtime handler
   - Deploy `RuntimeClass/nvidia` and `nvidia-device-plugin-daemonset`
   - Deploy the selected GPU inference engine (`ollama` or `vllm`) + DCGM Exporter (`gpu-vllm`)

## Explicit Mode Override Examples

```bash
# Force Ollama GPU with a custom 14B quantized model
bash scripts/install.sh --mode gpu-ollama --model qwen2.5:14b

# Force vLLM with a gated HuggingFace model
kubectl -n ai-platform create secret generic cloud-provider-secrets \
  --from-literal=HUGGING_FACE_HUB_TOKEN="hf_xxx" --dry-run=client -o yaml | kubectl apply -f -
bash scripts/install.sh --mode gpu-vllm --model meta-llama/Llama-3.1-8B-Instruct
```

## Verifying GPU Scheduling in Kubernetes

```bash
kubectl describe node | grep -A 5 "Allocatable:"   # Should show nvidia.com/gpu: 1
kubectl -n ai-platform exec deploy/ollama -- nvidia-smi   # (or deploy/vllm)
```
