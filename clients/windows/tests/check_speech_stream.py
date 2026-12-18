"""Offline Speech.exe smoke test. Use a generated 8–25 s Mandarin WAV, never a microphone."""
import json
import subprocess
import sys
import threading
import time
import wave
from pathlib import Path


def check(helper, fixture):
    with wave.open(str(fixture), "rb") as wav:
        assert (wav.getnchannels(), wav.getsampwidth(), wav.getframerate()) == (1, 2, 16000)
        assert 8 * 16000 <= wav.getnframes() <= 25 * 16000
        pcm = wav.readframes(wav.getnframes())

    def run(args, data):
        return subprocess.run([helper, *args], input=data, capture_output=True, timeout=90)

    rows = []
    with subprocess.Popen([helper, "--stream"], stdin=subprocess.PIPE, stdout=subprocess.PIPE,
                          stderr=subprocess.PIPE) as proc:
        start = time.monotonic()

        def read():
            for line in proc.stdout:
                rows.append((time.monotonic() - start, line))

        reader = threading.Thread(target=read, daemon=True)
        reader.start()
        try:
            for offset in range(0, len(pcm), 3200):
                proc.stdin.write(pcm[offset:offset + 3200])
                proc.stdin.flush()
                time.sleep(0.1)
            eof = time.monotonic() - start
            proc.stdin.close()
            assert proc.wait(timeout=90) == 0
            reader.join(timeout=5)
            assert not reader.is_alive() and not proc.stderr.read()
        finally:
            if proc.poll() is None:
                proc.kill()

    # Timing and counts only. Do not expose the transcript in CI logs.
    assert len(rows) >= 2 and rows[0][0] < eof <= rows[-1][0]
    for _, raw in rows[:-1]:
        obj = json.loads(raw)
        assert list(obj) == ["partial"] and isinstance(obj["partial"], str) and obj["partial"]
    result = json.loads(rows[-1][1])
    assert list(result) == ["final"] and result["final"]
    classic = run([], pcm)
    assert classic.returncode == 0 and classic.stdout.decode() == result["final"]
    assert run(["--bogus"], b"").returncode == 2
    for data in (b"", bytes(32000), pcm + b"x", bytes(960002)):
        bad = run(["--stream"], data)
        assert bad.returncode == 4 and b'"final"' not in bad.stdout
    print(f"7/7 checks passed. {len(rows)-1} previews, first {rows[0][0]:.3f}s, "
          f"EOF {eof:.3f}s, final {rows[-1][0]:.3f}s.")


if __name__ == "__main__":
    check(*map(Path, sys.argv[1:]))
