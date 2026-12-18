"""Run a Windows planner integration test with a local HTTP stub and a synthetic JPEG."""
import base64
import io
import json
import os
import subprocess
import sys
import threading
from http.server import BaseHTTPRequestHandler, HTTPServer
from pathlib import Path

from PIL import Image


def check(command):
    img = io.BytesIO()
    Image.new("RGB", (8, 8), "teal").save(img, "JPEG")
    fixture = img.getvalue()
    received = []
    answers = [
        {"op": "fill", "id": 1, "text": "周五"},
        {"op": "click", "id": 1},
        {"op": "click", "id": 2},
        {"op": "guide", "id": 2, "text": "右边"},
        {"op": "click", "id": 2},
    ]

    class Isolated(HTTPServer):
        allow_reuse_address = False

    class Handler(BaseHTTPRequestHandler):
        def log_message(self, *_):
            pass

        def do_POST(self):
            body = json.loads(self.rfile.read(int(self.headers["Content-Length"])))
            index = len(received)
            received.append((self.path, self.headers.get("Authorization"), body))
            reply = json.dumps({"choices": [{"finish_reason": "stop", "message": {
                "content": json.dumps(answers[index], ensure_ascii=False)}}]}).encode()
            self.send_response(200)
            self.send_header("Content-Type", "application/json")
            self.send_header("Content-Length", str(len(reply)))
            self.end_headers()
            self.wfile.write(reply)

    for port in [11434, 1234]:
        try:
            server = Isolated(("127.0.0.1", port), Handler)
        except OSError:
            continue
        break
    else:
        raise SystemExit("No isolated port available")

    # A caller-supplied temporary path and its Windows spelling in a test bottle.
    scratch = Path(os.environ["SKYDIVING_FIXTURE_LOCAL"])
    with server:
        with scratch.open("xb") as out:
            out.write(fixture)
        thread = threading.Thread(target=server.serve_forever, daemon=True)
        thread.start()
        try:
            subprocess.run([*command, "--ignored", "--exact", "planner_over_local_winhttp"],
                           timeout=60, check=True, env={**os.environ, "SKYDIVING_FIXTURE_PORT": str(port)})
        finally:
            server.shutdown()
            thread.join(timeout=2)
            scratch.unlink()
    assert len(received) == 5
    for i, (path, auth, body) in enumerate(received):
        assert path == "/v1/chat/completions" and not auth and body["model"] == "fixture-model"
        assert "never-export" not in json.dumps(body)
        msg = body["messages"][1]["content"]
        if i < 3:
            assert isinstance(msg, str) and len(json.loads(msg)["history"]) == i
            allowed = [{"fill": [1], "click": [2]}, {"click": [1]}, {}][i]
            assert json.loads(msg)["capabilities"] == {"guide": [1, 2], **allowed}
        else:
            assert json.loads(msg[0]["text"])["mode"] == "guide"
            assert json.loads(msg[0]["text"])["capabilities"] == {"guide": [1, 2]}
            assert base64.b64decode(msg[1]["image_url"]["url"].split(",")[1], validate=True) == fixture
    print("Planner verified: 5 requests, reordered controls, repeat refusal, image, guide and cancellation.")


if __name__ == "__main__":
    check(sys.argv[1:])
