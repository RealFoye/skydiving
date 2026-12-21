"""Anthropic Messages API (streaming SSE) over httpx."""

from __future__ import annotations

from typing import AsyncIterator, Sequence

from ._http import sse_json
from .base import Frame, Message, ProviderError, StreamTiming, ToolSpec

API_VERSION = "2023-06-01"


CACHE_SYSTEM_MIN_CHARS = 1024


def build_payload(
    model: str,
    messages: list[Message],
    images: Sequence[Frame],
    max_tokens: int,
    *,
    thinking: str | None = None,
) -> dict:
    system = "\n\n".join(m.content for m in messages if m.role == "system")
    convo: list[dict] = []
    for m in messages:
        if m.role == "system":
            continue
        convo.append({"role": m.role, "content": [{"type": "text", "text": m.content}]})
    if images:
        if not convo or convo[-1]["role"] != "user":
            convo.append({"role": "user", "content": []})
        blocks = [
            {"type": "image", "source": {"type": "base64", "media_type": f.mime, "data": f.b64()}} for f in images
        ]
        # Images before the text of the last user turn, as Anthropic recommends.
        convo[-1]["content"] = blocks + convo[-1]["content"]
    payload: dict = {"model": model, "max_tokens": max_tokens, "messages": convo, "stream": True}
    if system:
        if len(system) >= CACHE_SYSTEM_MIN_CHARS:
            payload["system"] = [{"type": "text", "text": system, "cache_control": {"type": "ephemeral"}}]
        else:
            payload["system"] = system
    if thinking == "low" and max_tokens >= 2048:
        payload["thinking"] = {"type": "enabled", "budget_tokens": 1024}
    return payload


class AnthropicProvider:
    requires_stream_completion = False
    supports_images = True
    supports_audio_in = False
    supports_thinking_override = True

    def __init__(self, model: str, api_key: str | None, base_url: str):
        self.model = model
        self.name = f"anthropic:{model}"
        self._key = api_key
        self.base_url = base_url
        self._thinking_disabled = False
        self.timing = StreamTiming()

    async def stream(
        self,
        messages: list[Message],
        *,
        images: Sequence[Frame] = (),
        tools: Sequence[ToolSpec] = (),
        max_tokens: int = 800,
        thinking: str | None = None,
    ) -> AsyncIterator[str]:
        if not self._key:
            raise ProviderError("no Anthropic API key (set ANTHROPIC_API_KEY)")
        headers = {"x-api-key": self._key, "anthropic-version": API_VERSION, "content-type": "application/json"}
        use_thinking = thinking == "low" and max_tokens >= 2048 and not self._thinking_disabled
        while True:
            self.timing = StreamTiming()
            payload = build_payload(
                self.model,
                messages,
                images,
                max_tokens,
                thinking="low" if use_thinking else None,
            )
            yielded = False
            try:
                async for ev in sse_json(
                    f"{self.base_url}/messages",
                    headers=headers,
                    payload=payload,
                    timing=self.timing,
                    base_url=self.base_url,
                ):
                    kind = ev.get("type")
                    if kind == "content_block_delta":
                        delta = ev.get("delta", {})
                        text = delta.get("text") if delta.get("type") == "text_delta" else None
                        if text:
                            self.timing.mark_token()
                            yielded = True
                            yield text
                    elif kind == "message_start":
                        usage = ev.get("message", {}).get("usage", {})
                        self.timing.input_tokens = usage.get("input_tokens")
                        self.timing.cache_read_tokens = usage.get("cache_read_input_tokens")
                        self.timing.cache_creation_tokens = usage.get("cache_creation_input_tokens")
                    elif kind == "message_delta":
                        self.timing.output_tokens = ev.get("usage", {}).get("output_tokens")
                    elif kind == "error":
                        raise ProviderError(f"Anthropic error: {ev.get('error', {}).get('type', 'unknown')}")
                    elif kind == "message_stop":
                        self.timing.mark_done()
                        return
                raise ProviderError("Anthropic stream ended before message_stop")
            except ProviderError as exc:
                if use_thinking and not yielded and "HTTP 400" in str(exc):
                    self._thinking_disabled = True
                    use_thinking = False
                    continue
                raise


def create(model: str, config) -> AnthropicProvider:
    return AnthropicProvider(model, config.api_key("anthropic"), config.base_url("anthropic"))
