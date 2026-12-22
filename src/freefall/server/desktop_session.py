"""A full-desktop /v1/session over inherited pipes for the Windows GUI.

Unlike WindowSession (which isolates a single bound window or parallel lane),
DesktopSession inherits Session directly so the Windows GUI can run full-screen
capture, Drive mode, full authority, generic open/tile, batch penscript strokes,
overlays and questions through the exact same shared brain contract as macOS.

No listener or service discovery. The parent sends a bounded setup line once,
then v1 envelopes and binary frames. Neither setup nor frames go into logs.
"""
from __future__ import annotations

from ..config import Config
from . import Hub
from .session import Session
from .window_session import SessionPipes, WindowModel


class DesktopSession(Session):
    """Full-desktop Session backed by a caller-supplied model factory."""

    def __init__(self, cfg, ws, *, factory, pictures=True):
        super().__init__(cfg, ws)
        self._factory = factory
        self._pictures = pictures

    def provider_for(self, spec=None):
        if spec is not None and spec != self.cfg.provider:
            raise ValueError("provider change refused")
        model = self._factory() if self._factory is not None else super().provider_for(spec)
        if self._pictures:
            if not getattr(model, "supports_images", False):
                raise ValueError("provider does not support pictures")
            return model
        return WindowModel(model, False)

    async def create(self, data):
        if self.lane or any(k.startswith("lane_") for k in data):
            raise ValueError("desktop session does not accept lane tags")
        await super().create(data)


async def run_desktop_session(factory, *, pictures=True, pipes=None):
    """Serve one full-desktop /v1/session over inherited pipes."""
    if type(pictures) is not bool:
        raise ValueError("missing image permission")
    cfg = Config(
        provider="desktop-session",
        decider="local",
        stt_language="zh",
        app_response_timeout_s=0.65,
        data_dir="",
        app_notes=False,
        log_sessions=False,
    )
    hub = Hub(
        cfg,
        session_factory=lambda cfg, ws: DesktopSession(cfg, ws, factory=factory, pictures=pictures),
    )
    await hub.websocket(pipes or SessionPipes())
