"""Stream text commands from the OpenAI Responses SSE endpoint."""

import base64
import json
import os
from dataclasses import asdict

import httpx

from .base import Frame, Message, ProviderError, StreamTiming


def image_part(frame: Frame):
    data = base64.b64encode(frame.jpeg).decode("ascii")
    return {"type": "input_image", "image_url": "data:image/jpeg;base64," + data}


def inputs(messages, images):
    items = [{"role": m.role, "content": m.content} for m in messages]
    if images:
        if not items or items[-1]["role"] != "user":
            items.append({"role": "user", "content": ""})
        text = items[-1]["content"]
        parts = [{"type": "input_text", "text": text}] if text else []
        items[-1]["content"] = parts + [image_part(f) for f in images]
    return items


class OpenAIResponses:
    supports_images = True
    supports_audio_in = False
    supports_thinking_override = True
    supports_cache_key = True

    def __init__(self, model="gpt-6-luna", *, api_key=None, base_url="https://api.openai.com/v1"):
        self.model = model
        self.name = f"openai:{model}"
        self.api_key = api_key
        self.base_url = base_url.rstrip("/")
        self._reasoning_disabled = False

    async def stream(
        self,
        messages: list[Message],
        *,
        images=(),
        tools=(),
        max_tokens=800,
        thinking: str | None = None,
        cache_key: str | None = None,
    ):
        key = self.api_key or os.environ.get("OPENAI_API_KEY")
        if not key:
            raise ProviderError("no OpenAI API key (set OPENAI_API_KEY)")
        use_reasoning = thinking == "low" and not self._reasoning_disabled
        while True:
            self.timing = StreamTiming()
            body = {
                "model": self.model,
                "input": inputs(messages, images),
                "stream": True,
                "store": False,
                "max_output_tokens": max_tokens,
            }
            if tools:
                body["tools"] = [{"type": "function", **asdict(t)} for t in tools]
            if cache_key:
                body["prompt_cache_key"] = cache_key
            if use_reasoning:
                body["reasoning"] = {"effort": "low"}
            async with httpx.AsyncClient(timeout=60) as client:
                async with client.stream(
                    "POST",
                    f"{self.base_url}/responses",
                    headers={"Authorization": f"Bearer {key}"},
                    json=body,
                ) as response:
                    self.timing.mark_headers()
                    if not response.is_success:
                        if response.status_code == 400 and use_reasoning:
                            self._reasoning_disabled = True
                            use_reasoning = False
                            continue
                        raise ProviderError(f"OpenAI Responses: HTTP {response.status_code}")
                    async for line in response.aiter_lines():
                        if not line.startswith("data:"):
                            continue
                        data = line[5:].strip()
                        if data == "[DONE]":
                            self.timing.mark_done()
                            return
                        event = json.loads(data)
                        kind = event["type"]
                        if kind == "response.output_text.delta":
                            self.timing.mark_token()
                            yield event["delta"]
                        elif kind == "response.completed":
                            self.timing.mark_done()
                            usage = event["response"].get("usage") or {}
                            self.timing.input_tokens = usage.get("input_tokens")
                            self.timing.output_tokens = usage.get("output_tokens")
                            details = usage.get("input_tokens_details") or {}
                            if isinstance(details, dict):
                                self.timing.cache_read_tokens = details.get("cached_tokens")
                            return
                        elif kind in (
                            "error",
                            "response.failed",
                            "response.incomplete",
                            "response.refusal.done",
                        ):
                            raise ProviderError(f"OpenAI Responses: {kind}")
                    raise ProviderError("Responses stream ended prematurely")


def create(model, config):
    return OpenAIResponses(
        model,
        api_key=config.api_key("openai"),
        base_url=config.base_url("openai") or "https://api.openai.com/v1",
    )
