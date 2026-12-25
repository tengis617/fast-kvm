# /// script
# requires-python = ">=3.12"
# dependencies = ["aiohttp>=3.10"]
# ///
"""Runs kvm_timing.py against a stand-in KVM whose stages take known times.

Frames come 60 times a second: 4 ms capture, 1 ms wait, 8 ms encode. The video service sends each one 6 ms
after it was encoded.
"""

import asyncio
import json
import pathlib
import re
import subprocess
import sys
import tempfile
import threading
import time

from aiohttp import WSMsgType, web

FAKE_STREAMER = '''
import os, time
FPS = 60
GLINET = "GLINET" in os.environ
def payload(n):
    return (b"\\0\\0\\0\\1\\x41" + str(n).encode()) * 200
class Memsink:
    def __init__(self, **kwargs): self.last = 0
    def __enter__(self): return self
    def __exit__(self, *args): pass
    def wait_frame(self, key_required):
        while (n := int(time.monotonic() * FPS)) == self.last:
            time.sleep(0.0005)
        self.last, end = n, n / FPS
        if GLINET:
            return {"data": payload(n), "width": 1920, "height": 1080, "encode_end_ts": end - 0.012,
                    "encode_begin_ts": end, "grab_ts": end - 0.012}
        return {"data": payload(n), "width": 1920, "height": 1080, "encode_end_ts": end,
                "encode_begin_ts": end - 0.008, "grab_end_ts": end - 0.009, "grab_begin_ts": end - 0.013}
'''


async def media(req: web.Request) -> web.WebSocketResponse:
    ws = web.WebSocketResponse()
    await ws.prepare(req)
    await ws.send_str("{}")
    msg = await ws.receive()
    assert json.loads(msg.data)["event"] == {"type": "video", "format": "h264"}
    import ustreamer

    async def pump() -> None:
        n = int(time.monotonic() * ustreamer.FPS)
        while True:
            n += 1
            await asyncio.sleep(max(0, n / ustreamer.FPS + 0.006 - time.monotonic()))
            await ws.send_bytes(b"\x01\x00" + ustreamer.payload(n))

    task = asyncio.create_task(pump())
    async for msg in ws:
        assert msg.type != WSMsgType.ERROR
    task.cancel()
    return ws


def serve(path: str) -> None:
    async def run() -> None:
        app = web.Application()
        app.router.add_get("/ws", media)
        runner = web.AppRunner(app)
        await runner.setup()
        await web.UnixSite(runner, path).start()
        await asyncio.Event().wait()

    asyncio.run(run())


def main() -> None:
    with tempfile.TemporaryDirectory(dir="/tmp") as folder:
        root = pathlib.Path(folder)
        (root / "ustreamer.py").write_text(FAKE_STREAMER)
        sys.path.insert(0, folder)
        path = str(root / "media.sock")
        threading.Thread(target=serve, args=(path,), daemon=True).start()
        for _ in range(100):
            if pathlib.Path(path).exists():
                break
            time.sleep(0.05)

        # Fed over stdin, as it is over SSH.
        script = pathlib.Path(__file__).with_name("kvm_timing.py").read_text()
        run = lambda *extra, **env: subprocess.run(
            [sys.executable, "-", "--sink", "fake", "--seconds", "3", *extra],
            input=script, env={"PYTHONPATH": folder, **env}, capture_output=True, text=True, timeout=30)
        done = run("--service", path)
        print(done.stdout, done.stderr)
        assert done.returncode == 0

        def median(name: str) -> float:
            return float(re.search(rf"^{re.escape(name)}\s+([\d.]+)", done.stdout, re.M)[1])

        assert median("capture") == 4.0
        assert median("wait for encoder") == 1.0
        assert median("encode") == 8.0
        assert 0 <= median("encoded -> a direct reader has it") < 3
        assert 6 <= median("encoded -> video service sends it") < 9
        matched, total = map(int, re.search(r"matched (\d+) of (\d+)", done.stdout).groups())
        assert matched > total * 0.9

        # Without the service it still reports the stages it can see.
        partial = run("--service", str(root / "missing.sock"))
        assert "Problem reading the video service" in partial.stdout
        assert re.search(r"^encode\s+8\.0", partial.stdout, re.M)
        assert "not recorded" in partial.stdout
        glinet = run("--service", path, GLINET="1").stdout
        print(glinet)
        assert re.search(r"^captured -> encoded\s+12\.0", glinet, re.M)
        assert 6 <= float(re.search(r"^encoded -> video service sends it\s+([\d.]+)", glinet, re.M)[1]) < 9
    print("kvm_timing: passed")


main()
