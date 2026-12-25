# /// script
# requires-python = ">=3.11"
# dependencies = ["aiohttp>=3.10"]
# ///
"""A stand-in for a GL.iNet KVM: same endpoints, self-signed TLS, looping test video.

    uv run Tools/mock_kvm.py [--port 8443] [--size 1920x1080] [--fps 60] [--codec h264|hevc]

Sign in as admin / mock. Each frame carries its send time in an SEI message for kvm-bench.
GET /mock/inputs returns the input received so far; POST /mock/drop closes every socket.
"""
import argparse
import asyncio
import json
import pathlib
import ssl
import subprocess
import time

from aiohttp import WSMsgType, web

CACHE = pathlib.Path(__file__).parent / ".cache"
PASSWORD = "mock"
TOKEN = "f" * 64
MARKER = b"MOCKKVMTIMESTAMP"

inputs: list[str] = []
sockets: set[web.WebSocketResponse] = set()


def encode(size: str, fps: int, codec: str) -> bytes:
    path = CACHE / f"{size}-{fps}.{codec}"
    if not path.exists():
        enc = {
            "h264": ["-c:v", "libx264", "-profile:v", "baseline", "-x264-params", "aud=1:keyint=60:scenecut=0"],
            "hevc": ["-c:v", "libx265", "-x265-params", "aud=1:keyint=60:scenecut=0:repeat-headers=1:bframes=0:log-level=none"],
        }[codec]
        subprocess.run([
            "ffmpeg", "-loglevel", "error", "-y", "-f", "lavfi", "-i", f"testsrc2=size={size}:rate={fps}:duration=4",
            "-pix_fmt", "yuv420p", *enc, "-preset", "veryfast", "-tune", "zerolatency", "-b:v", "20M",
            "-f", codec, str(path),
        ], check=True)
    return path.read_bytes()


def split(stream: bytes, codec: str) -> list[tuple[bool, bytes]]:
    """Splits at access unit delimiters."""
    aud = b"\x00\x00\x00\x01\x09" if codec == "h264" else b"\x00\x00\x00\x01\x46\x01"
    sps = b"\x00\x00\x01\x67" if codec == "h264" else b"\x00\x00\x01\x42\x01"
    parts = [aud + p for p in stream.split(aud) if p]
    return [(sps in p[:400], p) for p in parts]


def stamp(codec: str) -> bytes:
    body = MARKER + b"%016x" % time.time_ns()
    head = b"\x06" if codec == "h264" else b"\x4e\x01"
    return b"\x00\x00\x00\x01" + head + bytes([5, len(body)]) + body + b"\x80"


def certificate() -> ssl.SSLContext:
    cert, key = CACHE / "cert.pem", CACHE / "key.pem"
    if not cert.exists():
        subprocess.run([
            "openssl", "req", "-x509", "-newkey", "rsa:2048", "-nodes", "-days", "3650",
            "-subj", "/CN=localhost", "-keyout", str(key), "-out", str(cert),
        ], check=True, capture_output=True)
    ctx = ssl.create_default_context(ssl.Purpose.CLIENT_AUTH)
    ctx.load_cert_chain(cert, key)
    return ctx


def reply(result: dict, status: int = 200) -> web.Response:
    return web.json_response({"ok": status == 200, "result": result}, status=status)


@web.middleware
async def auth(req: web.Request, handler):
    if req.path.startswith("/api") and req.path != "/api/auth/login" and req.headers.get("Token") != TOKEN:
        return reply({"error": "UnauthorizedError"}, 401)
    return await handler(req)


async def login(req: web.Request) -> web.Response:
    form = await req.post()
    if (form.get("user"), form.get("passwd")) != ("admin", PASSWORD):
        return reply({"error": "ForbiddenError"}, 403)
    return reply({"token": TOKEN})


async def typed(req: web.Request) -> web.Response:
    inputs.append("print " + await req.text())
    return reply({})


async def set_params(req: web.Request) -> web.Response:
    inputs.append("params " + req.query_string)
    return reply({})


async def control(req: web.Request) -> web.WebSocketResponse:
    ws = web.WebSocketResponse()
    await ws.prepare(req)
    sockets.add(ws)

    async def event(kind: str, body: dict) -> None:
        await ws.send_str(json.dumps({"event_type": kind, "event": body}))

    await event("loop", {})
    await event("hid", {"mouse": {"absolute": True}, "keyboard": {"leds": {"caps": False}}})
    await event("streamer", {
        "params": {"h264_bitrate": 8000, "zero_delay": True},
        "limits": {"h264_bitrate": {"min": 0, "max": 20000}},
        "streamer": {"source": {"online": True}},
    })
    async for msg in ws:
        if msg.type == WSMsgType.BINARY:
            if msg.data[0] == 0:
                await ws.send_bytes(b"\xff")
            else:
                inputs.append(msg.data.hex())
    sockets.discard(ws)
    return ws


async def media(req: web.Request) -> web.WebSocketResponse:
    app = req.app
    ws = web.WebSocketResponse()
    await ws.prepare(req)
    sockets.add(ws)
    await ws.send_str(json.dumps({"event_type": "media", "event": {"video": {"h264": {"profile_level_id": "42E01F"}}}}))
    want_key = asyncio.Event()
    task = None

    async def pump() -> None:
        frames, codec, i = app["frames"], app["codec"], 0
        due = time.perf_counter()
        while True:
            if want_key.is_set():
                want_key.clear()
                while not frames[i][0]:
                    i = (i + 1) % len(frames)
            key, data = frames[i]
            cut = 6 if codec == "h264" else 7  # the stamp goes right after the delimiter
            await ws.send_bytes(bytes([1, key]) + data[:cut] + stamp(codec) + data[cut:])
            i = (i + 1) % len(frames)
            due += 1 / app["fps"]
            await asyncio.sleep(max(0, due - time.perf_counter()))

    async for msg in ws:
        if msg.type == WSMsgType.TEXT and json.loads(msg.data)["event_type"] == "start" and task is None:
            task = asyncio.create_task(pump())
        elif msg.type == WSMsgType.BINARY and msg.data[0] == 0:
            await ws.send_bytes(b"\xff")
        elif msg.type == WSMsgType.BINARY and msg.data[0] == 1:
            want_key.set()
    if task:
        task.cancel()
    sockets.discard(ws)
    return ws


async def drop(_: web.Request) -> web.Response:
    for ws in list(sockets):
        await ws.close()
    return reply({})


async def ok(_: web.Request) -> web.Response:
    return reply({})


async def dump(_: web.Request) -> web.Response:
    return web.json_response(inputs)


def main() -> None:
    args = argparse.ArgumentParser()
    args.add_argument("--port", type=int, default=8443)
    args.add_argument("--size", default="1920x1080")
    args.add_argument("--fps", type=int, default=60)
    args.add_argument("--codec", choices=["h264", "hevc"], default="h264")
    opts = args.parse_args()

    CACHE.mkdir(exist_ok=True)
    app = web.Application(middlewares=[auth])
    app["codec"], app["fps"] = opts.codec, opts.fps
    app["frames"] = split(encode(opts.size, opts.fps, opts.codec), opts.codec)
    app.add_routes([
        web.post("/api/auth/login", login), web.post("/api/auth/logout", ok), web.get("/api/auth/check", ok),
        web.post("/api/hid/print", typed), web.post("/api/streamer/set_params", set_params),
        web.get("/api/ws", control), web.get("/api/media/ws", media),
        web.get("/mock/inputs", dump), web.post("/mock/drop", drop),
    ])
    print(f"mock KVM on https://localhost:{opts.port}  admin / {PASSWORD}  ({len(app['frames'])} frames)", flush=True)
    web.run_app(app, host="127.0.0.1", port=opts.port, ssl_context=certificate(), print=None)


if __name__ == "__main__":
    main()
