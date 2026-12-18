"""Exercise the actual Windows writing service against a disposable local model.

Run with the path to Skydiving.exe, or a compatible launcher followed by
the Windows path. No key or real model. Bind before spawning the child.
"""
import argparse
import json
import subprocess
import threading
from http.server import BaseHTTPRequestHandler, HTTPServer
from queue import Queue


def verify(command):
    calls = Queue()

    class Handler(BaseHTTPRequestHandler):
        def log_message(self, *args):
            pass

        def do_POST(self):
            body = json.loads(self.rfile.read(int(self.headers["Content-Length"])))
            calls.put((self.path, self.headers.get("Authorization"), body))
            instruction = body["messages"][1]["content"]
            code = {"redirect": 307, "invalid": 401, "limit": 429}.get(instruction, 200)
            finish = "length" if instruction == "truncated" else "stop"
            text = "虚构正文 🌱\nclick 1 2" if code == 200 else "do not display"
            payload = json.dumps({"choices": [{"finish_reason": finish, "message": {"content": text}}]},
                                 ensure_ascii=False).encode()
            self.send_response(code)
            if code == 307:
                self.send_header("Location", "/unexpected")
            self.send_header("Content-Type", "application/json")
            self.send_header("Content-Length", str(len(payload)))
            self.end_headers()
            self.wfile.write(payload)

    class Isolated(HTTPServer):
        allow_reuse_address = False

    for provider, port in [("Ollama", 11434), ("LmStudio", 1234)]:
        try:
            http = Isolated(("127.0.0.1", port), Handler)
        except OSError:
            continue
        break
    else:
        raise SystemExit("Both local test ports in use. No service contacted.")

    with http:
        listener = threading.Thread(target=http.serve_forever, daemon=True)
        listener.start()
        instructions = ["虚构要求🌱", "invalid", "limit", "truncated", "redirect"]
        frames = [{"provider": provider, "model": "fixture-model", "key": ""}]
        frames.extend({"id": i, "instruction": s} for i, s in enumerate(instructions, 1))
        data = b"".join(json.dumps(item).encode() + b"\n" for item in frames)
        try:
            completed = subprocess.run([*command, "--writing-service"], input=data,
                                       capture_output=True, timeout=45, check=True)
        finally:
            http.shutdown()
            listener.join(timeout=2)
        replies = [json.loads(line) for line in completed.stdout.splitlines() if line.strip()]
        assert replies == [
            {"id": 0, "result": {"Ok": "writer-v1"}},
            {"id": 1, "result": {"Ok": "虚构正文 🌱\nclick 1 2"}},
            {"id": 2, "result": {"Err": "Access"}},
            {"id": 3, "result": {"Err": "Limit"}},
            {"id": 4, "result": {"Err": "Incomplete"}},
            {"id": 5, "result": {"Err": "Network"}},
        ], replies
        assert calls.qsize() == len(instructions)
        for instruction in instructions:
            path, auth, request = calls.get_nowait()
            assert path == "/v1/chat/completions" and auth is None
            assert request["model"] == "fixture-model" and request["stream"] is False
            assert len(request["messages"]) == 2 and "tools" not in request
            assert request["messages"][1] == {"role": "user", "content": instruction}
        print("Windows service / private pipes / WinHTTP / loopback fake model / 5 cases OK")


if __name__ == "__main__":
    parser = argparse.ArgumentParser()
    parser.add_argument("command", nargs=argparse.REMAINDER)
    verify(parser.parse_args().command)
