#!/usr/bin/env bash
# 下载 GGUF 模型（约 2.9 GB）：主模型 Q5_K_M + 视觉投影器 BF16
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
DEST="$ROOT/models"
REPO="${REPO:-Xylolabs/Unlimited-SVG-GGUF}"
# 国内默认走镜像；海外或能直连可 export HF_ENDPOINT=https://huggingface.co
BASE="${HF_ENDPOINT:-https://hf-mirror.com}"
FILES=("Unlimited-SVG-Q5_K_M.gguf" "mmproj-Unlimited-SVG-BF16.gguf")

mkdir -p "$DEST"
for f in "${FILES[@]}"; do
  if [ -s "$DEST/$f" ]; then
    echo "[models] 已存在，跳过：$f"
    continue
  fi
  echo "[models] 下载 $f"
  curl -L --retry 5 --retry-delay 3 -C - \
    -o "$DEST/$f" "$BASE/$REPO/resolve/main/$f"
done

ls -lh "$DEST"