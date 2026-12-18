"""One Windows task over inherited pipes. No HTTP listener, config file or desktop executor."""
import asyncio
import json
import re
import sys

from ..providers._http import aclose_all
from ..providers.deepseek import DeepSeekProvider
from ..providers.openai_compatible import OpenAICompatibleProvider
from ..providers.openrouter import OpenRouterProvider
from .window import plan_window


def factory_for(setup):
    if not isinstance(setup, dict) or set(setup) != {"provider", "key", "model"}:
        raise ValueError
    name, key, model = setup["provider"], setup["key"], setup["model"]
    if (not isinstance(model, str) or not re.fullmatch(r"[a-zA-Z0-9._/:@+\-]{1,128}", model)
            or "://" in model or model.startswith("sk-") or not isinstance(key, str) or model == key):
        raise ValueError
    if name in ("DeepSeek", "OpenRouter"):
        if not re.fullmatch(r"[!-~]{1,1024}", key):
            raise ValueError
        if name == "DeepSeek":
            return lambda: DeepSeekProvider(model, key, "https://api.deepseek.com")
        return lambda: OpenRouterProvider(model, key, "https://openrouter.ai/api/v1")
    if name not in ("Ollama", "LmStudio") or key:
        raise ValueError
    port = 11434 if name == "Ollama" else 1234
    return lambda: OpenAICompatibleProvider(model, None, f"http://127.0.0.1:{port}/v1",
                                            vendor=name.lower(), think_off=name == "Ollama")


def read_frame(limit):
    line = sys.stdin.buffer.readline(limit + 1)
    if len(line) > limit or not line.endswith(b"\n"):
        raise ValueError
    return line.decode("utf-8")


class Pipes:
    async def recv(self):
        return await asyncio.to_thread(read_frame, 3_100_001)

    async def send(self, text):
        sys.stdout.buffer.write(text.encode("utf-8") + b"\n")
        sys.stdout.buffer.flush()


async def main():
    factory = factory_for(json.loads(read_frame(8192)))
    try:
        await plan_window(Pipes(), factory, negotiated=True)
    finally:
        await aclose_all()


if __name__ == "__main__":
    try:
        asyncio.run(main())
    except Exception:
        # Never put the request or provider exception in a log or the reply pipe.
        sys.exit(1)
