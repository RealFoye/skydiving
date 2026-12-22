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


def factory_for(setup, *, text_only=True):
    if not isinstance(setup, dict) or set(setup) != {"provider", "key", "model"}:
        raise ValueError
    name, key, model = setup["provider"], setup["key"], setup["model"]
    if name == "ChatGPT" and key == model == "":
        from ..providers import chatgpt, plan_login
        path = chatgpt.find_codex()
        if not path:
            raise ValueError
        return lambda: chatgpt.ChatGPTProvider(
            codex_bin=path, text_only=text_only, workdir=str(plan_login.root() / "work"))
    if (not isinstance(model, str) or not re.fullmatch(r"[a-zA-Z0-9._/:@+\-]{1,128}", model)
            or "://" in model or model.startswith("sk-") or not isinstance(key, str) or model == key):
        raise ValueError
    if name in ("OpenAI", "DeepSeek", "Qwen", "Doubao", "OpenRouter"):
        if not re.fullmatch(r"[!-~]{1,1024}", key):
            raise ValueError
        if name == "DeepSeek":
            return lambda: DeepSeekProvider(model, key, "https://api.deepseek.com")
        if name == "OpenRouter":
            return lambda: OpenRouterProvider(model, key, "https://openrouter.ai/api/v1")
        endpoints = {
            "OpenAI": ("https://api.openai.com/v1", "openai"),
            "Qwen": ("https://dashscope.aliyuncs.com/compatible-mode/v1", "qwen"),
            "Doubao": ("https://ark.cn-beijing.volces.com/api/v3", "doubao"),
        }
        base_url, vendor = endpoints[name]
        return lambda: OpenAICompatibleProvider(model, key, base_url, vendor=vendor)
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


async def write_documents(pipes):
    from ..types import Message
    setup = json.loads(read_frame(8192))
    if setup != {"provider": "ChatGPT", "key": "", "model": ""}:
        raise ValueError
    factory = factory_for(setup)
    await pipes.send('{"id":0,"result":{"Ok":"writer-v1"}}')
    prompt = ("Write only the requested document body in the user's language. "
              "Never operate apps or claim to have saved or sent anything. No markdown fences.")
    index = 0
    while True:
        request = json.loads(await pipes.recv())
        index += 1
        instruction = request["instruction"]
        if request["id"] != index or not isinstance(instruction, str) or not 0 < len(instruction) <= 2000:
            raise ValueError
        body = ""
        try:
            async with asyncio.timeout(52):
                async for part in factory().stream([Message("system", prompt), Message("user", instruction)]):
                    body += part
            body = body.strip().replace("\r\n", "\n")
            if not 0 < len(body) <= 8000 or any(c < " " and c not in "\n\t" for c in body):
                raise ValueError
            result = {"Ok": body}
        except Exception:
            result = {"Err": "Failed"}
        await pipes.send(json.dumps({"id": index, "result": result}, ensure_ascii=False))


async def main():
    from ..providers.chatgpt import close_all
    try:
        if sys.argv[1:] == ["writer"]:
            await write_documents(Pipes())
        elif sys.argv[1:] == ["session"]:
            from .window_session import run_session

            setup = json.loads(read_frame(8192))
            if not isinstance(setup, dict):
                raise ValueError
            pictures = setup.pop("pictures")
            await run_session(factory_for(setup, text_only=not pictures), pictures)
        elif sys.argv[1:] == ["desktop"]:
            from .desktop_session import run_desktop_session

            setup = json.loads(read_frame(8192))
            if not isinstance(setup, dict):
                raise ValueError
            pictures = setup.pop("pictures", True)
            if type(pictures) is not bool:
                raise ValueError
            await run_desktop_session(factory_for(setup, text_only=not pictures), pictures=pictures)
        else:
            raw_setup = json.loads(read_frame(8192))
            if not isinstance(raw_setup, dict):
                raise ValueError
            features = raw_setup.pop("features", None)
            if features is None:
                gestures = recovery = False
            else:
                if (not isinstance(features, list) or not set(features) <= {"gestures", "recovery"}
                        or len(features) != len(set(features))):
                    raise ValueError
                gestures = "gestures" in features
                recovery = "recovery" in features
            factory = factory_for(raw_setup)
            await plan_window(Pipes(), factory, negotiated=True, gestures=gestures, recovery=recovery)
    finally:
        await close_all()
        await aclose_all()


if __name__ == "__main__":
    try:
        asyncio.run(main())
    except Exception:
        # Never put the request or provider exception in a log or the reply pipe.
        sys.exit(1)
