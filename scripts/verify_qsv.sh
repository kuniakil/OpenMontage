#!/usr/bin/env bash
# scripts/verify_vaapi.sh
#
# 在 N100 的 K3s 叢集上驗證 OpenMontage 容器確實能用 h264_vaapi 硬體編碼。
# 對應計畫文件: docs/openmontage-openvino-deployment.md (section 6)
#
# 使用方式:
#   bash scripts/verify_vaapi.sh                                    # 用預設 KUBECONFIG
#   KUBECONFIG=~/kubernetes/n100-kubeconfig.yaml bash scripts/verify_vaapi.sh
set -euo pipefail

NS="${NS:-openmontage}"
LABEL="${LABEL:-app=openmontage}"

# 優先使用 ~/kubernetes/n100-kubeconfig.yaml (環境慣例)
if [[ -z "${KUBECONFIG:-}" && -f "$HOME/kubernetes/n100-kubeconfig.yaml" ]]; then
  export KUBECONFIG="$HOME/kubernetes/n100-kubeconfig.yaml"
fi

POD=$(kubectl -n "$NS" get pod -l "$LABEL" -o jsonpath='{.items[0].metadata.name}')
if [[ -z "$POD" ]]; then
  echo "ERROR: no pod found with label $LABEL in namespace $NS"
  echo "  KUBECONFIG=${KUBECONFIG:-(default)}"
  echo "  Check: kubectl get ns, kubectl get all -n $NS"
  exit 1
fi
echo "==> Target pod: $POD (namespace: $NS)"
echo ""

echo "==> [1/4] /dev/dri 掛載檢查"
kubectl -n "$NS" exec "$POD" -- ls -la /dev/dri
kubectl -n "$NS" exec "$POD" -- stat /dev/dri/renderD128 >/dev/null
echo "  ✅ renderD128 accessible"
echo ""

echo "==> [2/4] VAAPI encoder 是否存在於 ffmpeg"
VAAPI_HITS=$(kubectl -n "$NS" exec "$POD" -- ffmpeg -hide_banner -encoders 2>/dev/null | grep -E "h264_vaapi|h264_vaapi" || true)
if [[ -z "$VAAPI_HITS" ]]; then
  echo "  ❌ FAIL: h264_vaapi not found in ffmpeg"
  echo "     Check Dockerfile includes intel-media-va-driver-non-free + ffmpeg"
  exit 1
fi
echo "$VAAPI_HITS" | sed 's/^/  /'
echo ""

echo "==> [3/4] vainfo 是否列得到 H.264 profile"
VAINFO_OUT=$(kubectl -n "$NS" exec "$POD" -- vainfo 2>&1 || true)
echo "$VAINFO_OUT" | grep -E "VAProfile(H264|H265)" >/dev/null || {
  echo "  ❌ WARN: VAAPI H.264/H.265 profiles not detected"
  echo "     Check intel-media-va-driver-non-free install + /dev/dri permissions"
  echo "  vainfo output:"
  echo "$VAINFO_OUT" | sed 's/^/    /'
  exit 1
}
echo "  ✅ VAAPI H.264 profile detected"
echo ""

echo "==> [4/4] 跑一段短測試轉檔(30 秒 1080p → h264_vaapi)"
kubectl -n "$NS" exec "$POD" -- bash -s <<'EOF'
set -e
mkdir -p /tmp/vaapi-test
echo "    encoding..."
START=$(date +%s)
ffmpeg -y -hide_banner -loglevel error \
  -vaapi_device /dev/dri/renderD128 \
  -f lavfi -i "testsrc=duration=30:size=1920x1080:rate=30" \
  -vf "format=nv12,hwupload" \
  -c:v h264_vaapi -qp 23 \
  /tmp/vaapi-test/out.mp4
END=$(date +%s)
echo "    encode time: $((END - START))s"
ls -lh /tmp/vaapi-test/out.mp4
echo "    probing..."
ffprobe -hide_banner -v error -select_streams v:0 \
  -show_entries stream=codec_name,width,height,duration \
  /tmp/vaapi-test/out.mp4 | sed 's/^/    /'
EOF

echo ""
echo "✅ All checks passed."
