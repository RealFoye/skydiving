"""Drive the packaged Python worker over real pipes with a synthetic local model.

Run against the planner_http test executable with its own staged brain. No
API key, capture, microphone, UI automation or real browser is involved.
"""

import json
import os
import subprocess
import sys
import tempfile
import threading
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path

from PIL import Image, ImageDraw


def check(exe):
    calls = []
    paths = [((40, 80), (85, 35), (130, 80)), ((85, 35), (85, 120))]

    class Stub(BaseHTTPRequestHandler):
        def log_message(self, *_):
            pass

        def do_POST(self):
            assert self.path == "/v1/chat/completions" and not self.headers.get("Authorization")
            data = json.loads(self.rfile.read(int(self.headers["Content-Length"])))
            assert data["model"] == "fixture-model" and data["stream"]
            prompt = json.dumps(data["messages"], ensure_ascii=False)
            assert "a73b" * 8 not in prompt
            if "在空白框填入关键词" in prompt:
                assert "data:image" not in prompt
                if not calls:
                    calls.append("question")
                    reply = 'say "要输入哪一个词？"\npress #1'
                else:
                    assert "蓝风筝" in prompt and "更新的输入框" in prompt
                    calls.append("answer")
                    reply = 'type #1 "蓝风筝"\ndone "filled"'
            elif "查一下新馆哪一年开放" in prompt:
                assert "data:image" not in prompt and "verbatim excerpt" in prompt
                calls.append("source")
                reply = 'done "2009 | Year of opening: 2009"'
            else:
                assert "在当前画布上画一棵树" in prompt and "data:image" in prompt
                calls.append("paint")
                reply = "\n".join("penpath " + " ".join(f"{x} {y}" for x, y in path) for path in paths)
                reply += '\ndone "drawing"'
            stream = {"choices": [{"delta": {"content": reply + "\n"}}]}
            body = ("data: " + json.dumps(stream) + "\n\ndata: [DONE]\n\n").encode()
            self.send_response(200)
            self.send_header("Content-Type", "text/event-stream")
            self.send_header("Content-Length", str(len(body)))
            self.end_headers()
            self.wfile.write(body)

    class Server(ThreadingHTTPServer):
        allow_reuse_address = False

    for port in [11434, 1234]:
        try:
            server = Server(("127.0.0.1", port), Stub)
            break
        except OSError:
            continue
    else:
        raise SystemExit("No isolated fixture port available")
    with server, tempfile.TemporaryDirectory() as tmp:
        canvas = Image.new("RGB", (240, 170), "white")
        canvas.save(Path(tmp, "0.jpg"), quality=96)
        for index, path in enumerate(paths, 1):
            ImageDraw.Draw(canvas).line(path, fill="black", width=3)
            canvas.save(Path(tmp, f"{index}.jpg"), quality=96)
        thread = threading.Thread(target=server.serve_forever, daemon=True)
        thread.start()
        try:
            env = {**os.environ, "SKYDIVING_FIXTURE_PORT": str(port), "SKYDIVING_FIXTURE_FRAMES": tmp}
            subprocess.run([exe, "--ignored", "--exact", "portable_user_workflows"], env=env, timeout=90, check=True)
        finally:
            server.shutdown()
            thread.join(timeout=3)
    assert calls == ["question", "answer", "source", "paint"], calls
    print("Three packaged workflows verified. Four model calls, one answer, one source and two stroke receipts.")


if __name__ == "__main__":
    check(sys.argv[1])
