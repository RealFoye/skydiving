"""The real brain with the scripted fake model, for client tests.

Listens on a free loopback port, prints `PORT <n>`, and serves until stdin
closes. No model, no key, no network beyond 127.0.0.1; the task store is in
memory and nothing is written outside --data-dir.

    python clients/scripts/fake_brain.py --data-dir .scratch/fake-brain
"""

import argparse
import asyncio
import sys

from websockets.asyncio.server import serve

from freefall.config import Config
from freefall.server import Hub


async def main(args) -> None:
    cfg = Config(provider=args.provider, decider="fake", stt="fake:search", data_dir=args.data_dir)
    hub = Hub(cfg)
    async def dispatch(ws):
        if args.window_protocol is not None:
            assert ws.request.path == "/v1/window"
            assert ws.request.headers.get("X-Skydiving-Window") == "2"
            if args.window_protocol == "1":
                # Emulate the old service which didn't recognize either header.
                # Its decoder still rejects any unknown observation fields.
                del ws.request.headers["X-Skydiving-Window"]
                if "X-Skydiving-Window-Features" in ws.request.headers:
                    del ws.request.headers["X-Skydiving-Window-Features"]
            elif args.window_protocol == "2":
                # Emulate a v2 service before gestures/recovery feature negotiation.
                if "X-Skydiving-Window-Features" in ws.request.headers:
                    del ws.request.headers["X-Skydiving-Window-Features"]
        await hub.websocket(ws)

    async with serve(dispatch, "127.0.0.1", 0, max_size=8 << 20, origins=[None]) as server:
        port = server.sockets[0].getsockname()[1]
        print(f"PORT {port}", flush=True)
        await asyncio.get_running_loop().run_in_executor(None, sys.stdin.read)


if __name__ == "__main__":
    ap = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    ap.add_argument("--provider", default="fake:demo")
    ap.add_argument("--data-dir", required=True)
    ap.add_argument("--window-protocol", choices=("1", "2", "3"))
    asyncio.run(main(ap.parse_args()))
