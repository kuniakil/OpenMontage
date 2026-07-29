# ---------- Base ----------
FROM ubuntu:22.04 AS base
ARG DEBIAN_FRONTEND=noninteractive

# 安裝 Python 3.11 + Node 22 + FFmpeg (含 VAAPI) + Intel VA-API driver
RUN apt-get update && apt-get install -y --no-install-recommends \
    software-properties-common gnupg ca-certificates wget curl && \
    add-apt-repository -y ppa:deadsnakes/ppa && \
    apt-get update && apt-get install -y --no-install-recommends \
    python3.11 python3.11-venv python3.11-dev python3-pip \
    git \
    ffmpeg \
    intel-media-va-driver-non-free i965-va-driver vainfo \
    libva-drm2 libva2 libigdgmm12 \
    mesa-va-drivers \
    && curl -fsSL https://deb.nodesource.com/setup_22.x | bash - && \
    apt-get install -y nodejs && \
    rm -rf /var/lib/apt/lists/*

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
COPY --from=base /usr/bin/ffmpeg /usr/bin/ffmpeg
COPY --from=base /usr/bin/vainfo /usr/bin/vainfo

ENV BACKLOT_PORT=4750
EXPOSE 4750

# 預設啟動 Backlot board server
CMD ["python3.11", "-m", "backlot", "serve", "--port", "4750"]
