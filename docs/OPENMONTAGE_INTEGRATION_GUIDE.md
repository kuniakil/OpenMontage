# OpenMontage Integration Guide for External AI Agents (K8s & REST API)

本文件專為部署於 Kubernetes 或隔離容器環境內、無法直接執行本機 CLI 的 **AI Agents（例如 OpenClaw, Hermes Agent 等）** 提供整合指引。說明如何透過 REST API 與介面結構操控 OpenMontage 影音生成系統。

---

## 📌 系統架構概觀

在 OpenMontage 集中式架構中：
* **OpenMontage Server (Pod)**：執行在 Kubernetes 叢集中，提供 REST API 介面、音視訊處理工具庫（FFmpeg + Intel VA-API 硬體加速）、音訊混音器與 Backlot Web 視訊看板。
* **外部 AI Agent (Pod)**：作為 **AI 導演 / 節目總監 (Executive Producer)**，透過 HTTP REST API 發送命令、查詢階段狀態、取得生成媒體與提交審核 decision。

```
+--------------------------+               +---------------------------------------+
|  External AI Agent Pod   |               |          OpenMontage Pod              |
|  (OpenClaw / Hermes)     |  HTTP REST    |  (https://openmontage.3pm.lol)        |
|                          | ------------> |                                       |
|  - Generates Prompts     |               |  - REST API Endpoints                 |
|  - Triggers Pipelines    | <-----------  |  - Backlot Board & SSE Feed           |
|  - Manages Approvals     |   SSE Event   |  - FFmpeg + Intel VA-API Hardware Enc  |
+--------------------------+               +---------------------------------------+
```

---

## 🌐 一、REST API 使用手冊 (External Agent 首選)

基底 URL: `https://openmontage.3pm.lol` (或 K8s 內部 Service URL `http://openmontage.openmontage.svc.cluster.local:4750`)

### 1. 查詢系統健康與狀態 (Health Check)
* **Endpoint**: `GET /api/health`
* **說明**: 確認 OpenMontage 服務是否正常運作。
* **範例回應**:
  ```json
  {
    "ok": true,
    "app": "backlot"
  }
  ```

### 2. 獲取所有專案列表 (List Projects)
* **Endpoint**: `GET /api/projects`
* **說明**: 列出所有當前進行中或已完成的專案與狀態。
* **cURL 範例**:
  ```bash
  curl -sf https://openmontage.3pm.lol/api/projects
  ```
* **範例回應**:
  ```json
  [
    {
      "project_id": "snikers_ad",
      "title": "SNICKERS 10s Commercial",
      "pipeline_type": "cinematic",
      "has_pipeline_state": true,
      "live": false,
      "active_stage": null,
      "awaiting_human": false,
      "completed_count": 1,
      "render_count": 1
    }
  ]
  ```

### 3. 讀取特定專案看板狀態 (Get Board State)
* **Endpoint**: `GET /api/project/{project_id}/state`
* **說明**: 取得專案的詳細狀態（包括 Stages 執行進度、Artifacts 工件內容、Media 媒體檔與 Storyboard 分鏡表）。
* **cURL 範例**:
  ```bash
  curl -sf https://openmontage.3pm.lol/api/project/snikers_ad/state
  ```
* **範例回應 (部分)**:
  ```json
  {
    "project_id": "snikers_ad",
    "title": "SNICKERS 10s Commercial",
    "pipeline": { "pipeline_type": "cinematic" },
    "stages": [
      { "name": "research", "status": "completed" },
      { "name": "compose", "status": "completed" }
    ],
    "media": {
      "renders": [
        { "path": "exports/snikers_ad_final.mp4", "size": 626025, "at_root": true }
      ]
    }
  }
  ```

### 4. 訂閱實時變更事件 (SSE Real-time Event Stream)
* **Endpoint**: `GET /api/project/{project_id}/events` 或 `GET /api/library/events`
* **Header**: `Accept: text/event-stream`
* **說明**: Agent 可透過 Server-Sent Events (SSE) 持續監聽專案狀態變更，無需輪詢 (Polling)。
* **cURL 範例**:
  ```bash
  curl -N https://openmontage.3pm.lol/api/project/snikers_ad/events
  ```

### 5. 擷取生成媒體與縮圖 (Get Media & Thumbnails)
* **影片/音訊播放**: `GET /media/{project_id}/{file_path}`
  * 支援 HTTP Range Requests (串流播放)。
  * 範例: `https://openmontage.3pm.lol/media/snikers_ad/exports/snikers_ad_final.mp4`
* **影格縮圖**: `GET /thumb/{project_id}/{file_path}?w=640`
  * 自動將影片擷取海報 Frame 圖片或調整圖片大小。

---

## 💻 二、CLI 使用手冊 (適用於 Pod 內部或容器終端)

若 Agent 具備 Execute Permission 可在 Pod 內部執行命令，可直接使用 Python SDK 與 CLI。

### 1. 啟動與管理 Backlot Server
```bash
# 在 0.0.0.0 啟動 Backlot 看板與 API Server
python3 -m backlot --host 0.0.0.0 --port 4750
```

### 2. 呼叫 Python Tool API 處理影音

#### 🎬 A. 音訊混音 (`AudioMixer`)
```python
from tools.audio.audio_mixer import AudioMixer

am = AudioMixer()
result = am.execute({
    "operation": "mix",
    "tracks": [
        {
            "path": "/app/data/input/bgm.mp3",
            "role": "music",
            "volume": 0.8,
            "start_seconds": 0
        }
    ],
    "output_path": "/app/data/output/mixed_audio.mp3"
})
```

#### 🎬 B. 視訊拼接與硬體加速編碼 (`VideoStitch`)
```python
from tools.video.video_stitch import VideoStitch

vs = VideoStitch()
result = vs.execute({
    "operation": "stitch",
    "clips": [
        "/app/data/input/clip1.mp4",
        "/app/data/input/clip2.mp4"
    ],
    "output_path": "/app/data/output/final_video.mp4",
    "codec": "h264_vaapi" # Intel N100 GPU 硬體加速
})
```

#### 🎬 C. 使用 HyperFrames CLI 進行 HTML/GSAP 動態渲染
```bash
npx hyperframes render /app/projects/snikers_ad/index.html \
  --output /app/projects/snikers_ad/exports/output.mp4 \
  --codec h264_vaapi
```

---

## 📁 三、Kubernetes Shared Volume 資料互動規範

對於部署在不同 Pod 的 Agent，可透過 **K3s Shared Volume (hostPath / PVC)** 進行實體檔案交換：

1. **素材輸入目錄 (Input)**:
   * 宿主路徑: `/Users/mlee/openmontage-data/input/`
   * Pod 內部路徑: `/app/data/input/`
   * 外部 Agent 可將原始影片/音樂檔寫入此目錄。
2. **成果輸出目錄 (Output)**:
   * 宿主路徑: `/Users/mlee/openmontage-data/output/`
   * Pod 內部路徑: `/app/data/output/`
   * OpenMontage 渲染完成的成品影片會發布於此目錄。

---

## 🤖 四、Agent 整合工作流程範例 (OpenClaw / Hermes)

1. **Step 1**: Agent 接收使用者 prompt (例如：「做一段 10 秒影片」)。
2. **Step 2**: Agent 將所需 raw 影片/音樂存入 `/app/data/input/`。
3. **Step 3**: Agent 透過 REST API / Python Tool 觸發渲染管道。
4. **Step 4**: Agent 監聽 `GET /api/project/{id}/events` 取得渲染完成訊號。
5. **Step 5**: Agent 將產出影片 URL (`https://openmontage.3pm.lol/media/...`) 回覆給使用者。
