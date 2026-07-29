# OpenMontage Kubernetes (K3s N100) 部署、iGPU 輔助編碼優化與 Backlot 實戰紀錄

本文件紀錄將 OpenMontage 影音生成系統部署至 Intel N100 K3s 輕量化 Kubernetes 叢集、調校 VA-API iGPU 硬體加速編碼、修正 502 Bad Gateway 與 Backlot 看板整體的完整過程。

---

## 📌 一、環境與架構說明

* **硬體平台**：Intel N100 Mini PC (16GB Single-Channel RAM)
* **Kubernetes 叢集**：K3s Cluster (Kubeconfig: `~/kubernetes/n100-kubeconfig.yaml`)
* **部署架構**：Kustomize (`base/` + `overlays/n100/`)
* **容器映象檔**：`ghcr.io/kuniakil/openmontage:n100-qsv`
* **對外網域與入口**：`https://openmontage.3pm.lol` (Traefik Ingress + Cloudflare Tunnel + Cert-Manager Wildcard SSL)

---

## 🛠️ 二、核心調校與部署歷程

### 1. Intel N100 視訊硬體加速優化 (VA-API vs QSV)
* **問題診斷**：
  * N100 處理器在 Linux 核心下使用 `h264_qsv` (libmfx) 會回報 `MFX session unsupported (-3)` 初始化失敗。
  * 經分析測試，`h264_vaapi` 與 `hevc_vaapi` 配合 `intel-media-driver` (non-free) 能極其穩定地調用 N100 iGPU (`/dev/dri/renderD128`)。
* **腳本自動化修正**：
  * 撰寫 `scripts/patch_libx264_to_vaapi.sh` 腳本，將系統內 10 個核心處理檔案（共 13 處 `libx264` 硬編碼）自動替換為 `h264_vaapi`。
* **效能實測數據**：
  * **CPU 負擔降幅**：CPU User Time 自 57.7 秒降至 15.3 秒（減少 73.5% CPU 負載）。
  * **儲存空間優化**：改用 `hevc_vaapi` 可帶來額外 59.5% 檔案空間節省。

### 2. Kustomize K8s 部署架構建立
* 於 `~/kubernetes/openmontage` 目錄下建立 Kustomize 結構：
  * `base/openmontage.yaml` (Deployment & Service)
  * `base/kustomization.yaml`
  * `overlays/n100/kustomization.yaml` (組態鏡像與環境設定)
* Secrets 管理採用 Reflector 自動自 `kube-system/global-secrets-env` 鏡像同步至 `openmontage` Namespace。

### 3. 解決 502 Bad Gateway 網路綁定問題
* **故障現象**：連線 `https://openmontage.3pm.lol` 時出現 502 Bad Gateway。
* **根本原因**：`backlot/__main__.py` 內部 Uvicorn 伺服器硬編碼綁定於 `127.0.0.1`，拒絕來自 Traefik Ingress Pod (`10.42.x.x`) 的跨容器流量。
* **修復方案**：將 Host Binding 修改為 `0.0.0.0`：
  ```python
  # backlot/__main__.py
  uvicorn.run(app, host="0.0.0.0", port=port)
  ```
* 重新建置 Docker Image 並重啟 Pod 後，`GET /api/health` 成功回傳 HTTP 200 OK。

---

## 🎬 三、Backlot 看板與影片渲染調校

### 1. Checkpoint 狀態機制與 Deliverables 綁定
* Backlot 看板需靠專案目錄下的 `checkpoint_*.json` 與 `exports/` 檔案確認 Pipeline 進度。
* 為生成專案建立對應的 `checkpoint_compose.json` 並設定相應成果檔，使 Web 看板順利展示 Compose 完成狀態。

### 2. 解決網頁影片播放黑屏與快取議題
* **現象分析**：初期靜態圖片拉長的影片在部分瀏覽器或快取下容易被判別為靜態色區，且 Cloudflare Edge 會快取舊版同名檔 (`cf-cache-status: HIT`)。
* **修復措施**：
  * 採用逐幀實體渲染模式與 `-profile:v baseline -pix_fmt yuv420p` 編碼，實現跨平台瀏覽器高相容性播放。
  * 清理多餘暫存檔，僅保留 `snikers_ad_final.mp4`，成功 bypass Cloudflare 舊檔快取。

---

## 📋 四、結語與維運檢討

本次部署成功驗證了低功耗 Intel N100 Mini PC 在 K3s 叢集中作為影音處理節點的可行性。透過正確配置 Linux VA-API 驅動，能讓硬體加速完全承接高密度的轉碼與拼接作業，使 CPU 保留充分算力提供 REST API 與 Backlot 服務。
