"""
Unlimited-SVG 流式演示后端。

职责：
1. 接收网页上传的图片，按官方要求做成 2048x2048 灰底方图（透明合成白底）；
2. 以 data URI 形式转发给本地 llama-server（带 mmproj 视觉塔）；
3. 把 llama-server 的 SSE 增量原样转成浏览器可读的事件流，实现"边生成边画"。

只依赖本地 llama-server，不做任何联网调用。
"""

import base64
import io
import json
import os
import time
from pathlib import Path

import httpx
from fastapi import FastAPI, File, Form, HTTPException, UploadFile
from fastapi.responses import FileResponse, StreamingResponse
from fastapi.staticfiles import StaticFiles
from PIL import Image, ImageOps

LLAMA_URL = os.environ.get("LLAMA_URL", "http://127.0.0.1:8080")
ROOT = Path(__file__).resolve().parent
STATIC = ROOT / "static"

app = FastAPI(title="Unlimited-SVG Live Demo")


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
        return {"ok": ok, "llama": body, "url": LLAMA_URL}
    except Exception as exc:  # noqa: BLE001
        return {"ok": False, "error": str(exc), "url": LLAMA_URL}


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


@app.get("/")
async def index():
    return FileResponse(STATIC / "index.html")


app.mount("/static", StaticFiles(directory=STATIC), name="static")


if __name__ == "__main__":
    import uvicorn

    uvicorn.run(app, host="127.0.0.1", port=8000, log_level="info")