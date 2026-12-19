"""Optional loopback-only planning channel. No desktop or execution APIs.

One client-authorized target per connection. Only the native client can
resolve an element, confirm, apply a step or verify its effect.
"""
import asyncio
import base64
import io
import ipaddress
import json
from pathlib import Path

from PIL import Image
from websockets.exceptions import ConnectionClosed

from ..brain.loop import RunResult
from ..brain.workflow import ANALYZE, PLAN, compound, json_reply, parse_steps, schedule
from ..providers import get_provider
from ..types import Frame

PROMPT = (Path(__file__).parent.parent / "window_prompt.txt").read_text(encoding="utf-8")


_KINDS = {"fill": "field", "click": "button", "check": "checkbox", "tab": "tab"}
_GESTURE_OPS = {"guide_point", "point", "drag", "scroll", "press"}
_ACTING_GESTURES = {"point", "drag", "scroll", "press"}
_IMAGE_GESTURES = {"guide_point", "point", "drag", "scroll"}
_SAFE_KEYS = {"tab", "left", "right", "up", "down", "home", "end", "pageup", "pagedown"}


def _coord(value):
    return type(value) is int and 1 <= value <= 999


def _clean_text(value, limit):
    return isinstance(value, str) and 0 < len(value.strip()) <= limit and not any(ord(c) < 32 for c in value)


# The Windows single-window agent's budget with the recovery feature
# (clients/windows/src/agent.rs MAX_STEPS, desktop/recovery.rs MAX_RECOVERIES).
# Older clients without recovery keep 6 action turns.
WINDOW_STEPS = 40
WINDOW_RECOVERIES = 5
RECOVERY_ACTION_TURNS = WINDOW_STEPS + WINDOW_RECOVERIES


def validate_capabilities(state, turn, *, max_action_turns=6):
    """A client may narrow each observation, never expand the task scope."""
    caps, controls = state["capabilities"], state["controls"]
    if not isinstance(caps, dict) or not caps.keys() <= {"guide", *_KINDS}:
        raise ValueError
    for op, ids in caps.items():
        if (not isinstance(ids, list) or not 0 < len(ids) <= len(controls)
                or any(type(i) is not int or not 1 <= i <= len(controls) for i in ids)
                or len(set(ids)) != len(ids)):
            raise ValueError
        if op == "guide":
            continue
        if turn > max_action_turns or state["mode"] != "act":
            raise ValueError
        for i in ids:
            c = controls[i - 1]
            if c["kind"] != _KINDS[op] or (op != "fill" and not c["name"].strip()):
                raise ValueError
            matches = [x for x in controls if x["kind"] == c["kind"] and (not c["name"] or x["name"] == c["name"])]
            if len(matches) != 1:
                raise ValueError


def validate_gestures(state, images, turn, *, max_action_turns=6):
    gestures = state.get("gestures")
    if gestures is None:
        return
    if (not isinstance(gestures, list) or not gestures
            or any(not isinstance(op, str) or op not in _GESTURE_OPS for op in gestures)
            or len(set(gestures)) != len(gestures)):
        raise ValueError
    if any(op in _IMAGE_GESTURES for op in gestures) and not images:
        raise ValueError
    if any(op in _ACTING_GESTURES for op in gestures) and (state["mode"] != "act" or turn > max_action_turns):
        raise ValueError


def validate_recovery(state):
    rec = state.get("recovery")
    if rec is None:
        return
    if not isinstance(rec, dict) or set(rec) != {"count", "remaining", "last_reason"}:
        raise ValueError
    count, remaining, reason = rec["count"], rec["remaining"], rec["last_reason"]
    if (type(count) is not int or type(remaining) is not int
            or not 1 <= count <= 2 or not 0 <= remaining <= 2 or count + remaining != 2
            or not isinstance(reason, str) or len(reason) > 800):
        raise ValueError


def validate_proposal(state, result):
    op = result.get("op")
    if op == "answer" or (op == "finish" and state["mode"] == "act"):
        return
    if op in _GESTURE_OPS:
        if op not in state.get("gestures", ()):
            raise ValueError
        if op == "guide_point":
            if set(result) != {"op", "x", "y", "text"} or not (_coord(result["x"]) and _coord(result["y"]) and _clean_text(result["text"], 512)):
                raise ValueError
        elif op == "point":
            if set(result) != {"op", "x", "y", "label"} or not (_coord(result["x"]) and _coord(result["y"]) and _clean_text(result["label"], 150)):
                raise ValueError
        elif op == "drag":
            if (set(result) != {"op", "x", "y", "x2", "y2", "label"}
                    or not all(_coord(result[k]) for k in ("x", "y", "x2", "y2"))
                    or (result["x"], result["y"]) == (result["x2"], result["y2"])
                    or not _clean_text(result["label"], 150)):
                raise ValueError
        elif op == "scroll":
            dy = result.get("dy")
            if (set(result) != {"op", "x", "y", "dy", "label"}
                    or not (_coord(result["x"]) and _coord(result["y"]))
                    or type(dy) is not int or dy == 0 or not -12 <= dy <= 12
                    or not _clean_text(result["label"], 150)):
                raise ValueError
        elif op == "press":
            key = result.get("key")
            if (set(result) != {"op", "key", "label"}
                    or not isinstance(key, str) or key.lower() not in _SAFE_KEYS
                    or not _clean_text(result["label"], 150)):
                raise ValueError
        return
    if (not isinstance(op, str) or type(result.get("id")) is not int
            or result["id"] not in state["capabilities"].get(op, ())):
        raise ValueError


def decode(raw, turn, *, negotiated=False, gestures=False, recovery=False):
    if not isinstance(raw, str) or len(raw) > 3_100_000:
        raise ValueError
    obj = json.loads(raw)
    if not isinstance(obj, dict) or set(obj) != {"turn", "state", "jpeg"} or type(obj["turn"]) is not int or obj["turn"] != turn:
        raise ValueError
    state = obj["state"]
    required = {"goal", "mode", "controls", "history"}
    if negotiated:
        required.add("capabilities")
    optional = set()
    if negotiated and gestures:
        optional.add("gestures")
    if negotiated and recovery:
        optional.add("recovery")
    if (not isinstance(state, dict) or not (required <= set(state) <= (required | optional))
            or len(json.dumps(state, ensure_ascii=False)) > 80000  # a full 45-turn history fits
            or state["mode"] not in ("guide", "act") or not isinstance(state["goal"], str)
            or not 1 <= len(state["goal"].strip()) <= 1800 or not isinstance(state["controls"], list)
            or len(state["controls"]) > 100 or not isinstance(state["history"], list)
            or len(state["history"]) != turn - 1):
        raise ValueError
    for i, c in enumerate(state["controls"], 1):
        if (not isinstance(c, dict) or set(c) != {"id", "kind", "name"} or type(c["id"]) is not int or c["id"] != i
                or c["kind"] not in ("button", "field", "checkbox", "tab") or not isinstance(c["name"], str) or len(c["name"]) > 150):
            raise ValueError
    if not all(isinstance(s, str) and len(s) <= 800 for s in state["history"]):
        raise ValueError
    max_action_turns = RECOVERY_ACTION_TURNS if recovery else 6
    if negotiated:
        validate_capabilities(state, turn, max_action_turns=max_action_turns)
    jpeg = obj["jpeg"]
    frames = ()
    if jpeg is not None:
        if not isinstance(jpeg, str):
            raise ValueError
        data = base64.b64decode(jpeg, validate=True)
        if len(data) > 2_000_000:
            raise ValueError
        with Image.open(io.BytesIO(data), formats=["JPEG"]) as img:
            if img.width * img.height > 4_000_000:
                raise ValueError
            img.load()
            frames = (Frame(data, img.width, img.height, 0, seq=turn),)
    if negotiated and gestures:
        validate_gestures(state, frames, turn, max_action_turns=max_action_turns)
    if negotiated and recovery:
        validate_recovery(state)
    return state, frames


async def prepare(factory, goal, images):
    """Use the same dependency scheduler as the Mac. Only independent analysis
    can run in parallel. Interleaved desktop tasks use the observation loop."""
    if not compound(goal):
        return None, False
    steps = parse_steps(goal, await json_reply(factory(), PLAN, goal, budget=1200))
    if not steps or any(step.kind == "act" for step in steps[:-1]):
        return None, False
    pure = steps[-1].kind != "act"
    analysis = steps if pure else steps[:-1]
    if not analysis or (not images and any(step.kind == "read" for step in analysis)):
        return None, False

    async def perform(index, step, inputs):
        data = json.dumps({"original_request": goal, "step": step.text, "inputs": inputs}, ensure_ascii=False)
        response = await json_reply(factory(), ANALYZE, data, images=images if step.kind == "read" else (), budget=1200)
        if (not isinstance(response, dict) or response.get("ok") is not True
                or not isinstance(response.get("value"), str) or not 0 < len(response["value"].strip()) <= 1500):
            return RunResult("unverified")
        return RunResult("done", response["value"].strip())

    result = await schedule(analysis, perform)
    if result.status != "done" or len(result.summary) > 4000:
        raise ValueError
    return result.summary, pure


async def dialogue(ws, cfg):
    # The original client compares the entire greeting byte for byte.
    negotiated = ws.request.headers.get("X-Skydiving-Window") == "2"
    features = {
        part.strip()
        for part in ws.request.headers.get("X-Skydiving-Window-Features", "").split(",")
        if part.strip()
    } if negotiated else set()
    await plan_window(ws, lambda: get_provider(cfg.provider, cfg),
                      negotiated=negotiated,
                      gestures="gestures" in features,
                      recovery="recovery" in features)


async def plan_window(ws, factory, *, negotiated, gestures=False, recovery=False):
    first_model = factory() if negotiated else None
    if negotiated:
        hello = {"window": 2, "images": bool(getattr(first_model, "supports_images", False))}
        if gestures or recovery:
            hello["gestures"] = bool(gestures)
            hello["recovery"] = bool(recovery)
        await ws.send(json.dumps(hello))
    else:
        await ws.send('{"window":1}')
    scope = None
    preparation = None
    max_turns = RECOVERY_ACTION_TURNS + 2 if recovery else 7
    continue_ops = {"click", "fill", "check", "tab"}
    if gestures:
        continue_ops |= _ACTING_GESTURES
    if recovery:
        continue_ops.add("invalid")
    for turn in range(1, max_turns + 1):
        raw = await asyncio.wait_for(ws.recv(), 90)
        state, images = decode(raw, turn, negotiated=negotiated, gestures=gestures, recovery=recovery)
        current = (state["goal"], state["mode"], bool(images))
        if turn == 1:
            scope = current
        elif current != scope:
            raise ValueError
        async with asyncio.timeout(48):
            model = first_model if turn == 1 and negotiated else factory()
            first_model = None
            if images and not getattr(model, "supports_images", False):
                raise ValueError
            pure = False
            if turn == 1 and state["mode"] == "act":
                preparation, pure = await prepare(factory, state["goal"], images)
            if pure:
                result = {"op": "answer", "text": preparation}
            else:
                if preparation:
                    state["preparation"] = preparation
                result = await json_reply(model, PROMPT, json.dumps(state, ensure_ascii=False),
                                          images=images, budget=1500)
            if not isinstance(result, dict):
                if recovery and state["mode"] == "act":
                    result = {"op": "invalid"}
                else:
                    raise ValueError
            elif negotiated:
                try:
                    validate_proposal(state, result)
                except ValueError:
                    if recovery and state["mode"] == "act":
                        result = {"op": "invalid"}
                    else:
                        raise
            await ws.send(json.dumps({"turn": turn, "decision": result}, ensure_ascii=False))
            if state["mode"] == "guide" or result.get("op") not in continue_ops:
                return


async def serve_window(ws, cfg):
    peer = ws.remote_address
    if not isinstance(peer, tuple) or not ipaddress.ip_address(peer[0]).is_loopback:
        await ws.close(1008, "local clients only")
        return
    task = asyncio.create_task(dialogue(ws, cfg))
    closed = asyncio.create_task(ws.wait_closed())
    try:
        done, _ = await asyncio.wait([task, closed], return_when=asyncio.FIRST_COMPLETED)
        if task in done:
            await task
    except ConnectionClosed:
        pass
    except Exception:
        # Never forward provider errors, prompts, images or credential material.
        await ws.close(1008, "window planning stopped")
    finally:
        task.cancel()
        closed.cancel()
        await asyncio.gather(task, closed, return_exceptions=True)
