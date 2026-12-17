"""Restrict recognizable delivery controls across apps. No permission grants.

The normal assessment, confirmation and stale-target checks still run. A
coordinate without a control name cannot establish that a message was sent.
"""
import re
from dataclasses import dataclass

from .gate import Verdict

_SEND = re.compile(r"发(?:送|微信|一条|个|条|消息|信息|给|一个|邮件)|私信|寄给|\bsend\b", re.I)
_DRAFT = re.compile(r"草稿|起草|拟一|别发|不发|不要发|不要.{1,8}发送|不用发|先写|先拟|先别|预览|"
                    r"待发送|发不发|暂缓|稍后发|定时|如果|等我|\b(?:draft|don't send|do not send|never send|preview)\b", re.I)
_COMPOSE = re.compile(r"消息|邮件|私信|聊天|群里|短信|\b(?:email|message|chat|mail|reply)\b", re.I)
_BUTTON = re.compile(r"(?:发送(?:消息|邮件|信息)?|send(?: message| mail| email)?)\s*(?:[（(][^()（）]{1,24}[）)])?", re.I)
BUTTON_REASON = "target is a Send button"


def search_field(element):
    if not element:
        return False
    role = str(element.get("role", "")).lower()
    return role in ("axsearchfield", "searchbox") or (
        role in ("axtextfield", "textbox") and any(
            str(element.get(k, "")).lower() in ("搜索", "查找", "search", "find")
            for k in ("placeholder", "title", "label")))


def send_target(cmd, targets):
    if cmd.verb not in ("el_press", "click", "double", "press", "hold", "release"):
        return False
    for element in (*targets, cmd.args.get("element")):
        if not element or "button" not in str(element.get("role", "")).lower():
            continue
        if any(_BUTTON.fullmatch(str(element.get(key, "")).strip()) for key in ("title", "label", "name")):
            return True
    return False


@dataclass
class Delivery:
    requested: bool
    composing: bool
    submitted: bool = False
    instruction: str = ""
    typed: str = ""
    expected: str | None = None
    # For a compound task, only the step that actually says to deliver
    # can use the request's intent.
    in_step: bool = True

    @classmethod
    def for_request(cls, text):
        direct = re.sub(r'“[^”]*”|「[^」]*」|"[^"]*"|‘[^’]*’', "", text)
        send = bool(_SEND.search(direct))
        draft = bool(_DRAFT.search(direct))
        if draft and re.match(r"^(先写|先拟|first draft)", direct, re.I):
            # "First draft ... then send the result" explicitly asks for both.
            tail = re.split(r"然后|最后|再把|接着|\bthen\b", direct, flags=re.I)[-1]
            draft = tail == direct or not _SEND.search(tail) or bool(_DRAFT.search(tail))
        quoted = re.findall(r'“([^”]+)”|「([^」]+)」|"([^"]+)"|‘([^’]+)’', text)
        expected = None
        if len(quoted) == 1 and re.search(r'(?:说|正文|内容|消息|信息|message|saying)\s*[:：,，]?\s*[“「"‘]', text, re.I):
            expected = "".join(quoted[0])
        return cls(send and not draft, send or draft or bool(_COMPOSE.search(direct)),
                   instruction=text, expected=expected)

    def begin_step(self, text, inputs):
        step = self.for_request(text)
        self.in_step = step.requested
        self.composing = step.composing
        self.typed = ""
        self.instruction = text
        self.expected = step.expected
        if self.in_step and self.expected is None and len(inputs) == 1:
            # The upstream step, not the action planner, owns the final text.
            self.expected = next(iter(inputs.values()))

    def review(self):
        if re.search(r"[\u4e00-\u9fff]", self.instruction):
            return f"请核对目标窗口与正文\n{self.instruction}\n拟发送「{self.typed}」"
        return f"Check the destination and message\n{self.instruction}\nProposed message: {self.typed}"

    def check(self, cmd, verdict, keys, *, search=False):
        # Called in dispatch order, never in a parallel risk assessment.
        if verdict.action == "deny":
            return verdict, False
        button = verdict.reason == BUTTON_REASON or send_target(cmd, ())
        shortcut = verdict.reason.startswith("sends:")
        enter = ("return" in keys and "shift" not in keys and self.typed
                 and not (search and keys == {"return"}))
        multiline = cmd.verb in ("type", "el_type") and any(c in cmd.args["text"] for c in "\n\r")
        if self.submitted and self.in_step and cmd.verb in ("click", "double", "el_press", "type", "el_type"):
            return Verdict("deny", "Delivery attempted. Check the result before any more edits."), False
        if not (button or self.composing and (shortcut or enter or multiline)):
            return verdict, False
        if self.submitted:
            return Verdict("deny", "Delivery already attempted. Check the conversation before retrying."), False
        if not self.requested or not self.in_step:
            return Verdict("deny", "No delivery requested for this step."), False
        if self.expected is not None and self.typed != self.expected:
            return Verdict("deny", "Message differs from the approved text or previous step."), False
        if not self.typed.strip():
            return Verdict("deny", "No message body to verify."), False
        if cmd.verb in ("double", "hold", "release") or multiline:
            return Verdict("deny", "Use one explicit Send action."), False
        return Verdict("confirm", "delivery review", verdict.risk, verdict.decision_ms, verdict.backend), True
