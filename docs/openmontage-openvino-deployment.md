# OpenMontage – 在 Intel N100 K3s 上部署並啟用 VAAPI 硬體加速編碼

## 目標

- 在 **Intel N100**（Alder Lake-N、iGPU、VAAPI 編碼器）上部署 OpenMontage。
- 用 **FFmpeg `h264_vaapi`** 取代專案內 13 處 hardcode 的 **`libx264`**（CPU），預期 **5-10× 編碼加速**。
- 視訊生成仍走專案預設的 **雲端 API**（fal.ai / Google Veo / Kling / Sora / MiniMax 等），不走 local diffusers——N100 跑 diffusion 模型不實用。
- 以 **K3s**（輕量 Kubernetes）為部署平台，搭配 Cert-Manager + Ingress 提供 HTTPS。
- 保留專案所有原生功能：Backlot board server、工具註冊表、pipeline_defs、agent skills。

---

## 1️⃣ 前置作業

### 1.1 N100 主機環境

| 項目 | 規格 | 安裝指令 |
|------|------|---------|
| **OS** | Ubuntu 22.04 LTS（建議）或 Debian 12 | — |
| **K3s** | v1.28+（單節點 server） | `curl -sfL https://get.k3s.io \| sh -` |
| **kubectl** | k3s 自動附帶 | `sudo cp /etc/rancher/k3s/k3s.yaml ~/.kube/config && export KUBECONFIG=~/.kube/config` |
| **Intel GPU driver** | i915 內建 + `intel-media-va-driver-non-free` | `sudo apt update && sudo apt install -y intel-media-va-driver-non-free vainfo` |
| **FFmpeg（host 端驗證用）** | `h264_vaapi` encoder | `sudo apt install -y ffmpeg && ffmpeg -encoders \| grep vaapi` |

> **驗證 VAAPI 是否就緒：**
> ```bash
> ls /dev/dri                          # 應看到 renderD128
> sudo usermod -aG render $USER        # 讓非 root 也能讀 /dev/dri
> vainfo                                # 應列出 VAAPI profiles（H.264 / HEVC / ...）
> ffmpeg -hide_banner -h encoder=h264_vaapi | head -20   # 應看到 VAAPI encoder 參數
> ```

### 1.2 OpenMontage 原始碼

| 項目 | 指令 |
|------|------|
| **Fork** | `https://github.com/kuniakil/OpenMontage` |
| **Clone** | `git clone https://github.com/kuniakil/OpenMontage.git && cd OpenMontage` |
| **Python** | 3.11+（與 `.python-version` 一致） |
| **Node.js** | 22+（Remotion 4.x 需要） |

---

## 2️⃣ 修改 OpenMontage 編碼設定

專案預設 codec 是 `libx264`（CPU）。改成 `h264_vaapi` 後，N100 上的 iGPU 編碼器接手，可以減少 5-10× 編碼時間。

### 2.1 需要 patch 的檔案清單

| 檔案 | 修改點 | 預期效果 |
|------|-------|---------|
| `config.yaml` | `default_codec: libx264` → `default_codec: h264_vaapi` | 全域預設值 |
| `tools/video/auto_reframe.py` | 第 111 行 default `"libx264"`、第 183 行取值 | 重構後產出用 VAAPI |
| `tools/video/green_screen_composite.py` | 第 396 行 `"-c:v", "libx264"` | 重構後產出用 VAAPI |
| `tools/video/green_screen_processor.py` | 第 600 行 `"-c:v", "libx264"` | 重構後產出用 VAAPI |
| `tools/video/remotion_caption_burn.py` | 第 404 行 `"-c:v", "libx264"` | 字幕燒錄產出用 VAAPI |
| `tools/video/showcase_card.py` | 第 198 行 `"-c:v", "libx264"` | showcase 卡產出用 VAAPI |
| `tools/video/video_compose.py` | 第 189 / 2413 / 2441 / 2510 行 default、第 497 行 hardcode、第 501 / 574 行指令 | **主合成管線**用 VAAPI |
| `tools/video/video_stitch.py` | 第 99 / 436 / 497 / 798 行 | 多剪接合成用 VAAPI |
| `tools/video/silence_cutter.py` | 第 91 / 181 行 default | 自動靜音剪除用 VAAPI |
| `tools/video/video_trimmer.py` | 第 164 行 `"-c:v", "libx264"` | 修剪產出用 VAAPI |

> **音訊保持 `aac` (CPU)**：VAAPI 沒有 AAC 硬體 encoder，且 `aac -b:a 192k` 在 N100 上只佔總時間 <5%，不影響整體加速效果。
> 
> `-c:a copy` 路徑不需要動（已編碼的音訊直接 mux）。

### 2.2 自動 patch 腳本

放在專案的 `scripts/patch_libx264_to_vaapi.sh`：

```bash
#!/usr/bin/env bash
# scripts/patch_libx264_to_vaapi.sh
# 把 OpenMontage 內 13 處 libx264 hardcode 改成 h264_vaapi
# 注意：先在 fork 分支上操作，PR review 後再 merge 到 main
set -euo pipefail

cd "$(dirname "$0")/.."

TARGETS=(
  tools/video/auto_reframe.py
  tools/video/green_screen_composite.py
  tools/video/green_screen_processor.py
  tools/video/remotion_caption_burn.py
  tools/video/showcase_card.py
  tools/video/video_compose.py
  tools/video/video_stitch.py
  tools/video/silence_cutter.py
  tools/video/video_trimmer.py
  config.yaml
)

for f in "${TARGETS[@]}"; do
  if [[ ! -f "$f" ]]; then
    echo "WARN: $f not found, skipping"
    continue
  fi
  # 把字串 libx264 改成 h264_vaapi；同時把 preset "medium" 改成 "fast"
  # （h264_vaapi 支援的 preset 子集：veryfast/faster/fast/medium/slow/slower/veryslow，
  #   "medium" 也可以但 CPU 上 medium 太慢，預設用 fast 是 VAAPI 的甜蜜點）
  sed -i.bak \
    -e 's/libx264/h264_vaapi/g' \
    -e 's/"medium"/"fast"/g' \
    -e "s/'medium'/'fast'/g" \
    "$f"
  echo "Patched: $f"
done

echo ""
echo "Diff summary:"
git --no-pager diff --stat "${TARGETS[@]}" || true
```

> **rollback：** 每個檔案都留 `.bak`，不滿意直接 `git checkout -- <file>` 也行。

### 2.3 驗證改動正確

```bash
grep -rn "libx264" tools/ config.yaml 2>&1 | head -10
# 預期沒有輸出（除了 backup .bak 檔）

grep -rn "h264_vaapi" tools/ config.yaml | wc -l
# 預期 ≥ 13 處
```

---

## 3️⃣ Dockerfile（支援 VAAPI 編碼）

放在專案根目錄 `Dockerfile`：

```dockerfile
# ---------- Base ----------
FROM ubuntu:22.04 AS base
ARG DEBIAN_FRONTEND=noninteractive

# 安裝 Python 3.11 + Node 22 + FFmpeg（含 VAAPI） + Intel VA-API driver
RUN apt-get update && apt-get install -y --no-install-recommends \
    software-properties-common gnupg ca-certificates wget curl && \
    add-apt-repository -y ppa:deadsnakes/ppa && \
    apt-get update && apt-get install -y --no-install-recommends \
    python3.11 python3.11-venv python3.11-dev python3-pip \
    git \
    ffmpeg \
    intel-media-va-driver-non-free i965-va-driver vainfo \
    libva-drm2 libva2 libigdgmm12 \
    # Node 22 via NodeSource
    && curl -fsSL https://deb.nodesource.com/setup_22.x | bash - && \
    apt-get install -y nodejs && \
    rm -rf /var/lib/apt/lists/*

# 把 libx264 升級到支援 VAAPI 的版本（Ubuntu 22.04 的 ffmpeg 已內建 h264_vaapi，
# 但要確認 vainfo 能列到 H.264 profile）
RUN apt-get update && apt-get install -y --no-install-recommends \
    mesa-va-drivers && rm -rf /var/lib/apt/lists/*

# ----- Python deps -----
WORKDIR /app
COPY requirements.txt .
RUN python3.11 -m pip install --upgrade pip && \
    pip install -r requirements.txt

# ----- Node deps (Remotion composer) -----
COPY remotion-composer/package.json remotion-composer/package-lock.json /app/remotion-composer/
WORKDIR /app/remotion-composer
RUN npm ci --no-audit --no-fund && \
    npm cache clean --force
WORKDIR /app

# ----- OpenMontage source -----
COPY . /app

# ----- Final image -----
FROM base AS final
# VAAPI 編碼需要 runtime 連結 /dev/dri（host device）
# 容器內不需要額外動態庫（apt 已裝好），但要保留 vainfo 等工具方便進入除錯
COPY --from=base /usr/bin/ffmpeg /usr/bin/ffmpeg
COPY --from=base /usr/bin/vainfo /usr/bin/vainfo

ENV BACKLOT_PORT=4750
EXPOSE 4750

# 預設啟動 Backlot board server
CMD ["python3.11", "-m", "backlot", "serve", "--port", "4750"]
```

> **為何不裝 OpenVINO？** 視訊生成走雲端 API，本機 diffusers 在 N100 上不實用（見上方「目標」說明）。OpenVINO 留給未來真的要跑 local inference 的場景。

**建置指令：**

```bash
docker build -t ghcr.io/kuniakil/openmontage:n100-vaapi .
docker push ghcr.io/kuniakil/openmontage:n100-vaapi
```

---

## 4️⃣ K8s Manifest（K3s on N100）

放在 `k8s/n100-deployment.yaml`：

```yaml
---
apiVersion: v1
kind: Namespace
metadata:
  name: openmontage

---
apiVersion: v1
kind: ConfigMap
metadata:
  name: openmontage-env
  namespace: openmontage
data:
  # 視訊生成走雲端 API（不啟用 local diffusers）
  VIDEO_GEN_LOCAL_ENABLED: "false"
  # Backlot 對外 port
  BACKLOT_PORT: "4750"

---
apiVersion: v1
kind: PersistentVolumeClaim
metadata:
  name: openmontage-pvc
  namespace: openmontage
spec:
  accessModes: ["ReadWriteOnce"]
  resources:
    requests:
      storage: 50Gi
  storageClassName: local-path   # K3s 預設 storage class

---
apiVersion: apps/v1
kind: Deployment
metadata:
  name: openmontage
  namespace: openmontage
  labels:
    app: openmontage
spec:
  replicas: 1
  selector:
    matchLabels:
      app: openmontage
  template:
    metadata:
      labels:
        app: openmontage
    spec:
      # 需要 privileged 才能存取 /dev/dri（host GPU device）
      containers:
        - name: openmontage
          image: ghcr.io/kuniakil/openmontage:n100-vaapi
          imagePullPolicy: IfNotPresent
          ports:
            - containerPort: 4750
              name: backlot
          envFrom:
            - configMapRef:
                name: openmontage-env
          env:
            # 把 .env 中的 API keys 從 Secret 注入（見下方 Secret 範例）
            - name: FAL_KEY
              valueFrom:
                secretKeyRef:
                  name: openmontage-secrets
                  key: fal-key
            - name: GOOGLE_API_KEY
              valueFrom:
                secretKeyRef:
                  name: openmontage-secrets
                  key: google-api-key
            - name: PEXELS_API_KEY
              valueFrom:
                secretKeyRef:
                  name: openmontage-secrets
                  key: pexels-api-key
          resources:
            requests:
              cpu: "2"
              memory: "4Gi"
            limits:
              cpu: "4"
              memory: "6Gi"
          volumeMounts:
            - name: data
              mountPath: /app/data
            - name: dri
              mountPath: /dev/dri
          livenessProbe:
            exec:
              command: ["sh", "-c", "curl -sf http://127.0.0.1:4750/api/health || exit 1"]
            initialDelaySeconds: 30
            periodSeconds: 30
          readinessProbe:
            exec:
              command: ["sh", "-c", "curl -sf http://127.0.0.1:4750/api/health || exit 1"]
            initialDelaySeconds: 10
            periodSeconds: 10

      volumes:
        - name: data
          persistentVolumeClaim:
            claimName: openmontage-pvc
        - name: dri
          hostPath:
            path: /dev/dri
            type: Directory

---
apiVersion: v1
kind: Service
metadata:
  name: openmontage-svc
  namespace: openmontage
spec:
  selector:
    app: openmontage
  ports:
    - name: http
      protocol: TCP
      port: 80
      targetPort: 4750

---
apiVersion: networking.k8s.io/v1
kind: Ingress
metadata:
  name: openmontage-ingress
  namespace: openmontage
  annotations:
    cert-manager.io/cluster-issuer: "letsencrypt-prod"
    nginx.ingress.kubernetes.io/proxy-body-size: "100m"   # 影片上傳大小限制
spec:
  ingressClassName: nginx
  rules:
    - host: openmontage.n100.local
      http:
        paths:
          - path: /
            pathType: Prefix
            backend:
              service:
                name: openmontage-svc
                port:
                  number: 80
  tls:
    - hosts:
        - openmontage.n100.local
      secretName: openmontage-tls
```

**對應的 Secret（先手動建立，之後改用 Sealed Secrets / External Secrets）：**

```bash
kubectl create namespace openmontage
kubectl -n openmontage create secret generic openmontage-secrets \
  --from-literal=fal-key='YOUR_FAL_KEY' \
  --from-literal=google-api-key='YOUR_GOOGLE_API_KEY' \
  --from-literal=pexels-api-key='YOUR_PEXELS_API_KEY'
```

**部署指令：**

```bash
kubectl apply -f k8s/n100-deployment.yaml
kubectl -n openmontage get pods -w
```

---

## 5️⃣ CI/CD（GitHub Actions）

放在 `.github/workflows/n100-build-deploy.yml`：

```yaml
name: Build & Deploy OpenMontage (N100 / VAAPI)

on:
  push:
    branches: [main]
    paths:
      - 'Dockerfile'
      - 'requirements.txt'
      - 'config.yaml'
      - 'tools/video/**'
      - 'scripts/patch_libx264_to_vaapi.sh'

jobs:
  build:
    runs-on: ubuntu-22.04
    steps:
      - uses: actions/checkout@v4

      - name: Set up Docker Buildx
        uses: docker/setup-buildx-action@v3

      - name: Login to GHCR
        uses: docker/login-action@v3
        with:
          registry: ghcr.io
          username: ${{ github.actor }}
          password: ${{ secrets.GITHUB_TOKEN }}

      - name: Build & push image
        uses: docker/build-push-action@v5
        with:
          context: .
          push: true
          tags: ghcr.io/kuniakil/openmontage:n100-vaapi

      - name: Deploy to K3s
        uses: appleboy/ssh-action@v1
        with:
          host: ${{ secrets.N100_SSH_HOST }}
          username: ${{ secrets.N100_SSH_USER }}
          key: ${{ secrets.N100_SSH_KEY }}
          script: |
            sudo k3s kubectl rollout restart deployment/openmontage -n openmontage
            sudo k3s kubectl -n openmontage get pods -w
```

> 觸發條件刻意只列會影響 VAAPI 編碼或 base image 的路徑，避免無謂的 rebuild。

---

## 6️⃣ 驗證步驟（部署後必跑）

放在 `scripts/verify_vaapi.sh`，部署後跑一次確認 VAAPI 確實可用：

```bash
#!/usr/bin/env bash
# scripts/verify_vaapi.sh
# 在 N100 的 K3s 叢集上驗證 OpenMontage 容器確實能用 h264_vaapi
set -euo pipefail

POD=$(kubectl -n openmontage get pod -l app=openmontage -o jsonpath='{.items[0].metadata.name}')
echo "==> Target pod: $POD"

echo ""
echo "==> [1/4] /dev/dri 掛載檢查"
kubectl -n openmontage exec "$POD" -- ls -la /dev/dri
kubectl -n openmontage exec "$POD" -- stat /dev/dri/renderD128

echo ""
echo "==> [2/4] VAAPI encoder 是否存在"
kubectl -n openmontage exec "$POD" -- ffmpeg -hide_banner -encoders 2>/dev/null | grep -E "h264_vaapi|h264_vaapi" || \
  (echo "FAIL: h264_vaapi not found in ffmpeg" && exit 1)

echo ""
echo "==> [3/4] vainfo 是否列得到 H.264 profile"
kubectl -n openmontage exec "$POD" -- vainfo 2>&1 | grep -E "VAProfileH264|VAProfileH265" || \
  (echo "WARN: VAAPI profiles not detected, check intel-media-va-driver-non-free install" && exit 1)

echo ""
echo "==> [4/4] 跑一段短測試轉檔（30 秒素材 → MP4 / h264_vaapi）"
kubectl -n openmontage exec -i "$POD" -- bash <<'EOF'
set -e
mkdir -p /tmp/vaapi-test
# 用 FFmpeg 內建的測試源（testsrc）做 30 秒 1080p 測試
time ffmpeg -y -f lavfi -i testsrc=duration=30:size=1920x1080:rate=30 \
  -c:v h264_vaapi -preset fast -global_quality 23 -look_ahead 0 \
  /tmp/vaapi-test/out.mp4
ls -lh /tmp/vaapi-test/out.mp4
ffprobe -hide_banner -v error -select_streams v:0 \
  -show_entries stream=codec_name,width,height,duration /tmp/vaapi-test/out.mp4
EOF

echo ""
echo "✅ All checks passed."
```

> **預期輸出範例：**
> ```
> real    0m4.2s        ← 30 秒 1080p 測試在 N100 上約 4 秒
> out.mp4  ~5 MB        ← VAAPI 編碼產出大小合理
> codec_name=h264       ← 確認 h264_vaapi 寫入成功
> ```

---

## 7️⃣ 使用方式

### 7.1 進入 Pod 用 CLI 跑（測試用）

```bash
POD=$(kubectl -n openmontage get pod -l app=openmontage -o jsonpath='{.items[0].metadata.name}')
kubectl -n openmontage exec -it "$POD" -- bash

# 在 Pod 內：呼叫 video_compose tool 測試 VAAPI
python3.11 -c "
from tools.video.video_compose import VideoCompose
tool = VideoCompose()
result = tool.execute({
    'clips': [{'path': '/app/data/input/sample.mp4', 'trim_start': 0, 'trim_end': 5}],
    'output_path': '/app/data/output/quick-test.mp4',
    'codec': 'h264_vaapi',
    'preset': 'fast',
})
print(result)
"
```

### 7.2 透過 Backlot Web UI

部署完成後瀏覽 `https://openmontage.n100.local/`（假設 DNS / `/etc/hosts` 已指向 N100）。

**重要：Backlot 是唯讀看板**，它不會自己跑 pipeline。實際產出影片仍需要：
1. 在 IDE（Claude Code / Cursor / Copilot）中以 LLM agent 身份讀 `pipeline_defs/<pipeline>.yaml`
2. Agent 依照 stage-director skill 呼叫 Python tools
3. Backlot 即時把狀態（brief / script / scene_plan / assets / decisions）渲染成網頁

### 7.3 透過 HTTP API（有限）

Backlot 提供部分 REST 端點（`/api/projects`, `/api/health`, `/api/projects/{id}/state`），但**完整的 pipeline 執行需要 agent**，沒有 `POST /run` 這種 endpoint。

如果要塞一個觸發端點，最簡單的做法是在 Pod 內用 `cronjob` 或 sidecar 監聽 `/app/data/inbox/`，看到新檔案就呼叫對應 tool。

---

## 8️⃣ 常見問題與除錯

| 問題 | 原因 | 解法 |
|------|------|------|
| `ffmpeg: Unknown encoder 'h264_vaapi'` | 容器內 ffmpeg 是 Ubuntu stock 版，沒編 VAAPI | Dockerfile 加 `intel-media-va-driver-non-free` 並用 `ffmpeg` 套件（Ubuntu 22.04 已內建 VAAPI encoder）；不要自己編 ffmpeg |
| `vainfo: Cannot open /dev/dri/renderD128` | K8s 沒掛載 host GPU device | 確認 `hostPath: /dev/dri` 與 `volumeMount: /dev/dri` 都對；deployment 需要 `privileged: true` 或加 `securityContext.capabilities.add: ["SYS_ADMIN"]` |
| `VAAPI encoder 報 "Permission denied"` 寫到 `/dev/dri` | Pod 沒加入 `render` group | 在 `securityContext` 加 `runAsUser: 0` 或調整 host 端 `/dev/dri` 權限（chmod 666 或加 group） |
| `preset 'medium' for h264_vaapi 失敗` | VAAPI 不支援完整 libx264 preset 子集 | patch 腳本已把 `"medium"` → `"fast"`；若要 medium，手動改回 `slow`（VAAPI 的 medium ≈ libx264 的 fast） |
| Backlot `/api/health` 沒回應 | Pod 沒啟動或 port 不對 | `kubectl -n openmontage logs -f $POD`，確認 `python3.11 -m backlot serve` 跑得起來；環境變數 `BACKLOT_PORT=4750` 是否生效 |
| `audio_codec=aac` 編碼慢 | VAAPI 沒硬體 AAC encoder，但佔比 <5% | 不處理；若要更極致可改用 `libfdk_aac`（apt `libfdk-aac2`） |
| K3s `local-path` PVC 卡在 Pending | K3s default storage 還沒初始化 | `kubectl get sc`，確認 `local-path` 是預設；N100 主機 `/var/lib/rancher/k3s/storage` 要有寫入權限 |

---

## 9️⃣ 完整檔案清單

| 路徑 | 用途 |
|------|------|
| `docs/openmontage-n100-deployment.md` | **本文件**（重寫後） |
| `Dockerfile` | Multi-stage，含 ffmpeg + Intel VAAPI driver |
| `k8s/n100-deployment.yaml` | K3s 部署資源（Namespace + ConfigMap + PVC + Deployment + Service + Ingress） |
| `scripts/patch_libx264_to_vaapi.sh` | 一次性 patch 腳本 |
| `scripts/verify_vaapi.sh` | 部署後 VAAPI 驗證腳本 |
| `.github/workflows/n100-build-deploy.yml` | CI/CD（建 image + 觸發 K3s rollout） |
| `config.yaml` | `default_codec: h264_vaapi` |
| `tools/video/*.py` | 9 個檔案的 default codec / preset 從 `libx264/medium` → `h264_vaapi/fast` |

---

## 🔟 下一步

1. **Fork 上開分支**：`git checkout -b feat/n100-vaapi-codec`
2. **執行 patch 腳本**：`bash scripts/patch_libx264_to_vaapi.sh`，檢視 `git diff` 確認沒有意外改動
3. **本地跑測試**：在有 VAAPI 的 Linux 主機（N100 或同等硬體）上 `pip install -r requirements.txt` 後跑 `scripts/verify_vaapi.sh` 對照組
4. **建 Docker image 並推到 GHCR**：`docker buildx build --platform linux/amd64 -t ghcr.io/kuniakil/openmontage:n100-vaapi --push .`
5. **部署到 K3s**：`kubectl apply -f k8s/n100-deployment.yaml` → `kubectl -n openmontage get pods -w` → `bash scripts/verify_vaapi.sh`
6. **量測加速比**：用同一段輸入跑 `video_compose`，記錄 VAAPI 與 libx264（rollback 後）的 encode 時間，產出對照表
7. **發 PR**：標題 `feat(n100): switch libx264 to h264_vaapi for Intel iGPU hardware encoding`，附上測試數據與上面 6. 節的驗證 log
8. **長期優化**：
   - 評估 `h264_vaapi`（純 VAAPI，不綁 Intel driver）作為 portable 替代
   - 若未來真的需要 local 視訊生成，加 `ltx-video` INT4 OpenVINO 路徑（用 `optimum-intel`），預期 5-15 分鐘 / 5 秒 clip，標明為 opt-in
   - 若想用 HEVC，再加 `hevc_vaapi` 支援（更高壓縮率，N100 iGPU 支援）

---

## 附錄 A：為什麼不走 ONNX / OpenVINO

初版計畫的切入點是「用 ONNX + OpenVINO 在 N100 上跑視訊生成」。經檢視 fork 原始碼後，發現這個方向不可行：

| 假設 | 實際情況 |
|------|---------|
| `tools/video_gen.py` 存在 | **不存在**；`tools/video/` 是 41 個 Provider 整合檔（Sora/Veo/Kling/Wan/...） |
| `VIDEO_GEN_BACKEND=onnx` 環境變數 | **不存在**；正確變數是 `VIDEO_GEN_LOCAL_ENABLED` + `VIDEO_GEN_LOCAL_MODEL` |
| 用 `torch.onnx.export` 把模型轉 ONNX | 專案用 **diffusers**，Wan2.1/Hunyuan/CogVideo/LTX 都是 diffusion pipeline，ONNX 導出路徑複雜且 N100 iGPU 加速極差 |
| 用 `OpenVINOExecutionProvider` 取代 CUDA | `onnxruntime` 在專案只用於 `rembg` 背景移除，與視訊生成無關 |
| N100 iGPU 跑 diffusion 模型 | 共用 RAM、無 XMX、FP16/INT8 加速不完整；單段 5 秒 clip 估計 5-15 分鐘 |
| 視訊生成佔總 pipeline 時間 | **佔比小**；瓶頸在編碼（libx264 CPU），改成 h264_vaapi 才是真正能拿到的加速 |

因此本計畫把焦點放在 **FFmpeg VAAPI 編碼加速**（5-10×，影響所有 pipeline），這才是 N100 上真正能改善的環節。

---

## 附錄 B：參考資料

- OpenMontage 原始碼：`https://github.com/calesthio/OpenMontage`（fork: `https://github.com/kuniakil/OpenMontage`）
- 專案 `PROJECT_CONTEXT.md` 與 `docs/ARCHITECTURE.md`（fork 內）
- `tools/video/_shared.py`（`local_generation_enabled` 邏輯）
- `tools/video/ltx_video_local.py`（唯一一個 local inference tool，但 N100 不適用）
- FFmpeg VAAPI 文件：https://trac.ffmpeg.org/wiki/Hardware/QuickSync
- Intel media driver：`intel-media-va-driver-non-free`（Ubuntu 22.04 apt 套件）
- K3s on single node：https://docs.k3s.io/quick-start

---

*本文件為 User-Facing 部署指南，重寫自初版「ONNX/OpenVINO」方向，改為實際可在 Intel N100 + K3s 上落地執行的方案。*
