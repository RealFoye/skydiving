"""No system input, screenshots, user configuration or external endpoint."""
import json
import os
import subprocess
import sys
import tempfile
import threading
import time
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path

from PIL import Image


def check(command):
    replies = ['type #1 "纸飞机"', 'point #1 "搜索"', 'press #2']
    seen = []
    concurrent = {"LaneAlpha": "press #2", "LaneBeta": 'type #1 "青竹"', "LaneGamma": 'type #1 "银杏"'}
    overlap = threading.Barrier(3, timeout=20)
    parallel = []
    extras = []

    class Stub(BaseHTTPRequestHandler):
        def log_message(self, *_):
            pass

        def do_POST(self):
            assert self.path == "/v1/chat/completions" and not self.headers.get("Authorization")
            body = json.loads(self.rfile.read(int(self.headers["Content-Length"])))
            assert body["stream"] and body["model"] == "fixture-model"
            prompt = json.dumps(body["messages"], ensure_ascii=False)
            assert "搜索" in prompt and "Delete" in prompt
            markers = [name for name in concurrent if name in prompt]
            if "SteerChange" in prompt:
                assert "SteerOriginal" in prompt and "data:image" not in prompt
                extras.append("revision")
                reply = 'type #1 "蓝色"'
            elif "SteerOriginal" in prompt:
                time.sleep(1.5)
                reply = 'type #1 "橙色"'
            elif "GuideShapes" in prompt:
                assert "data:image" not in prompt
                extras.append("guide")
                reply = "box #1"
            elif markers:
                marker, = markers
                i = list(concurrent).index(marker) + 1
                assert f"Fixture{i}.exe" in prompt and "data:image" not in prompt
                assert "0f279156-925a-4c50-9ae3-7f0b7486bc45" not in prompt and "-827-333" not in prompt
                parallel.append(marker)
                overlap.wait()
                reply = concurrent[marker]
            else:
                i = len(seen)
                assert i < len(replies)
                assert ("data:image" in prompt) == (i == 1)
                seen.append(i)
                reply = replies[i]
            msg = {"choices": [{"delta": {"content": reply + '\ndone "完成"\n'}}]}
            result = ("data: " + json.dumps(msg) + "\n\ndata: [DONE]\n\n").encode()
            self.send_response(200)
            self.send_header("Content-Type", "text/event-stream")
            self.send_header("Content-Length", str(len(result)))
            try:
                self.end_headers()
                self.wfile.write(result)
            except (BrokenPipeError, ConnectionResetError, ConnectionAbortedError):
                if "SteerOriginal" not in prompt or "SteerChange" in prompt:
                    raise

    class Server(ThreadingHTTPServer):
        allow_reuse_address = False

    for port in [11434, 1234]:
        try:
            server = Server(("127.0.0.1", port), Stub)
        except OSError:
            continue
        break
    else:
        raise SystemExit("No isolated port available")
    with server, tempfile.TemporaryDirectory() as folder:
        path = Path(folder) / "session.jpg"
        Image.new("RGB", (128, 96), "white").save(path)
        thread = threading.Thread(target=server.serve_forever, daemon=True)
        thread.start()
        try:
            env = {**os.environ, "SKYDIVING_FIXTURE_PORT": str(port), "SKYDIVING_FIXTURE_IMAGE": str(path),
                   "SKYDIVING_FIXTURE_STEER": "1", "SKYDIVING_FIXTURE_GUIDE": "1"}
            for test in ("portable_private_v1_session", "portable_guide_shapes"):
                subprocess.run([*command, "--ignored", "--exact", test], timeout=90, check=True, env=env)
        finally:
            server.shutdown()
            thread.join(timeout=2)
    assert seen == [0, 1, 2]
    assert sorted(parallel) == sorted(concurrent)
    assert extras == ["revision", "guide"], extras
    print("Confirmed a fresh-frame correction and an element-bound Guide annotation.")
    print("Three isolated workers overlapped. Review and pause stayed independent.")
    print("Verified private v1 controls, guide with synthetic JPEG, and exact review + acknowledgement.")


if __name__ == "__main__":
    check(sys.argv[1:])
