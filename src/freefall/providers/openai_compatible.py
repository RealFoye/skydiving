"""OpenAI-compatible Chat Completions streaming: Ollama, LM Studio, vLLM, any
server that speaks /v1/chat/completions. OpenRouter subclasses this."""

from __future__ import annotations

from typing import AsyncIterator, Sequence
from urllib.parse import urlsplit

from ..commands import model_space
from ..config import _is_loopback
from ..redact import redact
from ._http import sse_json
from .base import Frame, Message, ProviderError, StreamTiming, ToolSpec

OLLAMA_PORT = 11434
# Thinking off on Ollama. /v1/chat/completions reads `reasoning_effort`
# ("none" turns thinking off; GPT-OSS maps it to "low"); the native /api/chat
# reads `think`. Ollama ignores fields it does not know, so both are sent and
# whichever this Ollama version reads takes effect.
OLLAMA_THINK_OFF = {"reasoning_effort": "none", "think": False}


def build_payload(model: str, messages: list[Message], images: Sequence[Frame], max_tokens: int) -> dict:
    out: list[dict] = [{"role": m.role, "content": m.content} for m in messages]
    if images:
        if not out or out[-1]["role"] != "user":
            out.append({"role": "user", "content": ""})
        text = out[-1]["content"]
        parts: list[dict] = [{"type": "image_url", "image_url": {"url": f.data_url()}} for f in images]
        if text:
            parts.append({"type": "text", "text": text})
        out[-1]["content"] = parts
    return {
        "model": model,
        "messages": out,
        "stream": True,
        "max_tokens": max_tokens,
        "temperature": 0.2,
        "stream_options": {"include_usage": True},
    }


class OpenAICompatibleProvider:
    requires_stream_completion = False
    supports_images = True
    supports_audio_in = False
    supports_thinking_override = True
    vendor = "openai-compatible"

    def __init__(
        self, model: str, api_key: str | None, base_url: str, vendor: str | None = None, think_off: bool = False
    ):
        if vendor:
            self.vendor = vendor
        # Ollama thinking models spend seconds thinking before the first
        # command line; off unless config keeps it on (is_ollama, create).
        self.think_off = think_off
        self.model = model
        self.name = f"{self.vendor}:{model}"
        self._key = api_key
        self.base_url = base_url
        self.timing = StreamTiming()
        # One endpoint, many vendors' models: Gemini models (e.g. OpenRouter's
        # google/gemini-*) point on a 0-1000 grid, the rest in pixels.
        self.coordinate_space = model_space(model)

    def headers(self) -> dict[str, str]:
        h = {"content-type": "application/json"}
        if self._key:
            h["authorization"] = f"Bearer {self._key}"
        return h

    def payload(
        self,
        messages: list[Message],
        images: Sequence[Frame],
        max_tokens: int,
        *,
        thinking: str | None = None,
    ) -> dict:
        p = build_payload(self.model, messages, images, max_tokens)
        if self.think_off:
            if thinking == "low":
                p["reasoning_effort"] = "low"
                p["think"] = True
            else:
                p.update(OLLAMA_THINK_OFF)
        return p

    async def stream(
        self,
        messages: list[Message],
        *,
        images: Sequence[Frame] = (),
        tools: Sequence[ToolSpec] = (),
        max_tokens: int = 800,
        thinking: str | None = None,
    ) -> AsyncIterator[str]:
        if not self.base_url:
            raise ProviderError(f"no base URL for {self.vendor}")
        active_thinking = thinking
        while True:
            self.timing = StreamTiming()
            yielded = False
            try:
                async for ev in sse_json(
                    f"{self.base_url}/chat/completions",
                    headers=self.headers(),
                    payload=self.payload(messages, images, max_tokens, thinking=active_thinking),
                    timing=self.timing,
                    base_url=self.base_url,
                ):
                    if "error" in ev:
                        err = ev["error"]
                        msg = err.get("message", "") if isinstance(err, dict) else str(err)
                        raise ProviderError(f"{self.vendor} error: {redact(msg)[:200]}")
                    for choice in ev.get("choices") or []:
                        text = (choice.get("delta") or {}).get("content")
                        if text:
                            self.timing.mark_token()
                            yielded = True
                            yield text
                    usage = ev.get("usage")
                    if usage:
                        self.timing.input_tokens = usage.get("prompt_tokens")
                        self.timing.output_tokens = usage.get("completion_tokens")
                        details = usage.get("prompt_tokens_details") or {}
                        if isinstance(details, dict):
                            self.timing.cache_read_tokens = details.get("cached_tokens")
            except ProviderError as exc:
                if active_thinking == "low" and not yielded and "HTTP 400" in str(exc):
                    active_thinking = None
                    continue
                raise
            self.timing.mark_done()
            return


def is_ollama(vendor: str, base_url: str) -> bool:
    """The `ollama:` spec, or any compatible spec at Ollama's port on this Mac."""
    if vendor == "ollama":
        return True
    try:
        parts = urlsplit(base_url)
        return parts.port == OLLAMA_PORT and _is_loopback(parts.hostname)
    except ValueError:
        return False


def create(model: str, config, vendor: str = "openai-compatible") -> OpenAICompatibleProvider:
    key_vendor = vendor if vendor in config.key_envs else "openai-compatible"
    base_url = config.base_url(vendor)
    think_off = is_ollama(vendor, base_url) and not config.ollama_think(model)
    return OpenAICompatibleProvider(model, config.api_key(key_vendor), base_url, vendor=vendor, think_off=think_off)
