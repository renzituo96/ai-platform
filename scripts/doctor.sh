#!/usr/bin/env bash
# Cluster, hardware, security & workload health diagnostics for ai-platform

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=lib/common.sh
source "${SCRIPT_DIR}/lib/common.sh"

log_step "Host & Hardware Summary"
echo "Host:   $(hostname) | Kernel: $(uname -r)"
echo "CPU:    $(detect_cpu_cores) cores | Memory: $(detect_total_mem_mb) MiB"
echo "GPU:    $(detect_gpu_info)"
echo "Disk /: $(detect_avail_disk_gb /) GiB free"
if mountpoint -q /data 2>/dev/null; then
  echo "Disk /data: $(detect_avail_disk_gb /data) GiB free"
fi

ensure_kubeconfig || { log_err "KUBECONFIG not found."; exit 1; }

log_step "Kubernetes Nodes"
kubectl get nodes -o wide

log_step "Namespace: ai-platform"
kubectl -n ai-platform get pods,svc,ingress,hpa,pdb,pvc,networkpolicy

log_step "Inference Configuration"
kubectl -n ai-platform get cm inference-config -o yaml 2>/dev/null | grep -E "INFERENCE_MODE|DEFAULT_MODEL" || true

if kubectl get ns monitoring >/dev/null 2>&1; then
  log_step "Namespace: monitoring"
  kubectl -n monitoring get pods,svc,ingress,pvc
fi

log_step "Resource Usage (kubectl top)"
kubectl top nodes 2>/dev/null || log_warn "metrics-server data not yet available"
kubectl -n ai-platform top pods 2>/dev/null || true

log_step "Recent Warning Events (last 15)"
kubectl get events -A --field-selector type=Warning --sort-by='.lastTimestamp' 2>/dev/null | tail -n 15 || true
