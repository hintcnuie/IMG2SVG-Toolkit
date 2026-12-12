#!/usr/bin/env bash
# 一次性准备：conda 环境 → 模型 → 打完补丁的 llama.cpp（含 Metal / CPU 自适应编译）
# 用法：bash scripts/setup.sh
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
cd "$ROOT"

LLAMA_COMMIT="ce94c097bc2e6d8023728ce9f85de8247264d8b7"
LLAMA_DIR="${LLAMA_DIR:-$ROOT/llama.cpp}"
LLAMA_URL="https://codeload.github.com/ggml-org/llama.cpp/tar.gz/$LLAMA_COMMIT"
ENV_NAME="${ENV_NAME:-unlimited-svg}"

echo "== 1/4 Python 环境（conda: $ENV_NAME）"
if ! command -v conda >/dev/null 2>&1; then
  echo "!! 找不到 conda，请先安装 Miniconda：https://docs.conda.io/en/latest/miniconda.html"
  exit 1
fi
if ! conda env list | grep -qE "^${ENV_NAME}\s"; then
  # Anaconda 官方源在部分版本会卡 ToS，用 conda-forge 镜像更省事
  conda create -y -n "$ENV_NAME" --override-channels \
    -c https://mirrors.tuna.tsinghua.edu.cn/anaconda/cloud/conda-forge python=3.12
fi
PY="$(conda run -n "$ENV_NAME" python -c 'import sys;print(sys.executable)')"
echo "   使用解释器：$PY"
"$PY" -m pip install -q --upgrade pip
"$PY" -m pip install -q fastapi "uvicorn[standard]" httpx pillow python-multipart vtracer \
  -i https://pypi.tuna.tsinghua.edu.cn/simple

echo "== 2/4 下载模型（约 2.9 GB）"
bash scripts/download_models.sh

echo "== 3/4 取 llama.cpp 源码 @ ${LLAMA_COMMIT:0:7}"
if [ ! -d "$LLAMA_DIR/ggml" ]; then
  rm -rf "$LLAMA_DIR" "$ROOT/.llama-src" "$ROOT/.llama.tar.gz"
  mkdir -p "$ROOT/.llama-src"
  echo "   下载源码 tarball（GitHub 慢的话可加代理：export https_proxy=http://127.0.0.1:9098）"
  curl -L --retry 5 --retry-delay 3 -o "$ROOT/.llama.tar.gz" "$LLAMA_URL"
  tar xzf "$ROOT/.llama.tar.gz" -C "$ROOT/.llama-src"
  mv "$ROOT/.llama-src"/llama.cpp-* "$LLAMA_DIR"
  rm -rf "$ROOT/.llama-src" "$ROOT/.llama.tar.gz"
fi
# 补丁只打一次；已打过（能搜到 unlimitedsvg）就跳过
if ! grep -q "unlimitedsvg" "$LLAMA_DIR/tools/mtmd/mtmd-model.cpp" 2>/dev/null; then
  ( cd "$LLAMA_DIR" && git apply -p1 "$ROOT/patches/llama.cpp-unlimited-svg.patch" 2>/dev/null \
      || patch -p1 < "$ROOT/patches/llama.cpp-unlimited-svg.patch" )
  echo "   补丁已应用"
else
  echo "   补丁已在源码中，跳过"
fi

echo "== 4/4 编译 llama-server / llama-mtmd-cli"
CMAKE_FLAGS=(-DCMAKE_BUILD_TYPE=Release -DGGML_NATIVE=ON -DLLAMA_CURL=OFF)
if [ "$(uname -m)" = "arm64" ]; then
  CMAKE_FLAGS+=(-DGGML_METAL=ON -DCMAKE_OSX_ARCHITECTURES=arm64)   # Apple Silicon：Metal
else
  CMAKE_FLAGS+=(-DGGML_METAL=OFF)                                   # Intel Mac / 其他：纯 CPU
fi
cmake -B "$LLAMA_DIR/build" -S "$LLAMA_DIR" "${CMAKE_FLAGS[@]}"
cmake --build "$LLAMA_DIR/build" --target llama-server llama-mtmd-cli -j "$(sysctl -n hw.ncpu 2>/dev/null || nproc)"

cat <<EOF

✅ 全部就绪
   引擎：$LLAMA_DIR/build/bin/llama-server （$(file -b "$LLAMA_DIR/build/bin/llama-server" | cut -d, -f1)）
   启动：cd "$ROOT" && ./run.sh
EOF