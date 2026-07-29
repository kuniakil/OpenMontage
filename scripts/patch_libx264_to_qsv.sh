#!/usr/bin/env bash
# scripts/patch_libx264_to_qsv.sh
#
# 把 OpenMontage 內 13 處 libx264 hardcode 改成 h264_qsv,
# 並把 codec preset "medium" 改成 "fast" (h264_qsv preset 子集甜蜜點)。
#
# 對應計畫文件: docs/openmontage-openvino-deployment.md (section 2)
#
# 使用方式:
#   bash scripts/patch_libx264_to_qsv.sh            # 套用 patch
#   bash scripts/patch_libx264_to_qsv.sh --check    # 只檢查不修改
#   bash scripts/patch_libx264_to_qsv.sh --revert   # 從 .bak 還原
set -euo pipefail

cd "$(dirname "$0")/.."

CHECK_ONLY=0
REVERT=0
for arg in "$@"; do
  case "$arg" in
    --check) CHECK_ONLY=1 ;;
    --revert) REVERT=1 ;;
    *) echo "Unknown arg: $arg"; exit 2 ;;
  esac
done

TARGETS=(
  config.yaml
  tools/video/auto_reframe.py
  tools/video/green_screen_composite.py
  tools/video/green_screen_processor.py
  tools/video/remotion_caption_burn.py
  tools/video/showcase_card.py
  tools/video/video_compose.py
  tools/video/video_stitch.py
  tools/video/silence_cutter.py
  tools/video/video_trimmer.py
)

if [[ $REVERT -eq 1 ]]; then
  echo "==> Reverting from .bak files"
  for f in "${TARGETS[@]}"; do
    if [[ -f "${f}.bak" ]]; then
      mv "${f}.bak" "$f"
      echo "  restored: $f"
    fi
  done
  echo "Done."
  exit 0
fi

if [[ $CHECK_ONLY -eq 1 ]]; then
  echo "==> Check mode: scanning for remaining libx264 references"
  HITS=0
  for f in "${TARGETS[@]}"; do
    if [[ ! -f "$f" ]]; then continue; fi
    n=$(grep -c "libx264" "$f" || true)
    if [[ "$n" -gt 0 ]]; then
      echo "  $f: $n occurrence(s)"
      HITS=$((HITS + n))
    fi
  done
  echo ""
  if [[ $HITS -eq 0 ]]; then
    echo "✅ No libx264 references remain in target files."
  else
    echo "❌ Found $HITS libx264 reference(s) — patch has not been applied."
    exit 1
  fi
  exit 0
fi

echo "==> Applying libx264 → h264_qsv patch"
for f in "${TARGETS[@]}"; do
  if [[ ! -f "$f" ]]; then
    echo "WARN: $f not found, skipping"
    continue
  fi
  cp "$f" "${f}.bak"
  sed -i \
    -e 's/libx264/h264_qsv/g' \
    -e 's/"medium"/"fast"/g' \
    -e "s/'medium'/'fast'/g" \
    "$f"
  echo "  patched: $f"
done

echo ""
echo "==> Diff summary (excluding .bak files):"
git --no-pager diff --stat -- . $(printf ':(exclude)%s\n' "${TARGETS[@]/%/.bak}") 2>/dev/null || \
  git --no-pager diff --stat "${TARGETS[@]}"

echo ""
echo "✅ Patch applied. To revert: bash scripts/patch_libx264_to_qsv.sh --revert"
