#!/usr/bin/env bash
# 一键启动：llama-server（带 Unlimited-SVG 视觉投影器） + FastAPI 网页
# 已在 Apple Silicon（arm64 + Metal）与 x86_64 上验证；二进制必须是本机架构原生编译的。
set -euo pipefail

HERE="$(cd "$(dirname "$0")" && pwd)"
MODELS="$HERE/models"

# llama.cpp 源码目录：未显式指定时按常见位置查找（同目录 / 上一级 / 上两级 / ~/Documents/dev）
if [ -z "${LLAMA_DIR:-}" ]; then
  for cand in "$HERE/llama.cpp" "$HERE/../llama.cpp" "$HERE/../../llama.cpp" \
              "$HOME/Documents/dev/llama.cpp"; do
    if [ -x "$cand/build/bin/llama-server" ]; then LLAMA_DIR="$cand"; break; fi
  done
fi
LLAMA_DIR="${LLAMA_DIR:-$HERE/../../llama.cpp}"

# Python：优先用 conda 环境 unlimited-svg，找不到再退回系统 python3
if [ -z "${PY:-}" ]; then
  for cand in "$HOME/miniconda3/envs/unlimited-svg/bin/python" \
              "$HOME/anaconda3/envs/unlimited-svg/bin/python" \
              "/opt/anaconda3/envs/unlimited-svg/bin/python" \
              "/opt/homebrew/anaconda3/envs/unlimited-svg/bin/python"; do
    [ -x "$cand" ] && PY="$cand" && break
  done
fi
PY="${PY:-$(command -v python3)}"

LLAMA_PORT="${LLAMA_PORT:-8081}"   # 8080 常被其它本地服务（如 TTS Gateway）占用，默认改用 8081
WEB_PORT="${WEB_PORT:-8000}"
# 默认只监听本机；要手机/平板访问就 HOST=0.0.0.0 ./run.sh
HOST="${HOST:-127.0.0.1}"

# 线程数：Apple Silicon 只数性能核更划算（M4 为 4P+6E，默认 6 兼顾）
if [ -z "${THREADS:-}" ]; then
  if [ "$(uname -m)" = "arm64" ]; then THREADS=6; else THREADS=8; fi
fi
CTX="${CTX:-32768}"
# Metal 卸载层数；不想用 GPU 设 NGL=0（纯 CPU）
NGL="${NGL:-99}"
# 视觉塔出问题时的退路：MM_EXTRA="--no-mmproj-offload"（投影器留 CPU，主模型仍在 GPU）
MM_EXTRA="${MM_EXTRA:-}"

LOG_DIR="$HERE/logs"
mkdir -p "$LOG_DIR"

BIN="$LLAMA_DIR/build/bin/llama-server"
if [ ! -x "$BIN" ]; then
  cat <<EOF
找不到 $BIN
最省事：bash "$HERE/scripts/setup.sh"  （建环境 + 下模型 + 编译引擎，可重复运行）
手动编译：源码须是 commit ce94c09 并打了 patches/llama.cpp-unlimited-svg.patch
  cd "$LLAMA_DIR"
  cmake -B build -DCMAKE_BUILD_TYPE=Release -DGGML_METAL=ON -DGGML_NATIVE=ON -DCMAKE_OSX_ARCHITECTURES=arm64
  cmake --build build --target llama-server llama-mtmd-cli -j 10
EOF
  exit 1
fi

# 架构自检：x86_64 二进制在 Apple Silicon 上只能靠 Rosetta，慢 2~3 倍，直接提示
want="$(uname -m)"; got="$(file -b "$BIN" | awk '{print $NF}')"
case "$got" in
  *x86_64*) have="x86_64" ;;
  *arm64*)  have="arm64" ;;
  *)        have="$got" ;;
esac
if [ "$want" = "arm64" ] && [ "$have" != "arm64" ]; then
  echo "[run] 警告：$BIN 是 $have 二进制，本机是 arm64，将走 Rosetta（很慢）。建议重新原生编译。"
fi

cleanup() {
  echo; echo "[run] 关闭服务…"
  [ -n "${WEB_PID:-}" ] && kill "$WEB_PID" 2>/dev/null || true
  [ -n "${LLAMA_PID:-}" ] && kill "$LLAMA_PID" 2>/dev/null || true
  rm -f "$LOG_DIR/llama.pid" "$LOG_DIR/web.pid"
}
trap cleanup EXIT INT TERM

echo "[run] llama-server :$LLAMA_PORT  (ngl=$NGL threads=$THREADS ctx=$CTX)"
"$BIN" \
  -m "$MODELS/Unlimited-SVG-Q5_K_M.gguf" \
  --mmproj "$MODELS/mmproj-Unlimited-SVG-BF16.gguf" \
  --host "$HOST" --port "$LLAMA_PORT" \
  -c "$CTX" -n 30000 -t "$THREADS" -ngl "$NGL" \
  --jinja --no-warmup ${MM_EXTRA:+"$MM_EXTRA"} \
  > "$LOG_DIR/llama-server.log" 2>&1 &
LLAMA_PID=$!
echo "$LLAMA_PID" > "$LOG_DIR/llama.pid"    # 供菜单栏外壳退出时精确清理

echo -n "[run] 等待模型加载"
for i in $(seq 1 300); do
  if curl -sf "http://127.0.0.1:$LLAMA_PORT/health" >/dev/null 2>&1; then echo " 就绪"; break; fi
  if ! kill -0 "$LLAMA_PID" 2>/dev/null; then echo; echo "[run] llama-server 退出了，看 $LOG_DIR/llama-server.log"; exit 1; fi
  echo -n "."; sleep 2
done

echo "[run] 启动网页 :$WEB_PORT"
cd "$HERE"
LLAMA_URL="http://127.0.0.1:$LLAMA_PORT" "$PY" -m uvicorn app:app --host "$HOST" --port "$WEB_PORT" \
  > "$LOG_DIR/web.log" 2>&1 &
WEB_PID=$!
echo "$WEB_PID" > "$LOG_DIR/web.pid"

sleep 1
if [ "$HOST" = "0.0.0.0" ]; then
  LANIP="$(ipconfig getifaddr en0 2>/dev/null || hostname -I 2>/dev/null | awk '{print $1}')"
  echo "[run] 打开 http://${LANIP:-<本机IP>}:$WEB_PORT （本机也可用 http://127.0.0.1:$WEB_PORT）"
else
  echo "[run] 打开 http://127.0.0.1:$WEB_PORT"
fi
wait "$WEB_PID"