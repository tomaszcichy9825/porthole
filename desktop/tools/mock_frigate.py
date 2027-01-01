#!/usr/bin/env python3
"""A stand-in Frigate server with generated footage, for development and tests.

    tools/mock_frigate.py [--port 5055] [--auth user:password] [--delay MS]
                           [--cameras N] [--no-events]

The footage repeats every ten minutes. Ten cells along the top edge spell the second within that
period in binary (least significant first), so anything that shows a frame can be asked which
moment it is showing. Needs ffmpeg; the footage is made once and kept in the system temp folder.
"""
import argparse, base64, hashlib, json, math, os, re, struct, subprocess, sys, tempfile, threading, time
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from urllib.parse import parse_qs, urlparse

PERIOD = 600
CAMERAS = {
    "front_door": {"wall": "0x5d7480", "floor": "0x3a4446", "box": "0x8fb0a8", "codec": "h264"},
    "living_room": {"wall": "0x8a7a66", "floor": "0x4d3f35", "box": "0xc4ae8a", "codec": "hevc"},
    "garden": {"wall": "0x7c9a86", "floor": "0x3f5a40", "box": "0xb7c98f", "codec": "h264"},
}
DIR = os.path.join(tempfile.gettempdir(), "porthole-mock-v4")
ARGS = None


def moving(cam, s):
    """Whether someone walks past in second `s` of the period."""
    shift = list(CAMERAS).index(cam) * 97
    return (s + shift) % 150 < 55


def gap(cam, t):
    """The front door loses five minutes in every hour."""
    return cam == "front_door" and 1200 <= t % 3600 < 1500


def make_camera(cam, look):
    shift = list(CAMERAS).index(cam) * 97
    out = os.path.join(DIR, cam)
    os.makedirs(out, exist_ok=True)
    w, h, fps = 1920, 1080, 10
    cells = ",".join(
        f"drawbox=x={i * w // 10}:y=0:w={w // 10}:h=60:t=fill:c=white:enable='mod(floor((t+0.001)/{2 ** i}),2)'" for i in range(10))
    graph = (
        f"color=c={look['wall']}:s={w}x{h}:r={fps}:d={PERIOD}[bg];"
        f"color=c=0x1c2224:s=130x430:r={fps}:d={PERIOD}[body];"
        f"[bg]drawbox=x=0:y=760:w={w}:h=320:t=fill:c={look['floor']},"
        f"drawbox=x=1180:y=220:w=420:h=330:t=fill:c={look['box']},"
        f"drawbox=x=220:y=560:w=560:h=240:t=fill:c={look['floor']}[room];"
        f"[room][body]overlay=x='mod(t+{shift},150)*36-60':y='430+8*sin(t*7)':enable='lt(mod(t+{shift},150),55)'[walk];"
        f"[walk]drawbox=x=0:y=0:w={w}:h=60:t=fill:c=black,{cells},format=yuv420p[v]")
    enc = ["-c:v", "libx265", "-preset", "ultrafast", "-tag:v", "hvc1", "-x265-params", "log-level=none"] if look["codec"] == "hevc" else ["-c:v", "libx264", "-preset", "ultrafast"]
    main = f"{out}/main.mp4"
    run = lambda *a: subprocess.run(["ffmpeg", "-v", "error", "-y", *a], check=True)
    run("-filter_complex", graph, "-map", "[v]", *enc, "-b:v", "4M", "-g", str(fps), "-bf", "0", main)
    run("-i", main, "-c", "copy", "-f", "hls", "-hls_time", "10", "-hls_segment_type", "fmp4", "-hls_list_size", "0",
        "-hls_segment_filename", f"{out}/seg%d.m4s", f"{out}/rec.m3u8")
    run("-i", main, "-c", "copy", "-movflags", "empty_moov+default_base_moof+frag_every_frame", f"{out}/live.mp4")
    small = ["-vf", "fps=1:round=down,scale=320:180"]
    run("-stream_loop", "5", "-i", main, *small, "-t", "3600", "-c:v", "libx264", "-g", "40", "-bf", "0", "-b:v", "96k",
        "-pix_fmt", "yuv420p", "-movflags", "+faststart", f"{out}/preview.mp4")
    run("-i", main, *small, "-q:v", "6", "-start_number", "0", f"{out}/still%d.jpg")


def make_footage():
    if os.path.exists(f"{DIR}/done"):
        return
    print("making footage, under a minute...", flush=True)
    jobs = [threading.Thread(target=make_camera, args=kv) for kv in CAMERAS.items()]
    [j.start() for j in jobs]
    [j.join() for j in jobs]
    if not all(os.path.exists(f"{DIR}/{c}/still{PERIOD - 2}.jpg") for c in CAMERAS):
        sys.exit("footage is incomplete")
    open(f"{DIR}/done", "w").close()


def segments(cam, after, before):
    now = time.time()
    t = math.floor(after / 10) * 10
    while t < before and t + 10 < now - 5:
        if t + 10 > after and not gap(cam, t):
            busy = sum(moving(cam, s % PERIOD) for s in range(t, t + 10))
            yield {"id": f"{t}", "start_time": float(t), "end_time": float(t + 10), "segment_size": 5.0,
                   "motion": busy * 40 + (t // 10) % 7, "objects": 1 if busy else 0, "duration": 10.0}
        t += 10


def boxes(data):
    at = 0
    while at + 8 <= len(data):
        size, kind = struct.unpack(">I4s", data[at:at + 8])
        yield kind, at, size
        at += size


class Handler(BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"

    def log_message(self, *a):
        pass

    def reply(self, body, kind="application/json", status=200, headers=()):
        if not isinstance(body, bytes):
            body = json.dumps(body).encode()
        self.send_response(status)
        self.send_header("Content-Type", kind)
        self.send_header("Content-Length", str(len(body)))
        for k, v in headers:
            self.send_header(k, v)
        self.end_headers()
        self.wfile.write(body)

    def file(self, path, kind):
        with open(path, "rb") as f:
            self.reply(f.read(), kind)

    def do_POST(self):
        body = json.loads(self.rfile.read(int(self.headers.get("Content-Length", 0))) or b"{}")
        ok = self.path == "/api/login" and f"{body.get('user')}:{body.get('password')}" == ARGS.auth
        self.reply({}, status=200 if ok else 401, headers=[("Set-Cookie", "frigate_token=mock; Path=/; HttpOnly")] if ok else [])

    def do_GET(self):
        if ARGS.delay:
            time.sleep(ARGS.delay / 1000)
        if ARGS.auth and "frigate_token=mock" not in self.headers.get("Cookie", ""):
            return self.reply({"message": "login"}, status=401)
        u = urlparse(self.path)
        q = {k: v[0] for k, v in parse_qs(u.query).items()}
        p = u.path
        if p == "/api/config":
            return self.reply({"cameras": {
                c: {"name": c, "enabled": True, "ui": {"order": i, "dashboard": True}, "detect": {"width": 1920, "height": 1080},
                    "live": {"streams": {c: c}}} for i, c in enumerate(CAMERAS)}})
        if p == "/api/events":
            a, b = float(q["after"]), float(q["before"])
            out = []
            for i, c in enumerate(CAMERAS):
                t = math.floor(a / 150) * 150 - i * 97 % 150
                while t < b:
                    if t >= a and t + 55 < time.time() and not gap(c, t) and (t // 150) % 3 == 0:
                        out.append({"id": f"{t}-{c}", "camera": c, "label": ["person", "car", "dog"][(t // 450) % 3],
                                    "start_time": float(t), "end_time": float(t + 55), "has_clip": True})
                    t += 150
            return self.reply([] if ARGS.no_events else out[: int(q.get("limit", 100))])
        if m := re.fullmatch(r"/api/(\w+)/recordings", p):
            return self.reply(list(segments(m[1], float(q["after"]), float(q["before"]))))
        if m := re.fullmatch(r"/api/preview/(\w+)/start/([\d.]+)/end/([\d.]+)", p):
            a, b, out = float(m[2]), float(m[3]), []
            t = math.floor(a / 3600) * 3600
            while t < b and t + 3600 <= time.time():
                for c in CAMERAS if m[1] == "all" else [m[1]]:
                    out.append({"camera": c, "src": f"/clips/previews/{c}/{t}.mp4", "type": "video/mp4", "start": float(t), "end": float(t + 3600)})
                t += 3600
            return self.reply(out) if out else self.reply({"success": False}, status=404)
        if m := re.fullmatch(r"/api/preview/(\w+)/start/([\d.]+)/end/([\d.]+)/frames", p):
            a, b = int(float(m[2])), int(min(float(m[3]), time.time()))
            a = max(a, int(time.time()) // 3600 * 3600)
            return self.reply([f"preview_{m[1]}-{t}.5.webp" for t in range(a, b, 2)])
        if m := re.fullmatch(r"/api/preview/preview_(\w+)-([\d.]+)\.webp/thumbnail\.webp", p):
            return self.file(f"{DIR}/{m[1]}/still{int(float(m[2])) % PERIOD}.jpg", "image/webp")
        if m := re.fullmatch(r"/clips/previews/(\w+)/\d+\.mp4", p):
            return self.file(f"{DIR}/{m[1]}/preview.mp4", "video/mp4")
        if m := re.fullmatch(r"/vod/(\w+)/start/([\d.]+)/end/([\d.]+)/master\.m3u8", p):
            return self.playlist(m[1], float(m[2]), float(m[3]))
        if m := re.fullmatch(r"/vod/seg/(\w+)/(init\.mp4|seg\d+\.m4s)", p):
            return self.file(f"{DIR}/{m[1]}/{m[2]}", "video/mp4")
        if re.fullmatch(r"/api/(\w+)/recordings/summary", p):
            return self.reply([{"day": time.strftime("%Y-%m-%d", time.localtime(time.time() - d * 86400)), "events": 0, "hours": []} for d in range(9) if d != 5])
        if m := re.fullmatch(r"/api/(\w+)/start/([\d.]+)/end/([\d.]+)/clip\.mp4", p):
            return self.file(f"{DIR}/{m[1]}/preview.mp4", "video/mp4")
        if p == "/live/mse/api/ws":
            return self.live(q["src"])
        self.reply({"message": "not found"}, status=404)

    def playlist(self, cam, a, b):
        segs = [s for s in segments(cam, a, b) if s["end_time"] > a]
        if not segs:
            return self.reply({"success": False}, status=404)
        out = ["#EXTM3U", "#EXT-X-VERSION:7", "#EXT-X-TARGETDURATION:10", "#EXT-X-PLAYLIST-TYPE:VOD",
               f'#EXT-X-MAP:URI="/vod/seg/{cam}/init.mp4"']
        last = None
        for s in segs:
            i = int(s["start_time"]) % PERIOD // 10
            if last is not None and i != last + 1:
                out.append("#EXT-X-DISCONTINUITY")
            last = i
            out += ["#EXTINF:10.000,", f"/vod/seg/{cam}/seg{i}.m4s"]
        self.reply("\n".join(out + ["#EXT-X-ENDLIST", ""]).encode(), "application/vnd.apple.mpegurl")

    def live(self, cam):
        key = self.headers["Sec-WebSocket-Key"] + "258EAFA5-E914-47DA-95CA-C5AB0DC85B11"
        self.send_response(101)
        self.send_header("Upgrade", "websocket")
        self.send_header("Connection", "Upgrade")
        self.send_header("Sec-WebSocket-Accept", base64.b64encode(hashlib.sha1(key.encode()).digest()).decode())
        self.end_headers()
        self.close_connection = True

        def send(op, data):
            n = len(data)
            head = struct.pack(">BB", 0x80 | op, n) if n < 126 else struct.pack(">BBH", 0x80 | op, 126, n) if n < 65536 else struct.pack(">BBQ", 0x80 | op, 127, n)
            self.wfile.write(head + data)
            self.wfile.flush()

        with open(f"{DIR}/{cam}/live.mp4", "rb") as f:
            data = f.read()
        init, frames = b"", []
        for kind, at, size in boxes(data):
            if kind in (b"ftyp", b"moov"):
                init += data[at:at + size]
            elif kind == b"moof":
                start = at
            elif kind == b"mdat":
                frames.append((start, at + size))
        try:
            send(1, json.dumps({"type": "mse", "value": "video/mp4"}).encode())
            send(2, init)
            n = int(time.time() % PERIOD) * 10
            while True:
                wait = (n / 10 - time.time() % PERIOD + PERIOD / 2) % PERIOD - PERIOD / 2
                if wait > 0:
                    time.sleep(wait)
                a, b = frames[n % len(frames)]
                send(2, data[a:b])
                n = (n + 1) % len(frames)
        except OSError:
            pass


if __name__ == "__main__":
    ap = argparse.ArgumentParser()
    ap.add_argument("--port", type=int, default=5055)
    ap.add_argument("--auth", help="user:password; no login when left out")
    ap.add_argument("--delay", type=int, default=0, help="milliseconds added to every request")
    ap.add_argument("--cameras", type=int, default=3, help="more than three repeat the footage under long names")
    ap.add_argument("--no-events", action="store_true", help="as when detection is off")
    ARGS = ap.parse_args()
    make_footage()
    for i in range(3, ARGS.cameras):
        name, like = f"camera_with_a_rather_long_name_{i + 1}", list(CAMERAS)[i % 3]
        CAMERAS[name] = CAMERAS[like]
        if not os.path.exists(f"{DIR}/{name}"):
            os.symlink(f"{DIR}/{like}", f"{DIR}/{name}")
    for name in list(CAMERAS)[ARGS.cameras:]:
        del CAMERAS[name]
    ThreadingHTTPServer.daemon_threads = True
    print(f"mock Frigate on http://localhost:{ARGS.port}", flush=True)
    ThreadingHTTPServer(("127.0.0.1", ARGS.port), Handler).serve_forever()
