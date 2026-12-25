"""Times each stage of a GL.iNet KVM's video path, from inside the KVM.

    ssh root@glkvm.local python3 - < Tools/kvm_timing.py

Runs from memory: it writes no files, changes no settings and restarts nothing. It reads the streamer's
shared-memory frames, which already carry capture and encode times, and joins the KVM's own video service as
one more local viewer. Matching the same frame in both shows what the hand-off costs. While it runs the KVM
serves that extra viewer and sends it one keyframe.

Keep fast-kvm connected meanwhile, or the KVM has no reason to encode anything.
"""

import argparse
import base64
import glob
import json
import multiprocessing
import os
import socket
import struct
import sys
import time
import zlib

ROUNDING = 0.002  # the streamer rounds its times to whole milliseconds


def stages(frame: dict) -> list:
    """Capture begin, capture end, encode begin, encode end. 0 means not recorded."""
    captured = frame.get("grab_ts", 0.0)
    if captured and frame["encode_end_ts"] == captured:
        # GL.iNet's streamer: one capture time, and "encode_begin_ts" is set once the frame is encoded.
        return [0.0, captured, captured, frame["encode_begin_ts"]]
    return [frame.get("grab_begin_ts", captured), frame.get("grab_end_ts", captured),
            frame["encode_begin_ts"], frame["encode_end_ts"]]


def read_sink(name: str, until: float, out) -> None:
    """What a direct relay would see: frames straight from the streamer."""
    import ustreamer

    rows = []
    try:
        with ustreamer.Memsink(obj=name, lock_timeout=1.0, wait_timeout=1.0, drop_same_frames=0.0) as sink:
            while time.monotonic() < until:
                frame = sink.wait_frame(False)
                now = time.monotonic()
                if frame is not None:
                    times = stages(frame)
                    rows.append((now, zlib.crc32(frame["data"]), len(frame["data"]), times, frame["width"], frame["height"]))
        out.put(("sink", rows, None))
    except Exception as ex:
        out.put(("sink", rows, f"{type(ex).__name__}: {ex}"))


def read_service(path: str, until: float, out) -> None:
    """What fast-kvm is sent today, before the web server encrypts it."""
    rows = []
    try:
        with socket.socket(socket.AF_UNIX, socket.SOCK_STREAM) as sock:
            sock.settimeout(3)
            sock.connect(path)
            key = base64.b64encode(os.urandom(16)).decode()
            sock.sendall((
                "GET /ws HTTP/1.1\r\nHost: localhost\r\nUpgrade: websocket\r\nConnection: Upgrade\r\n"
                f"Sec-WebSocket-Key: {key}\r\nSec-WebSocket-Version: 13\r\n\r\n").encode())
            buffer = b""
            while b"\r\n\r\n" not in buffer:
                chunk = sock.recv(4096)
                if not chunk:
                    raise ConnectionError("the video service closed the connection")
                buffer += chunk
            head, buffer = buffer.split(b"\r\n\r\n", 1)
            if b" 101 " not in head.split(b"\r\n")[0]:
                raise ConnectionError(head.split(b"\r\n")[0].decode(errors="replace"))

            def take(count: int) -> bytes:
                nonlocal buffer
                while len(buffer) < count:
                    chunk = sock.recv(262144)
                    if not chunk:
                        raise ConnectionError("the video service closed the connection")
                    buffer += chunk
                data, buffer = buffer[:count], buffer[count:]
                return data

            def send(opcode: int, data: bytes) -> None:
                mask = os.urandom(4)
                masked = bytes(b ^ mask[i % 4] for i, b in enumerate(data))
                sock.sendall(bytes([0x80 | opcode, 0x80 | len(data)]) + mask + masked)

            send(1, json.dumps({"event_type": "start", "event": {"type": "video", "format": "h264"}}).encode())
            while time.monotonic() < until:
                first, size = take(2)
                if size == 126:
                    size = struct.unpack(">H", take(2))[0]
                elif size == 127:
                    size = struct.unpack(">Q", take(8))[0]
                data = take(size)
                now = time.monotonic()
                opcode = first & 15
                if opcode == 9:
                    send(10, data)
                elif opcode == 8:
                    raise ConnectionError("the video service closed the connection")
                elif opcode == 2 and data[:1] == b"\x01":
                    rows.append((now, zlib.crc32(memoryview(data)[2:])))  # after the type and keyframe bytes
            send(8, struct.pack(">H", 1000))
        out.put(("service", rows, None))
    except Exception as ex:
        out.put(("service", rows, f"{type(ex).__name__}: {ex}"))


def line(name: str, values: list) -> None:
    if not values:
        print(f"{name:<34} not recorded")
        return
    values = sorted(v * 1000 for v in values)
    at = lambda p: values[min(len(values) - 1, int(len(values) * p))]
    print(f"{name:<34} {at(0.5):7.1f} {at(0.95):7.1f} {values[-1]:7.1f}")


def main() -> int:
    args = argparse.ArgumentParser()
    args.add_argument("--seconds", type=float, default=15)
    args.add_argument("--service", default="/run/kvmd/media.sock")
    args.add_argument("--sink", help="shared memory name; found by itself when left out")
    opts = args.parse_args()

    sink = opts.sink
    if not sink:
        found = sorted(os.path.basename(p) for p in glob.glob("/dev/shm/*h264*"))
        if not found:
            print("No H.264 stream in shared memory. Is fast-kvm connected and showing video?")
            return 1
        sink = found[0]

    print(f"Measuring for {opts.seconds:.0f} seconds ...", flush=True)
    fork = multiprocessing.get_context("fork")  # separate processes, so neither reader delays the other
    out = fork.Queue()
    until = time.monotonic() + opts.seconds
    load = os.getloadavg()[0]
    for target, where in ((read_sink, sink), (read_service, opts.service)):
        fork.Process(target=target, args=(where, until, out), daemon=True).start()
    results = {}
    for _ in range(2):
        try:
            kind, rows, error = out.get(timeout=opts.seconds + 10)
        except Exception:
            print("A reader stopped answering.")
            break
        results[kind] = rows
        if error:
            print(f"Problem reading the {'stream' if kind == 'sink' else 'video service'}: {error}")

    frames = results.get("sink", [])
    if len(frames) < 2:
        print("No frames arrived. Is fast-kvm connected and showing video?")
        return 1

    # Frame times and this script must share a clock, or the hand-off numbers mean nothing.
    stamped = [f for f in frames if f[3][3] > 0]
    shared_clock = bool(stamped) and all(-ROUNDING <= f[0] - f[3][3] < 2 for f in stamped)

    span = frames[-1][0] - frames[0][0]
    sizes = sorted(f[2] for f in frames)
    print(f"{frames[0][4]}x{frames[0][5]}, {(len(frames) - 1) / span:.1f} fps, "
          f"median frame {sizes[len(sizes) // 2] / 1000:.1f} kB, load {load:.2f} on {os.cpu_count()} cores\n")
    print(f"{'milliseconds':<34} {'median':>7} {'95th':>7} {'worst':>7}")
    pairs = lambda a, b: [f[3][b] - f[3][a] for f in frames if f[3][a] > 0 and f[3][b] >= f[3][a]]
    line("capture", pairs(0, 1))
    if any(f[3][1] != f[3][2] for f in frames):
        line("wait for encoder", pairs(1, 2))
        line("encode", pairs(2, 3))
    else:
        line("captured -> encoded", pairs(1, 3))
    if not shared_clock:
        print("hand-off                           can't tell: the streamer's clock doesn't match")
        return 0
    direct = [f[0] - f[3][3] for f in stamped]
    line("encoded -> a direct reader has it", direct)

    encoded = {}
    for f in stamped:
        encoded.setdefault(f[1], []).append(f[3][3])
    service = []
    for at, crc in results.get("service", []):
        # Still pictures can repeat byte for byte, so take the latest match that came first.
        earlier = [t for t in encoded.get(crc, []) if -ROUNDING <= at - t < 1]
        if earlier:
            service.append(at - max(earlier))
    line("encoded -> video service sends it", service)
    print(f"\nmatched {len(service)} of {len(frames)} frames; each time is good to about 1 ms")
    if service:
        middle = lambda v: sorted(v)[len(v) // 2] * 1000
        print(f"a direct relay could save about {max(0.0, middle(service) - middle(direct)):.1f} ms, "
              "plus whatever the web server adds")
    return 0


if __name__ == "__main__":
    sys.exit(main())
