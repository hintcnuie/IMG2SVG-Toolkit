"""
IMG2SVG Toolkit 后端：Unlimited SVG（大模型流式）+ VTracer（光栅追踪）。

Unlimited-SVG 部分：

职责：
1. 接收网页上传的图片，按官方要求做成 2048x2048 灰底方图（透明合成白底）；
2. 以 data URI 形式转发给本地 llama-server（带 mmproj 视觉塔）；
3. 把 llama-server 的 SSE 增量原样转成浏览器可读的事件流，实现"边生成边画"。

VTracer 部分为纯 CPU 的位图→矢量追踪，不依赖 llama-server。
全部本地运行，不做任何联网调用。
"""

import asyncio
import base64
import io
import plistlib
import subprocess
import json
import os
import time
from pathlib import Path

import httpx
from fastapi import FastAPI, File, Form, HTTPException, UploadFile
from fastapi.responses import FileResponse, StreamingResponse
from fastapi.staticfiles import StaticFiles
from PIL import Image, ImageOps

try:  # VTracer 是可选项：没装也不影响 Unlimited SVG 页
    import vtracer as _vtracer

    VTRACER_VERSION = getattr(_vtracer, "__version__", "unknown")
    VTRACER_OK = True
except Exception:  # noqa: BLE001
    _vtracer = None
    VTRACER_VERSION = None
    VTRACER_OK = False

LLAMA_URL = os.environ.get("LLAMA_URL", "http://127.0.0.1:8081")
ROOT = Path(__file__).resolve().parent
STATIC = ROOT / "static"

app = FastAPI(title="IMG2SVG Toolkit")

# ---------------- 版本信息（页面右下角展示，便于确认看到的是哪一版） ----------------


def _version_info():
    version = "1.1.0"
    try:
        with open(ROOT / "macapp" / "Info.plist", "rb") as fh:
            version = plistlib.load(fh).get("CFBundleShortVersionString", version)
    except Exception:  # noqa: BLE001
        pass
    build = "dev"
    try:
        build = time.strftime("%Y%m%d.%H%M", time.localtime((STATIC / "index.html").stat().st_mtime))
    except Exception:  # noqa: BLE001
        pass
    commit = ""
    try:
        commit = subprocess.run(
            ["git", "-C", str(ROOT), "rev-parse", "--short", "HEAD"],
            capture_output=True, text=True, timeout=3,
        ).stdout.strip()
    except Exception:  # noqa: BLE001
        pass
    return version, build, commit


APP_VERSION, APP_BUILD, APP_COMMIT = _version_info()


@app.get("/api/version")
async def version():
    return {"version": APP_VERSION, "build": APP_BUILD, "commit": APP_COMMIT}


def prepare_image(raw: bytes) -> bytes:
    """按官方 infer_hf.py 的预处理：EXIF 校正 -> 透明压白 -> 等比缩放 -> 灰底补成 2048 方图。"""
    img = Image.open(io.BytesIO(raw))
    img = ImageOps.exif_transpose(img)
    if img.mode in ("RGBA", "LA", "PA") or "transparency" in img.info:
        img = img.convert("RGBA")
        bg = Image.new("RGB", img.size, (255, 255, 255))
        bg.paste(img, mask=img.getchannel("A"))
        img = bg
    else:
        img = img.convert("RGB")
    img = ImageOps.pad(
        img, (2048, 2048), method=Image.Resampling.BICUBIC, color=(127, 127, 127)
    )
    buf = io.BytesIO()
    img.save(buf, format="PNG")
    return buf.getvalue()


def sse(obj: dict) -> bytes:
    return ("data: " + json.dumps(obj, ensure_ascii=False) + "\n\n").encode("utf-8")


@app.get("/api/health")
async def health():
    """检查 llama-server 是否就绪，供前端显示状态。"""
    try:
        async with httpx.AsyncClient(timeout=3.0) as client:
            r = await client.get(f"{LLAMA_URL}/health")
            ok = r.status_code == 200
            body = {}
            try:
                body = r.json()
            except Exception:
                pass
        return {
            "ok": ok,
            "llama": body,
            "url": LLAMA_URL,
            "vtracer": {"ok": VTRACER_OK, "version": VTRACER_VERSION},
            "app": {"version": APP_VERSION, "build": APP_BUILD, "commit": APP_COMMIT},
        }
    except Exception as exc:  # noqa: BLE001
        return {
            "ok": False,
            "error": str(exc),
            "url": LLAMA_URL,
            "vtracer": {"ok": VTRACER_OK, "version": VTRACER_VERSION},
        }


@app.post("/api/generate")
async def generate(
    image: UploadFile = File(...),
    temperature: float = Form(0.1),
    max_tokens: int = Form(24000),
):
    raw = await image.read()
    if not raw:
        raise HTTPException(status_code=400, detail="空文件")
    try:
        png = prepare_image(raw)
    except Exception as exc:  # noqa: BLE001
        raise HTTPException(status_code=400, detail=f"图片解析失败: {exc}") from exc

    data_uri = "data:image/png;base64," + base64.b64encode(png).decode("ascii")
    payload = {
        "model": "unlimited-svg",
        "messages": [
            {
                "role": "user",
                "content": [
                    {"type": "image_url", "image_url": {"url": data_uri}},
                    {"type": "text", "text": " SVG:"},
                ],
            }
        ],
        "temperature": temperature,
        "top_p": 1,
        "max_tokens": int(max_tokens),
        "stream": True,
    }

    async def event_stream():
        t0 = time.time()
        n_chars = 0
        yield sse({"type": "start", "t": 0})
        try:
            async with httpx.AsyncClient(timeout=None) as client:
                async with client.stream(
                    "POST", f"{LLAMA_URL}/v1/chat/completions", json=payload
                ) as resp:
                    if resp.status_code != 200:
                        body = (await resp.aread()).decode("utf-8", "ignore")
                        yield sse(
                            {
                                "type": "error",
                                "message": f"llama-server {resp.status_code}: {body[:600]}",
                            }
                        )
                        return
                    async for line in resp.aiter_lines():
                        if not line.startswith("data:"):
                            continue
                        chunk = line[5:].strip()
                        if chunk == "[DONE]":
                            break
                        try:
                            obj = json.loads(chunk)
                        except json.JSONDecodeError:
                            continue
                        choices = obj.get("choices") or []
                        if not choices:
                            continue
                        delta = choices[0].get("delta") or {}
                        piece = delta.get("content") or ""
                        if piece:
                            n_chars += len(piece)
                            yield sse(
                                {
                                    "type": "delta",
                                    "text": piece,
                                    "chars": n_chars,
                                    "elapsed": round(time.time() - t0, 2),
                                }
                            )
        except Exception as exc:  # noqa: BLE001
            yield sse({"type": "error", "message": f"推理中断: {exc}"})
            return
        yield sse(
            {
                "type": "done",
                "elapsed": round(time.time() - t0, 2),
                "chars": n_chars,
            }
        )

    return StreamingResponse(
        event_stream(),
        media_type="text/event-stream",
        headers={
            "Cache-Control": "no-cache, no-transform",
            "Connection": "keep-alive",
            "X-Accel-Buffering": "no",
        },
    )


# ---------------- VTracer ----------------

VT_MODES = {"spline", "polygon"}
VT_CLUSTER = {"color-cluster", "binary"}
VT_HIER = {"stacked", "cutout"}


def _clamp(v, lo, hi):
    return max(lo, min(hi, v))


def _prep_for_vtracer(raw: bytes, max_side: int = 2400) -> bytes:
    """统一成 RGBA PNG：保留透明、校正 EXIF、限制边长（超大图追踪会明显变慢）。"""
    img = Image.open(io.BytesIO(raw))
    img = ImageOps.exif_transpose(img)
    if img.mode != "RGBA":
        img = img.convert("RGBA")
    w, h = img.size
    if max(w, h) > max_side:
        scale = max_side / max(w, h)
        img = img.resize((max(1, round(w * scale)), max(1, round(h * scale))), Image.Resampling.LANCZOS)
    buf = io.BytesIO()
    img.save(buf, format="PNG")
    return buf.getvalue()


def _vt_run(png: bytes, cfg) -> str:
    out = _vtracer.convert_bytes(png, cfg)
    return out if isinstance(out, str) else out.decode("utf-8", "ignore")


@app.post("/api/vtracer")
async def vtracer_convert(
    image: UploadFile = File(...),
    mode: str = Form("spline"),
    clustering: str = Form("color-cluster"),
    hierarchical: str = Form("stacked"),
    filter_speckle: int = Form(4),
    color_precision: int = Form(6),
    layer_difference: int = Form(16),
    corner_threshold: int = Form(60),
    length_threshold: float = Form(4.0),
    path_precision: int = Form(2),
):
    """位图 -> SVG（VTracer，纯 CPU，通常几十毫秒）。"""
    if not VTRACER_OK:
        raise HTTPException(status_code=503, detail="VTracer 未安装：pip install vtracer")

    raw = await image.read()
    if not raw:
        raise HTTPException(status_code=400, detail="空文件")
    try:
        png = _prep_for_vtracer(raw)
    except Exception as exc:  # noqa: BLE001
        raise HTTPException(status_code=400, detail=f"图片解析失败: {exc}") from exc

    cfg = _vtracer.Config(
        mode=mode if mode in VT_MODES else "spline",
        clustering=clustering if clustering in VT_CLUSTER else "color-cluster",
        hierarchical=hierarchical if hierarchical in VT_HIER else "stacked",
        filter_speckle=int(_clamp(filter_speckle, 0, 64)),
        color_precision=int(_clamp(color_precision, 1, 8)),
        layer_difference=int(_clamp(layer_difference, 0, 128)),
        corner_threshold=int(_clamp(corner_threshold, 0, 180)),
        length_threshold=float(_clamp(length_threshold, 0.0, 20.0)),
        path_precision=int(_clamp(path_precision, 0, 8)),
    )

    t0 = time.time()
    try:
        svg = await asyncio.to_thread(_vt_run, png, cfg)
    except Exception as exc:  # noqa: BLE001
        raise HTTPException(status_code=500, detail=f"VTracer 转换失败: {exc}") from exc

    return {
        "ok": True,
        "svg": svg,
        "elapsed": round(time.time() - t0, 3),
        "bytes": len(svg.encode("utf-8")),
        "version": VTRACER_VERSION,
    }


@app.get("/")
async def index():
    # no-store：否则 WKWebView 会缓存旧页面，更新后看不到新功能
    return FileResponse(
        STATIC / "index.html",
        headers={
            "Cache-Control": "no-store, no-cache, must-revalidate, max-age=0",
            "Pragma": "no-cache",
            "Expires": "0",
        },
    )


app.mount("/static", StaticFiles(directory=STATIC), name="static")


if __name__ == "__main__":
    import uvicorn

    uvicorn.run(app, host="127.0.0.1", port=8000, log_level="info")