"""Run the packaged scheduler on Windows against a synthetic loopback provider."""
import json
import os
import subprocess
import sys
import threading
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer


def check(command):
    parts = ["先写主题，", "同时写提醒，", "再把两者合并，", "然后填入标题"]
    together = threading.Barrier(2)
    seen = []

    class Stub(BaseHTTPRequestHandler):
        def log_message(self, *_):
            pass

        def do_POST(self):
            assert self.path == "/v1/chat/completions" and not self.headers.get("Authorization")
            body = json.loads(self.rfile.read(int(self.headers["Content-Length"])))
            assert body["stream"] and body["model"] == "fixture-model"
            text = body["messages"][1]["content"]
            assert "not-shared" not in text
            if text == "".join(parts):
                seen.append("plan")
                reply = [dict(text=p, kind=k, needs=d)
                         for p, k, d in zip(parts, ["think", "think", "think", "act"], [[], [], [1, 2], [3]])]
            else:
                obj = json.loads(text)
                if "step" in obj:
                    i = parts.index(obj["step"])
                    seen.append(str(i))
                    if i < 2:
                        together.wait(timeout=12)
                    else:
                        assert obj["inputs"] == {"1": "春游", "2": "请带水"}
                    reply = {"ok": True, "value": ["春游", "请带水", "春游请带水"][i]}
                elif not obj["history"]:
                    assert obj["preparation"] == "春游请带水" and obj["capabilities"]["fill"] == [1]
                    seen.append("fill")
                    reply = {"op": "fill", "id": 1, "text": obj["preparation"]}
                else:
                    assert "fill" not in obj["capabilities"]
                    seen.append("finish")
                    reply = {"op": "finish", "text": "已核对"}
            msg = {"choices": [{"delta": {"content": json.dumps(reply, ensure_ascii=False)}}]}
            result = ("data: " + json.dumps(msg) + "\n\ndata: [DONE]\n\n").encode()
            self.send_response(200)
            self.send_header("Content-Type", "text/event-stream")
            self.send_header("Content-Length", str(len(result)))
            self.end_headers()
            self.wfile.write(result)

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
    with server:
        thread = threading.Thread(target=server.serve_forever, daemon=True)
        thread.start()
        try:
            subprocess.run([*command, "--ignored", "--exact", "portable_planner_uses_shared_scheduler"],
                           timeout=95, check=True, env={**os.environ, "SKYDIVING_FIXTURE_PORT": str(port)})
        finally:
            server.shutdown()
            thread.join(timeout=2)
    assert seen[0] == "plan" and set(seen[1:3]) == {"0", "1"} and seen[3:] == ["2", "fill", "finish"]
    print("Verified private pipes, overlapping analysis, ordered merge, proposal, receipt and cancellation.")


if __name__ == "__main__":
    check(sys.argv[1:])
