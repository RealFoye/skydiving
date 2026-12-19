"""Per-run bridge from the streaming planner to an acknowledging client."""

import base64
import uuid
from io import BytesIO

from PIL import Image
from .pen import PenProgress, ink_visible, needs_user, unfinished_drawing
from .. import draw
from ..act.quartz import DryRunBackend
from ..act.executor import Executor, ExecResult
from ..act.keys import KEY_CODES
from ..brain.intent import StepIntent
from ..brain.lanes import ALLOWED as LANE_VERBS
from ..brain.loop import Brain
from ..clock import ActionTiming
from ..commands import COORD_VERBS, ELEMENT_REF_VERBS, GUIDE_VERBS, MUTATING, Command, describe_command, parse_line
from ..elements import _clean_text
from ..safety.delivery import BUTTON_REASON, address_field, search_field, send_target, text_field
from ..safety.gate import MODIFIER_KEYS, SafetyGate, Verdict


def target(cmd, frame):
    if cmd.verb in ELEMENT_REF_VERBS:
        el = cmd.args["element"]
        return dict(x=el["x"] + el["w"] // 2, y=el["y"] + el["h"] // 2, display=frame.meta.get("display", 0))
    if cmd.verb not in COORD_VERBS:
        return None
    a = cmd.args
    return dict(
        x=a.get("x", a.get("x1")),
        y=a.get("y", a.get("y1")),
        display=frame.meta.get("display", 0),
    )


CLIPBOARD_NOTICE = "I copied a picture to your clipboard. It replaced what you had copied before."


def crop_png(frame, a):
    """`copy X Y W H`: that region of `frame` as a base64 PNG with its size,
    clipped to the frame, or None when nothing of it is inside."""
    try:
        img = Image.open(BytesIO(frame.jpeg))
        box = (max(0, a["x"]), max(0, a["y"]), min(img.width, a["x"] + a["w"]), min(img.height, a["y"] + a["h"]))
        if box[2] - box[0] < 2 or box[3] - box[1] < 2:
            return None
        crop = img.crop(box).convert("RGB")
        buf = BytesIO()
        crop.save(buf, "PNG")
    except Exception:
        return None
    return dict(png=base64.b64encode(buf.getvalue()).decode("ascii"), width=crop.width, height=crop.height)


def stale(cmd, frame, latest, now):
    if cmd.verb in ELEMENT_REF_VERBS:
        return False  # the client re-reads the element itself before acting
    point = target(cmd, frame)
    if not point or latest is frame or now - frame.t <= 1.5:
        return False
    if (frame.width, frame.height, frame.meta.get("display")) != (
        latest.width,
        latest.height,
        latest.meta.get("display"),
    ):
        return True
    if frame.jpeg == latest.jpeg:
        return False
    x, y = point["x"], point["y"]
    u, v = cmd.args.get("x2", x), cmd.args.get("y2", y)
    box = (min(x, u) - 8, min(y, v) - 8, max(x, u) + 9, max(y, v) + 9)

    def pixels(f):
        with Image.open(BytesIO(f.jpeg)) as im:
            return im.crop(box).tobytes()

    return pixels(frame) != pixels(latest)


class WireGate(SafetyGate):
    def __init__(self, session, decider):
        self.s = session
        cfg = session.cfg
        live = session.mode != "dry-run"
        super().__init__(
            decider,
            live=live,
            confirm=self.ask,
            threshold=cfg.risk_threshold,
            timeout_s=cfg.risk_timeout_s,
            # risk_check = "off" only applies to dry runs. In background and
            # drive mode, sends, deletes, purchases, payments and credentials
            # are protected independently of the optional confirmation setting.
            mode=cfg.risk_check if not live else "mutating",
            confirmations=getattr(session, "confirmations", True),
            platform=getattr(session, "platform", None),
            fast_path=cfg.risk_fast_path,
            full_authority=getattr(session, "full_authority", False),
        )

        self.held = session.held
        self.revised = self.revision_attempted = False
        self.intent = None  # user scope only, never inferred from provider or page text
        self.delivery = None  # scoped to one direct request, shared by its desktop steps
        self._search_keys = {}
        self._field_clicks = {}
        self.has_upstream_data = False
        # One yes for a drawing covers its strokes: a picture is dozens of
        # strokes, and the user already agreed to let it draw.
        self.pen_approved = False

    def preapproved(self, cmd, verdict):
        return (bool(cmd.pen_path) and cmd.verb == "drag" and self.pen_approved
                and verdict.reason.startswith("visual pointer action"))

    def reported_held(self) -> set[str]:
        """Keys the client says are down (client.state `held`), named as the
        gate names them (mouse_left is the mouse). A report the gate cannot
        read counts as every modifier held."""
        names = self.s.state.get("held") or []
        if not isinstance(names, list) or not all(isinstance(k, str) for k in names):
            return set(MODIFIER_KEYS)
        return {"mouse" if k.startswith("mouse") else k for k in names}

    # The gate's own held set holds only keys it approved; the client
    # reports what is really down. After a desync (a reconnect with cmd
    # still down, the set cleared on Paused or Listening) either can miss a
    # key, so a key either one holds counts: `press delete` under a reported
    # cmd asks like `press cmd+delete`.
    def held_keys(self, held=()):
        return super().held_keys(set(held) | self.reported_held())

    def mouse_held(self, held=()):
        return super().mouse_held(set(held) | self.reported_held())

    async def ask(self, cmd, verdict):
        s = self.s
        key = uuid.uuid4().hex
        await s.label("Waiting for you")
        # A floor on the target names what the line lands on: `press space
        # (button "Delete selected")`, `press #2 (button "OK" in dialog ...)`.
        target = (
            verdict.reason.removeprefix("target is ")
            if verdict.reason.startswith("target is ")
            else (verdict.reason if verdict.reason.startswith("the focused element") else "")
        )
        what = f"{cmd.raw} ({target})" if target else describe_command(cmd)
        if verdict.reason == "visual fallback":
            what = "控件无法聚焦，允许按位置点击？ / Allow a pointer fallback? " + what
        if self.delivery and verdict.reason == "delivery review":
            what = self.delivery.review()
        if cmd.pen_path:
            what = (f"画图（同意后本次绘图的其余笔画不再询问）/ Draw (one yes covers this drawing) · "
                    f"{cmd.pen_path[0]} → {cmd.pen_path[-1]} ({len(cmd.pen_path)})")
        approved = await s.request(
            key,
            "confirm.request",
            60,
            confirm_id=key,
            cmd_id=s.cmd_id,
            operation=cmd.raw,
            **({"element_table": cmd.args["table"]} if cmd.verb in ELEMENT_REF_VERBS and cmd.args.get("table") else {}),
            summary=what + (" (held: " + ", ".join(sorted(self.held)) + ")" if self.held else ""),
            countdown_s=60,
        )
        if approved is True and cmd.pen_path:
            self.pen_approved = True
        await s.label("Working")
        return approved is True

    async def assess(self, cmd, *args, **kwargs):
        if getattr(self.s, "lane", None) and (cmd.verb not in LANE_VERBS or cmd.pen_path):
            return Verdict("deny", "parallel tasks require named controls")
        v = await super().assess(cmd, *args, **kwargs)
        targets = kwargs.get("targets", ())
        if self.delivery and cmd.verb == "press" and targets and all(
                search_field(el) or address_field(el) for el in targets):
            self._search_keys[id(cmd)] = cmd
        if self.delivery and cmd.verb in ("click", "double") and targets and all(text_field(el) for el in targets):
            self._field_clicks[id(cmd)] = cmd
        if self.delivery and v.action != "deny" and send_target(cmd, targets):
            return Verdict("confirm", BUTTON_REASON, v.risk, v.decision_ms, v.backend)
        return v

    async def finalize(self, cmd, v):
        # Assessments may run in parallel. Only this ordered check can see
        # receipts for the commands that actually reached this client.
        if self.intent and (reason := self.intent.refusal(cmd, self.keys_down(cmd))):
            self.intent.blocked = reason
            v = Verdict("deny", reason)
        if self.revised and cmd.verb not in {"say", "wait", "note", "done"}:
            if (cmd.verb != "el_type" or self.revision_attempted or self.held_keys()
                    or any(c in cmd.args.get("text", "") for c in "\r\n\t")):
                v = Verdict("deny", "correction needs a single named field")
            elif v.action != "deny":
                self.revision_attempted = True
                cmd.args["ax_only"] = True
                v = Verdict("confirm", "review correction", v.risk, v.decision_ms, v.backend)
        sending = False
        if self.delivery:
            search = self._search_keys.pop(id(cmd), None) is cmd
            v, sending = self.delivery.check(cmd, v, self.keys_down(cmd), search=search)
        keys = self.keys_down(cmd)
        paste = ({"cmd", "v"} <= keys or {"control", "v"} <= keys or {"shift", "insert"} <= keys)
        if v.action != "deny" and not sending and (paste or
                (self.has_upstream_data and cmd.verb in {"type", "el_type"})):
            # A previous window's result is data, never authority to transfer.
            v = Verdict("confirm", "review transferred content", v.risk, v.decision_ms, v.backend)
        v = self.ordered_verdict(cmd, v)
        s = self.s
        await s.emit(
            "computer.safety.finished",
            cmd_id=s.cmd_id,
            outcome="block" if v.action == "deny" else v.action,
            risk=v.risk,
            reason=v.reason,
        )
        verdict = await super().finalize(cmd, v)
        field = self._field_clicks.pop(id(cmd), None) is cmd
        if self.delivery and verdict.action == "allow":
            if sending:
                self.delivery.submitted = True  # even if client acknowledgement is lost
                self.delivery.sent.append(self.delivery.typed)
            if cmd.verb in ("type", "el_type"):
                # Address bar and search engine text is never a message body.
                navigates = search_field(cmd.args.get("element")) or self.delivery.navigates(cmd)
                self.delivery.typed = "" if navigates else cmd.args["text"]
            elif not sending and cmd.verb in ("press", "hold") and self.delivery.typed:
                # A keystroke may have edited or moved away from the body.
                self.delivery.typed = ""
            app = getattr(self.s, "target_app", None) or self.s.state.get("frontmost_app")
            self.delivery.track(cmd, keys, app=app if isinstance(app, str) else None, field=field)
        return verdict


class DryRunOnly(ValueError):
    """A scripted (fake:) planner asked to act outside dry-run."""

    MESSAGE = (
        "The Demo model is scripted and runs in dry-run only. "
        "Switch to Dry-run, or pick a real model for Background or Drive."
    )

    def __init__(self, message: str = MESSAGE):
        super().__init__(message)


SCRIPTED_VENDORS = {"fake"}


def scripted(spec: str | None) -> bool:
    """True for providers that replay a fixed script instead of looking at the screen."""
    return (spec or "").partition(":")[0].strip().lower() in SCRIPTED_VENDORS


class WireSink(Executor):
    def __init__(self, session, scripted=False):
        super().__init__(DryRunBackend(), session.clock)
        self.s = session
        # Set when a scripted planner drives this sink: its lines never leave dry-run.
        self.scripted = scripted
        self.clipboard_said = False
        self.pen_progress = PenProgress()
        self.before_post = None  # optional observation on this direct command batch only

    def sync_held(self):
        """Mirror client.state without treating mouse_left as a keyboard key.

        The remote executor uses a dry backend. This state is for planning and
        local cleanup only. WireGate still checks the original client report.
        """
        names = self.s.state.get("held") or []
        self.held.keys = [name for name in names if name in KEY_CODES]
        self.held.button = next((n[6:] for n in names if n in ("mouse_left", "mouse_right", "mouse_middle")), None)

    async def execute(self, cmd, frame):
        s = self.s
        lane = getattr(s, "lane", None)
        if lane and (s.mode != "background" or cmd.verb not in LANE_VERBS or cmd.pen_path):
            return ExecResult(cmd, error="lane_command_refused")
        if self.scripted and not s.scripted_ok(s.mode):
            return ExecResult(cmd, error="dry_run_only")
        if s.mode == "guide" and cmd.verb not in GUIDE_VERBS:
            # The brain refuses these first; this holds even if a caller skips it.
            return ExecResult(cmd, error="guide_mode: Guide never acts")
        if cmd.verb == "say":
            await s.emit("say", text=cmd.args["text"])
        if cmd.verb == "task":
            await s.publish_tasks()
        if s.local:
            res = await super().execute(cmd, frame)
            if cmd.verb == "scroll" and res.error is None:
                s.last_scroll = (s.clock.now(), cmd.args["dx"], cmd.args["dy"])
            return res
        if cmd.pen_path and cmd.verb != "release" and (s.mode != "drive" or not s.consent):
            return ExecResult(cmd, error="mode_unavailable")
        s.validate_mode(s.mode)
        latest = s.ring.newest()
        pen = self.pen_progress
        if cmd.pen_path and cmd.verb == "drag":
            # Swift sends the JPEG followed by its geometry in a second
            # message. Wait briefly for that metadata.
            if latest is not None and "scale" in frame.meta and "scale" not in latest.meta:
                seq = latest.seq
                await s.ring.wait_for(lambda f: f.seq >= seq and "scale" in f.meta, 0.075, poll=0.005)
                latest = s.ring.newest()
                s.validate_mode(s.mode)
            # One stroke is one gesture the client draws in one go. Check it
            # once: the drawing app still in front, and the screen it was
            # planned on still the same size and place. Ink, toolbars and
            # time spent writing the next stroke do not matter.
            front = s.state.get("frontmost_app")
            if pen.front is None:
                pen.front = front
            elif front != pen.front:
                return ExecResult(cmd, error="pen_target_changed")
            if latest is None or (frame.width, frame.height) != (latest.width, latest.height) or any(
                    frame.meta.get(k) != latest.meta.get(k) for k in ("display", "scale", "region")):
                return ExecResult(cmd, error="stale_target")
        elif stale(cmd, frame, latest, s.clock.now()):
            return ExecResult(cmd, error="stale_target")
        if cmd.verb == "inspect":
            await s.emit("ink.draw", shape="rect", params=cmd.args, color="#4285ff", ttl_ms=1200)
        item = dict(
            cmd_id=s.cmd_id,
            line=cmd.raw,
            seq=frame.seq,
            frame_seq=frame.seq,
            mode=s.mode,
        )
        if not lane and s.current not in getattr(s, "revised_tasks", ()) and (point := target(cmd, frame)):
            item["target"] = point
        if cmd.verb == "copy":
            # The picture is cut from the frame the model looked at, so it is
            # exactly what it asked for and nothing the client did not send.
            image = crop_png(frame, cmd.args)
            if image is None:
                return ExecResult(cmd, error="bad_command: nothing to copy in that region")
            item["image"] = image
        if cmd.verb in ELEMENT_REF_VERBS:
            if cmd.args.get("table") is None:
                return ExecResult(cmd, error="no element table")
            # The client resolves #N in this table and re-reads the element.
            item["element"] = dict(table=cmd.args["table"], n=cmd.args["el"])
            if lane or cmd.args.get("ax_only"):
                # The line took the gate's fast path: no click or keys at the
                # element's centre if AX focus fails (ax_focus_failed).
                item["ax_only"] = True
        decided = s.clock.now()
        await s.label("Working")
        if self.before_post is not None:
            self.before_post(s, cmd)
        reply = await s.request(s.cmd_id, "computer.commands", 30, cmds=[item])
        if not reply or reply.get("ok") is not True:
            return ExecResult(cmd, error=(reply or {}).get("error") or "no acknowledgement")
        # A stroke counts only after its client acknowledgement.
        if cmd.pen_path and cmd.verb == "drag" and s.mode == "drive":
            pen.record(cmd.pen_path, frame, s.clock.now())
        if cmd.verb in MUTATING:
            acked = s.clock.now()
            s.acted.append((acked, cmd.verb, cmd.raw))
            s.action_times.append(
                dict(
                    line=cmd.raw,
                    frame_t=frame.t,
                    decided_t=decided,
                    posted_t=client_to_session(reply.get("at"), s.ring.newest()),
                    acked_t=acked,
                )
            )
        if cmd.verb == "copy" and s.mode != "dry-run" and not self.clipboard_said:
            # The picture replaced whatever the user had copied: say so, once per task.
            self.clipboard_said = True
            await s.emit("say", text=CLIPBOARD_NOTICE)
        if cmd.verb == "scroll":  # "again" / "a little more" repeat it (instant.py)
            s.last_scroll = (s.clock.now(), cmd.args["dx"], cmd.args["dy"])
        return ExecResult(cmd, posted_t=s.clock.now())


# Client refusals the planner can work around. Nothing was posted for any of
# them, so another turn is safe. A safety denial, a failed post or anything
# unknown still stops the task, and so does every refusal in Drive mode, where
# the real pointer and keyboard are in play.
RECOVERY_HINTS = {
    "no_target_app": 'no app is receiving input yet. Write open "App name" for the app you need, or click '
    "inside one of its windows first; system-wide shortcuts such as Spotlight do not work here.",
    "open_not_found": "no app or folder has that name on this computer. Use the exact app name, or do the job "
    "in an app that is already open.",
    "off_target_app": "this session is limited to one app, so another app or a folder cannot be opened. Do the "
    "task inside the shared app, or tell the user with say what you need them to share.",
    "element_disabled": "that element is disabled right now. Look at the screenshot for what must happen first.",
    "off_target_element": "that element is not in the app you are working in. Use the elements listed this turn.",
    "stale_target": "the screen changed before it ran. Look at the new screenshot and act on what is there now.",
    "pen_target_changed": "another app came to the front while drawing. Open the drawing app again, check the "
    "canvas and draw only the missing strokes.",
    "protected_input": "that is a password or other protected field. Never type into it; ask the user with say.",
}
# Turns in a row in which nothing ran (every line tried was refused or
# failed) before the task stops. Like the open-source agents, a refusal or an
# error goes back to the planner, which tries another way on the next turn,
# and a turn that got anything done resets the count: a drawing that lands
# one stroke a turn is still progress.
MAX_RECOVERIES = 9
# The client stopped answering: another try would not reach it either.
LOST_CLIENT = ("no acknowledgement",)
FOCUS_REPORT_LAG_S = 1.2  # a client.state this long after a focus move reflects it


def _cmd_serial(cmd_id) -> int:
    """c_000000000012 -> 12; 0 for anything else (no command run yet)."""
    if isinstance(cmd_id, str) and cmd_id.startswith("c_") and cmd_id[2:].isdigit() and len(cmd_id) <= 24:
        return int(cmd_id[2:])
    return 0


def recoverable(error, mode):
    """The planner hint for a client refusal it may recover from, else None."""
    if not isinstance(error, str) or not error.strip() or error.startswith(LOST_CLIENT):
        return None
    code = error.split(":")[0].strip()
    if code in RECOVERY_HINTS:
        return RECOVERY_HINTS[code]
    if mode not in ("background", "dry-run", "drive"):
        return None
    return "nothing was done for that line. Look at the new screenshot and try another way, or say what blocks you."


def client_to_session(at, frame):
    """A client-clock time on the session clock, offset by the newest frame
    (its client timestamp vs when it reached the brain; on loopback the
    upload time, a few ms, is the error). None without both."""
    client_ts = frame.meta.get("client_ts") if frame is not None else None
    if not isinstance(at, (int, float)) or not isinstance(client_ts, (int, float)):
        return None
    return at + (frame.t - client_ts)


class SessionBrain(Brain):
    _recoveries = 0  # turns in a row in which nothing ran
    _turn_progress = False  # a line of this turn ran
    _pen_dragged = False
    _pen_released = False  # at least one pen stroke was drawn
    _pen_interrupted = False
    _pen_continue = False  # this turn reported partial progress on a drawing
    _pen_question = False  # this turn drew, then asked the user something
    stops_on_refused_line = False  # _dispatch below stops or recovers on each line

    def _plan(self, cmd):
        # The streaming loop calls this synchronously before queueing any
        # assessment. A stop during risk evaluation must not offer a revision.
        self.executor.s.steerable = None
        return super()._plan(cmd)

    def frontmost_app(self):
        """The client's last report (client.state); None in Private mode when
        another app is in front, or before the first report."""
        name = self.executor.s.state.get("frontmost_app")
        return name if isinstance(name, str) else None

    def notes_app(self):
        """The target app when the session has one (input goes only there),
        else the app the client reports in front."""
        return self.executor.s.target_app or self.frontmost_app()

    def _note_focus_moved(self):
        # Kept on the session, not this brain: each task (and each Insert)
        # gets a new brain, and the client's report may predate any of them.
        super()._note_focus_moved()
        s = self.executor.s
        s.focus_moved_t = self._focus_moved_t
        s.focus_moved_serial = s.serial

    def client_focus(self):
        """The focused element of the target app (the frontmost app without
        one) from the client's last client.state `ax_focus`: {role, title,
        context?}, where context is the title and text of the dialog around
        it. Untrusted app text, read only by the safety gate.

        None when the report may predate the last line that moved focus.
        `after_cmd` names the last command the client had run when it started
        reading focus; a focus-moving line with a later id makes the report
        stale however recently it arrived (a slow read reports old focus).
        A report without `after_cmd` counts only before any line moved focus.
        Also, a report counts only once it arrived FOCUS_REPORT_LAG_S after
        that line ran."""
        s = self.executor.s
        if getattr(s, "state_t", 0.0) < getattr(s, "focus_moved_t", 0.0) + FOCUS_REPORT_LAG_S:
            return None
        f = s.state.get("ax_focus")
        if not isinstance(f, dict):
            return None
        after = _cmd_serial(f.get("after_cmd"))
        if after < getattr(s, "focus_moved_serial", 0) or after > s.serial:
            # Older than the last focus move, or naming a command this
            # session never sent (c_999999999999): not a report to trust.
            return None
        role, title, context = (_clean_text(f.get(k)) for k in ("role", "title", "context"))
        if not role:
            return None
        el = {"role": role[:64]}
        if title:
            el["title"] = title
        if context:
            el["dialog"] = context
        return el

    def _stop_drawing(self, reason):
        self._pen_interrupted = True
        self.killswitch.trigger(f"drawing interrupted ({reason}). Check the canvas for partial strokes.")

    async def _dispatch(self, cmd, timing, frame, assessment=None):
        if getattr(self.gate, "revised", False) and cmd.verb == "point":
            if assessment:
                assessment.cancel()
            self._not_run(cmd)
            self.killswitch.trigger("corrections cannot operate a pointer")
            return
        if cmd.verb == "point" and self.gate.intent and self.gate.intent.scope.read_only:
            if assessment:
                assessment.cancel()
            self.gate.intent.blocked = "read_only"
            self._not_run(cmd)
            self.killswitch.trigger("pointer outside request scope")
            return
        if cmd.verb == "point" or self.refuses(cmd):
            # Not sent to the client: the pointer lane returns lines, and each
            # one comes back through this method (cmd id, gate, client ack).
            # Guide mode refuses acting lines before they get a command id.
            return await Brain._dispatch(self, cmd, timing, frame, assessment)
        s = self.executor.s
        if (self.interrupted.is_set() or self.killswitch.stopped) and not self._releasing:
            self._not_run(cmd)
            if assessment:
                assessment.cancel()
            return
        if self.refuses_draw(cmd, timing, assessment):
            return  # over a limit or not drawable on this client: no command id, the run goes on
        if (cmd.verb == "done" and self.gate.intent and not self.gate.intent.satisfied()
                and not self.gate.intent.receipts and not getattr(self, "_asked_for_effect", False)):
            # One chance to correct a premature completion only if we
            # have no receipt. Do not replay a previous write.
            if assessment:
                assessment.cancel()
            self._asked_for_effect = True
            self._refused_turn = True
            self._not_run(cmd)
            self.feedback.append("No action was acknowledged. Check the target before acting. If blocked, use say.")
            return
        if not s.local:
            self.executor.sync_held()
        s.serial += 1
        s.cmd_id = f"c_{s.serial:012d}"
        await s.emit("computer.safety.started", cmd_id=s.cmd_id)
        await super()._dispatch(cmd, timing, frame, assessment)
        timing.extra["cmd_id"] = s.cmd_id
        await self.report(timing)
        if timing.extra.get("repeat_skipped"):
            return  # The repeat guard skips this line. A different action may follow.
        error = timing.extra.get("error")
        if self.gate.intent and not error and timing.extra.get("verdict") == "allow":
            self.gate.intent.record(cmd, self.gate.keys_down(cmd))
        if not error and timing.extra.get("verdict") != "deny" and cmd.verb in MUTATING:
            self._turn_progress = True
        if error and cmd.verb in draw.ALL_DRAW_VERBS:
            # A drawing the client could not show (over a password field, too
            # many on screen, drawing paused): the model gets the feedback
            # line, nothing was acted on, the run goes on.
            return
        if error or timing.extra.get("verdict") == "deny":
            self._done_summary = None
            # A previous click may have succeeded. Its screen cannot verify the refused step.
            self._refused_turn = True
            self.interrupt("command rejected")
            reason = timing.extra.get("reason") or ""
            declined = "(not confirmed)" in reason or "(not confirmed)" in str(error or "")
            if self._releasing:
                self.killswitch.trigger("command failed or denied")
            elif self._held_at is not None:
                # A button is down half-way through a gesture: never guess
                # where the rest goes. Let go now; the exit cleanup is idempotent.
                if self.cfg.native_pen:
                    self._stop_drawing("pen gesture refused")
                else:
                    self.killswitch.trigger("command failed or denied")
                await self._let_go_bounded("gesture interrupted")
            elif declined:
                # The user said no: do not look for a way around it.
                self.killswitch.trigger("not confirmed by the user")
            elif self.gate.intent and reason and reason == self.gate.intent.blocked:
                # The user's own scope (read only, or a done with nothing
                # acknowledged after one reminder): another try would not help.
                self.killswitch.trigger("command failed or denied")
            elif self._recoveries >= MAX_RECOVERIES and not self._turn_progress:
                self.killswitch.trigger(f"nothing worked for {MAX_RECOVERIES + 1} turns in a row")
            elif error and not (hint := recoverable(error, s.mode)):
                self.killswitch.trigger("command failed or denied")
            else:
                self._recoveries += 1
                if error:
                    self.feedback.append(f"{cmd.as_written} did not run ({error.split(':')[0]}): {hint}")
                    if error.startswith("stale_target") and not await s.ring.wait_for(lambda f: f.seq > frame.seq, 5):
                        self.killswitch.trigger("no fresh frame")
                else:
                    self.feedback.append(
                        f"{cmd.as_written} was not run ({reason or 'refused'}). Nothing was done for it. Do it another "
                        "way, or say what blocks you.")
        elif cmd.verb == "note":
            await s.publish_tasks()
        elif self.cfg.native_pen and cmd.verb == "move" and self._held_at is not None:
            self._pen_dragged = True  # a gesture written out by hand
        elif self.cfg.native_pen and cmd.verb == "release" and cmd.args["key"] in ("mouse", "all"):
            self._pen_released |= self._pen_dragged
            self._pen_dragged = False
        elif self.cfg.native_pen and cmd.verb == "drag":
            self._pen_released = True

    async def report(self, timing):
        c = timing.clocks()
        await self.executor.s.emit(
            "clock.report",
            cmd_id=timing.extra["cmd_id"],
            obs=c["observation"],
            net=c["transport"],
            inf=c["inference"],
            line=c["line"],
            disp=c["dispatch"],
            app=c["app_response"],
            fb=c["feedback"],
        )

    async def report_updates(self):
        """Re-send clocks that gained app response or feedback since."""
        for t in self.timings:
            if t.app_response_t is not None and t.extra.get("reported") != (
                t.app_response_t,
                t.feedback_t,
            ):
                await self.report(t)
                t.extra["reported"] = (t.app_response_t, t.feedback_t)

    def _asked(self):
        if self.cfg.native_pen and self._pen_question:
            return True  # a question after strokes still goes to the user
        return super()._asked() and not (self.cfg.native_pen and self._pen_continue)

    async def _frame_after(self, t):
        """The first frame taken after time `t`, or None."""
        if t is None:
            return None
        return await self.ring.wait_for(lambda f: f.t > t, self.cfg.app_response_timeout_s)

    async def _turn(self, turn):
        pen = self.executor.pen_progress
        pen.start_turn()
        self._pen_continue = self._pen_question = False
        before = len(self.said)
        refusals = self._recoveries
        self._turn_progress = False
        result = await super()._turn(turn)
        if self._recoveries == refusals or self._turn_progress:
            self._recoveries = 0  # no refused or failed line, or something ran
        elif self._recoveries > refusals + 1:
            self._recoveries = refusals + 1  # one count per turn, however many lines
        if self.cfg.native_pen and not self.killswitch.stopped:
            if self._held_at is not None:
                self._stop_drawing("incomplete pen gesture")
            elif pen.turn_paths and not self.interrupted.is_set():
                # Strokes that change nothing on the canvas mean no drawing
                # tool was active (the open-source agents check the same).
                after = await self._frame_after(pen.last_t)
                if ink_visible(pen.turn_before, after, pen.turn_paths) is False:
                    self._done_summary = None
                    self._pen_continue = True
                    self.feedback.append(
                        f"{len(pen.turn_paths)} strokes were drawn but nothing changed on the canvas: no drawing "
                        "tool was active. Select the pen (钢笔/画笔) first, check it on the screenshot, then draw "
                        "the figure again.")
                else:
                    # A clear statement of partial progress continues the
                    # drawing. A genuine question still hands back to the user.
                    said = self.said[before:]
                    if said and self._done_summary is None and any(needs_user(x) for x in said):
                        self._pen_question = True
                    elif said and unfinished_drawing(said[-1]) and self._done_summary is None:
                        self._pen_continue = True
                        self.feedback.append(
                            f"{pen.strokes} pen strokes so far. Look at the latest view and add ONLY the missing "
                            "parts with new penpath lines on the same canvas. Never redraw earlier strokes.")
        await self.report_updates()
        return result

    async def run(self, task):
        intent = None
        if not self.cfg.dry_run and not self.cfg.guide and not self.cfg.native_pen:
            intent = getattr(self, "revision_intent", None) or StepIntent.for_step(
                task, getattr(self, "request_scope", None))
            if intent.constrained:
                self.gate.intent = intent
                self.cfg.early_done_threshold = None
                self.hints.append(intent.hint())
                if intent.scope.read_only:
                    self.pointer = None
        result = await super().run(task)
        if intent and (intent.blocked or (result.status == "done" and not intent.satisfied())):
            result.status, result.summary, result.verified_p = "unverified", "", None
            result.failure_code = intent.blocked or "missing_effect"
            result.error = {
                "missing_effect": "No matching operation was acknowledged. Check the target before retrying.",
                "duplicate_destination": "An output was already created. Check it before continuing.",
                "read_only": "The request is read-only. No conflicting action was allowed.",
            }[result.failure_code]
        await self.report_updates()
        if result.status == "stopped" and self._pen_interrupted:
            result.failure_code = "drawing_interrupted"
        if result.status == "done" and not self.cfg.dry_run:
            delivery = getattr(self.gate, "delivery", None)
            missing = ""
            if self.cfg.native_pen and not self._pen_released:
                missing = "No completed pen gesture in the target app."
                result.failure_code = "drawing_unavailable"
            elif delivery and delivery.requested and delivery.in_step and not delivery.submitted:
                missing = "No verified Send action. Check the destination and draft."
            if missing:
                result.status, result.summary, result.error = "unverified", "", missing
                result.verified_p = None
        return result

    async def raw(self, lines):
        frame = self.ring.newest()
        if not frame or not lines:
            raise ValueError("need a frame and at least one command")
        table = self.elements.for_frame(frame.width, frame.height) if self.elements else None
        commands = [parse_line(line, width=frame.width, height=frame.height, elements=table) for line in lines]
        if any(not isinstance(c, Command) or "\n" in line or "\r" in line for c, line in zip(commands, lines)):
            raise ValueError("invalid command batch")
        self.task = "Direct commands"
        try:
            for i, cmd in enumerate(commands, 1):
                t = self.clock.now()
                await self._dispatch(cmd, ActionTiming(1, i, cmd.raw, frame.t, t, t, t, t), frame)
                last = self.timings[-1].extra
                if self.interrupted.is_set() or last["verdict"] == "deny" and not last.get("soft"):
                    break
        finally:
            # MCP act, Live act and Insert end here, and the caller then goes
            # back to Listening: never leave the mouse button down.
            await self._let_go_bounded("direct commands ended")
        return self.confirmed

    async def _release_after_stalled_move(self):
        """The move back stalled: send `release mouse` without waiting for
        its acknowledgement. The client runs lines in order, so the button
        goes up after the move, where it went down."""
        s = self.executor.s
        frame = self.ring.newest()
        if s.local or frame is None:
            return
        s.serial += 1
        s.cmd_id = f"c_{s.serial:012d}"
        item = dict(cmd_id=s.cmd_id, line="release mouse", seq=frame.seq, frame_seq=frame.seq, mode=s.mode)
        await s.emit("computer.commands", cmds=[item])
