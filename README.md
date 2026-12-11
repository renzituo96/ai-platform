# ai-platform — Enterprise Kubernetes AI Gateway & Inference Platform

[![CI](https://img.shields.io/badge/CI-ShellCheck%20%7C%20Kustomize%20%7C%20Kubeconform-blue)](#ci--质量保障)
[![Kubernetes](https://img.shields.io/badge/Kubernetes-K3s%20%7C%20Any%20K8s-326CE5)](#架构设计)
[![Hardware](https://img.shields.io/badge/Hardware-CPU%20%7C%20NVIDIA%20GPU%20(Ollama%20%2F%20vLLM)-76B900)](#硬件自适应矩阵)
[![License](https://img.shields.io/badge/License-MIT-green)](LICENSE)

一套面向生产环境的 **Kubernetes 企业级 AI 推理与 API 网关运维平台**，主打：
- **一键命令部署**：自动识别宿主机 CPU / NVIDIA GPU / 内存 / 磁盘，在任意标准 Linux VPS（Ubuntu / Debian / Rocky / AlmaLinux）与云沙箱中开箱即用。
- **企业级 AI 网关（LiteLLM Proxy + PostgreSQL + Redis）**：提供标准 OpenAI 兼容 API（含 SSE 流式输出）、Web 管理台 (`/ui`)、多租户 Virtual Key 签发、RPM/TPM 限流、预算配额、缓存与审计。
- **本地私有推理 + 云端混合路由与自动 Fallback**：默认本地 K8s 推理优先，支持无缝挂载任意 OpenAI 兼容外部云模型，本地超时或故障时自动降级到云端保障 SLA。
- **企业级安全与可观测性**：零信任 `NetworkPolicy` 隔离、动态强随机密钥（Git 零硬编码）、HPA/PDB/ResourceQuota、认证抓取的 Prometheus + 预置 Grafana 业务与集群/GPU 监控大盘、可选 `cert-manager` 自动 Let's Encrypt HTTPS。

---

## 架构设计

```mermaid
flowchart TB
    Caller["外部业务系统 / OpenAI SDK / curl"]
    Admin["运维管理员 (浏览器)"]

    subgraph Edge["入口层 (Traefik Ingress + 可选 Let's Encrypt TLS)"]
        Traefik["统一入口: /v1/* | /ui | /grafana"]
    end

    subgraph NS_AI["Namespace: ai-platform (NetworkPolicy 零信任隔离)"]
        LiteLLM["LiteLLM Proxy (HPA + PDB)<br/>OpenAI API / Admin UI / Virtual Keys / 限流 / 混合路由 & Fallback"]
        PG["PostgreSQL 16 (StatefulSet + PVC)"]
        Redis["Redis 7 (分布式限流 & 响应缓存)"]

        subgraph Inference["硬件自适应推理层 (Kustomize Overlays)"]
            CPU["cpu: Ollama CPU + PVC"]
            GPU_O["gpu-ollama: Ollama GPU + NVIDIA Plugin"]
            GPU_V["gpu-vllm: vLLM + HF PVC + DCGM Exporter"]
        end
    end

    Cloud["可选外部云端 OpenAI 兼容模型<br/>(本地故障/超时自动 Fallback 或直接按模型名路由)"]

    subgraph NS_MON["Namespace: monitoring"]
        Prom["Prometheus (Bearer 认证抓取 + SLO 告警规则)"]
        Grafana["Grafana (预置 AI 业务 SLO & K8s/GPU 监控大盘)"]
    end

    Caller --> Traefik --> LiteLLM
    Admin --> Traefik --> Grafana
    LiteLLM --> PG
    LiteLLM --> Redis
    LiteLLM --> Inference
    LiteLLM -.可选混合路由 / Fallback.-> Cloud
    Prom -.Authenticated Scrape.-> LiteLLM
    Grafana --> Prom
```

---

## 开发者一键命令部署

> 要求：任意 Linux VPS（Ubuntu 22.04/24.04、Debian 12/13、Rocky/AlmaLinux 9），CPU 仅需 ≥4 GiB RAM，GPU 节点需已安装宿主机 NVIDIA 驱动（`nvidia-smi` 可用）。

### 1. 全自动识别硬件一键部署（推荐）

```bash
curl -fsSL https://raw.githubusercontent.com/YOUR_GITHUB_USER/ai-platform/main/scripts/install.sh | bash
```

### 2. 常用生产场景示例

```bash
# 场景 A：标准 VPS 绑定公网域名并自动签发 Let's Encrypt HTTPS 证书
curl -fsSL https://raw.githubusercontent.com/YOUR_GITHUB_USER/ai-platform/main/scripts/install.sh | bash -s -- \
  --domain ai.example.com --email ops@example.com

# 场景 B：大显存 NVIDIA GPU VPS 强制使用 vLLM 高并发推理
curl -fsSL https://raw.githubusercontent.com/YOUR_GITHUB_USER/ai-platform/main/scripts/install.sh | bash -s -- \
  --mode gpu-vllm --model Qwen/Qwen2.5-7B-Instruct

# 场景 C：本地推理 + 接入外部云端模型混合路由与自动 Fallback
curl -fsSL https://raw.githubusercontent.com/YOUR_GITHUB_USER/ai-platform/main/scripts/install.sh | bash -s -- \
  --cloud-base-url "https://api.example.com/v1" \
  --cloud-api-key "YOUR_CLOUD_KEY" \
  --cloud-model "Qwen3.8-Flash-Next,DeepSeek-V4.1-Flash" \
  --cloud-fallback true

# 场景 D：已有 Kubernetes 集群（EKS/GKE/ACK/kubeadm）跳过 K3s 安装直接部署
git clone https://github.com/YOUR_GITHUB_USER/ai-platform.git && cd ai-platform
bash scripts/install.sh --skip-k3s --mode cpu
```

部署完成后，系统自动执行全链路验收测试（`smoke-test.sh`），并将随机生成的管理员凭据以 `0600` 权限保存在 `~/.config/ai-platform/credentials.env`。

---

## 硬件自适应矩阵

| 宿主机环境 | 自动选用的 Overlay | 推理引擎 | 默认模型 | 监控模式 (`--profile`) |
| :--- | :--- | :--- | :--- | :--- |
| CPU VPS（≤5 GiB RAM） | `k8s/overlays/cpu` | Ollama CPU | `qwen2.5:0.5b` | `lite`（省内存） |
| CPU VPS（6–14 GiB RAM） | `k8s/overlays/cpu` | Ollama CPU | `qwen2.5:1.5b` | `full`（含 Prometheus + Grafana） |
| CPU VPS（≥16 GiB RAM） | `k8s/overlays/cpu` | Ollama CPU | `qwen2.5:7b` | `full` |
| NVIDIA GPU（VRAM < 16 GiB） | `k8s/overlays/gpu-ollama` | Ollama GPU | `qwen2.5:7b` | `full` |
| NVIDIA GPU（VRAM ≥ 16 GiB） | `k8s/overlays/gpu-vllm` | vLLM OpenAI Server | `Qwen/Qwen2.5-7B-Instruct` | `full`（含 NVIDIA DCGM Exporter） |

---

## 外部 API 调用示例

### 1. 先为外部业务签发带配额的租户 Virtual Key（推荐，勿直接暴露 Master Key）

```bash
bash scripts/manage-keys.sh create \
  --alias customer-prod \
  --rpm 30 \
  --tpm 60000 \
  --budget 20 \
  --duration 30d
```

### 2. 使用 `curl` 调用（支持非流式与 SSE 流式）

```bash
# 调用统一默认路由 ai-default（本地优先；若配置了云端则故障时自动 Fallback）
curl -s https://<YOUR_ENDPOINT>/v1/chat/completions \
  -H "Authorization: Bearer <YOUR_API_KEY>" \
  -H "Content-Type: application/json" \
  -d '{
    "model": "ai-default",
    "messages": [{"role": "user", "content": "用一句话介绍 Kubernetes"}],
    "stream": false
  }'

# 直接指定云端混合路由模型（如 cloud-default）并开启 SSE 流式输出
curl -N https://<YOUR_ENDPOINT>/v1/chat/completions \
  -H "Authorization: Bearer <YOUR_API_KEY>" \
  -H "Content-Type: application/json" \
  -d '{
    "model": "cloud-default",
    "messages": [{"role": "user", "content": "写一个快速排序"}],
    "stream": true
  }'
```

### 3. 使用标准 OpenAI Python SDK 调用

```python
from openai import OpenAI

client = OpenAI(
    base_url="https://<YOUR_ENDPOINT>/v1",
    api_key="<YOUR_API_KEY>",
)

resp = client.chat.completions.create(
    model="ai-default",
    messages=[{"role": "user", "content": "Hello from enterprise K8s AI platform!"}],
)
print(resp.choices[0].message.content)
```

---

## 企业级运维命令速查

| 命令 | 说明 |
| :--- | :--- |
| `make status` | 查看节点、Pod、Service、Ingress、HPA、PVC 状态 |
| `make doctor` | 一键巡检硬件、磁盘、内存、GPU、网络策略与集群告警事件 |
| `make smoke-test` | 10 项全链路端到端自动验收（鉴权/流式/云路由/指标/Grafana） |
| `make backup` | 压缩备份 PostgreSQL 元数据（Virtual Keys / Teams / 用量账单） |
| `make validate` | 本地校验全部 4 套 Kustomize Overlay 渲染无误 |
| `bash scripts/manage-keys.sh` | 租户 Virtual Key 创建、查询、吊销 |
| `bash scripts/configure-cloud.sh` | 热更新外部云端模型与本地→云端 Fallback 策略 |
| `bash scripts/expose-instabox.sh` | Instabox 沙箱一键暴露公网 HTTPS 端点 |
| `make uninstall` / `make purge` | 卸载业务负载 / 彻底清理集群与数据 |

---

## 访问入口

- **OpenAI API Base**：`http(s)://<HOST>/v1`
- **LiteLLM 企业管理台**：`http(s)://<HOST>/ui`（账号 `admin`，密码见 `~/.config/ai-platform/credentials.env`）
- **Grafana 监控大盘**：`http(s)://<HOST>/grafana`（内置 *AI Gateway Business & SLO Overview* 与 *Kubernetes Compute & GPU Telemetry* 两套大盘）

---

## 目录结构

```text
ai-platform/
├── Makefile                    # 标准化运维命令入口
├── docs/
│   ├── architecture.md         # 架构设计与零信任安全模型
│   ├── operations.md           # 生产运维手册（Key/云路由/备份/排障）
│   └── gpu-deployment.md       # NVIDIA GPU VPS (Ollama / vLLM / DCGM) 指南
├── k8s/
│   ├── base/                   # 通用底座 (LiteLLM, PG, Redis, HPA, PDB, NetworkPolicy, RBAC, Ingress)
│   ├── overlays/
│   │   ├── cpu/                # 无卡 CPU VPS 适配 (Ollama CPU)
│   │   ├── gpu-ollama/         # 中小显存 GPU 适配 (Ollama GPU + NVIDIA Device Plugin)
│   │   └── gpu-vllm/           # 高并发 GPU 适配 (vLLM + DCGM Exporter)
│   ├── tls/                    # 可选 cert-manager Let's Encrypt 自动 HTTPS
│   └── monitoring/             # Prometheus (认证抓取 + 告警) + Grafana (预置大盘)
├── scripts/
│   ├── install.sh              # 开发者一键部署主入口 (支持 curl | bash)
│   ├── smoke-test.sh           # 全链路端到端自动化验收
│   ├── manage-keys.sh          # 多租户 Virtual Key 管理 CLI
│   ├── configure-cloud.sh      # 外部云模型与 Fallback 动态配置
│   ├── doctor.sh               # 集群健康诊断
│   ├── backup.sh               # PostgreSQL 备份与恢复
│   ├── expose-instabox.sh      # Instabox 沙箱公网 HTTPS 暴露
│   ├── uninstall.sh            # 一键卸载
│   └── lib/common.sh           # 公共探测与日志函数库
└── .github/workflows/ci.yml    # ShellCheck + Kustomize + Kubeconform + 密钥防泄露 CI
```

---

## 深入文档

- [架构与零信任安全模型](docs/architecture.md)
- [生产运维与排障手册](docs/operations.md)
- [NVIDIA GPU VPS 部署指南](docs/gpu-deployment.md)
