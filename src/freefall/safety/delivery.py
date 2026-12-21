"""Restrict recognizable delivery controls across apps. No permission grants.

The normal assessment, confirmation and stale-target checks still run. A
coordinate without a control name cannot establish that a message was sent.
"""
import re
from dataclasses import dataclass, field as dataclass_field
from urllib.parse import unquote, urlsplit

from .gate import Verdict

_SEND = re.compile(
    r"发(?:送|微信|一条|个|条|消息|信息|给|一个|邮件)|私信|寄给|"
    # Everyday ways to ask for a message: 跟/和/对/给 someone 说/讲,
    # 回复/回他, 告诉/通知/转告 someone (never "告诉我": that asks the assistant).
    r"(?:跟|和|对|给)(?![\s，,。、]*(?:我|自己))[^，,。；;\s]{1,16}?(?:说|讲|聊)|回复|回(?:他|她|它|一下|个|条|句)|"
    r"(?:告诉|告訴|通知|转告|轉告)(?![\s，,。、；;:：]*(?:一下)?(?:我|自己))|留言|"
    r"\b(?:send|tell|reply|message|text|notify)\b", re.I)
_DRAFT = re.compile(r"草稿|起草|拟一|别发|不发|不要发|不要.{1,8}发送|不用发|先写|先拟|先别|预览|"
                    r"待发送|发不发|暂缓|稍后发|定时|如果|等我|\b(?:draft|don't send|do not send|never send|preview)\b", re.I)
# Drafting words that by themselves mean a message is being written. The
# rest of _DRAFT ("如果", "等我", "先写", "预览", "定时") only holds back a
# send the request asks for; alone they say nothing about messages.
_UNSENT = re.compile(r"草稿|起草|拟一|别发|不发(?![生现展达布表挥行烧热])|不要发|不要.{1,8}发送|不用发|待发送|发不发|"
                     r"稍后发|\b(?:draft|don't send|do not send|never send)\b", re.I)
_COMPOSE = re.compile(r"消息|邮件|私信|聊天|群里|短信|\b(?:email|message|chat|mail|reply)\b", re.I)
_BUTTON = re.compile(r"(?:发送(?:消息|邮件|信息)?|send(?: message| mail| email)?)\s*(?:[（(][^()（）]{1,24}[）)])?", re.I)
BUTTON_REASON = "target is a Send button"


def claims_delivery(text):
    """Catch premature spoken or written claims before the client presents them.

    Task completion always requires a receipt regardless of this wording.
    Progress about earlier work and explanations of failure may still be shown.
    """
    if re.search(r"还没|尚未|没能|无法|未能|未发|不确定|未确认|未核实|"
                 r"\b(?:not|never|cannot|can't|couldn't|wasn't|hasn't|haven't|unsure)\b", text, re.I):
        return False
    return bool(re.search(
        r"已(?:经)?(?:[为替帮给][^，。！？\n]{1,20}?)?(?:成功)?(?:发(?:送|出|给|完|了|(?=[，。！!\s]|$))|送达|寄出|回复|通知)"
        r"|发(?:送)?(?:成功|好了|完毕|完了|出去了)|\b(?:sent|delivered)\b"
        r"|^\s*(?:已(?:经)?完成|done|completed)[\s。.!！]*$", text, re.I))

# Browser navigation. Return in the address bar or a search engine's box
# opens a page or runs a search; it never sends a message.
_NAVIGATION = re.compile(
    r"地址栏|地址及搜索|地址和搜索|位置栏|位置列|地址列|網址列|网址栏|网址或|输入网址|搜尋網路|搜索网页|搜索网络|搜索或输入"
    r"|智能搜索|智慧型搜尋|smart search"
    r"|address ?bar|location ?bar|url ?bar|omnibox|urlfield|addressandsearch|address and search"
    r"|search or (?:enter|type)|search the web"
)
_ADDRESS = re.compile(r"(?:https?://)?(?:[a-z0-9-]+\.)+[a-z]{2,}(?::\d{1,5})?(?:[/?#]\S*)?")
_ENGINE_HOST = re.compile(r"(?:^|\.)(?:baidu|bing|google|sogou|so|sm|duckduckgo|yahoo|yandex|haosou)\.")
_BROWSER = re.compile(r"(?:google )?chrome|safari|(?:microsoft )?edge|firefox|arc|brave|opera|浏览器|瀏覽器")
# Focus the address bar: Cmd/Ctrl+L, Alt+D, F6, a new tab or window.
_ADDRESS_KEYS = ({"cmd", "l"}, {"control", "l"}, {"option", "d"}, {"alt", "d"}, {"f6"},
                 {"cmd", "t"}, {"control", "t"}, {"cmd", "n"}, {"control", "n"})
# Keys that edit text in place and leave focus where it is.
_EDIT_KEYS = {"cmd", "control", "shift", "a", "c", "v", "x", "z", "backspace", "delete", "left", "right", "home", "end"}
_TEXT_ROLES = ("axtextfield", "axsearchfield", "axcombobox", "textbox", "searchbox", "edit", "combobox", "field")


def _control(element):
    return " ".join(str(element.get(k, "")) for k in ("title", "label", "placeholder", "id", "help")).casefold()


def address_field(element):
    """A browser's address bar, by the name the app gives it."""
    if not element:
        return False
    return (str(element.get("role", "")).casefold() in _TEXT_ROLES
            and bool(_NAVIGATION.search(_control(element))))


def text_field(element):
    return bool(element) and str(element.get("role", "")).casefold() in _TEXT_ROLES


def _engine(text):
    """Text entered in the address bar leads to a search engine: search
    terms (the browser's own engine) or an engine's address."""
    t = unquote(str(text).strip()).casefold()
    if not t:
        return False
    if not _ADDRESS.fullmatch(t):
        return True
    return bool(_ENGINE_HOST.search(urlsplit(t if "://" in t else "//" + t).hostname or ""))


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
    # Reserve a submission before handing it to the client to prevent
    # duplicate sends even on a lost reply. Only a successful command
    # receipt counts towards completion of the current step.
    submitted: bool = False
    instruction: str = ""
    typed: str = ""
    expected: str | None = None
    # For a compound task, only the step that actually says to deliver
    # can use the request's intent.
    in_step: bool = True
    # Where typing goes in a browser, as far as the lines show: "address"
    # after a line that focuses the address bar, "engine" on the search
    # engine page reached from it. Kept across the steps of one request.
    browser: bool = False
    field: str = ""
    address: str = ""
    # Reserved bodies are retained across steps to guard against duplicate
    # submission. A later step must obtain its own acknowledgement.
    sent: list = dataclass_field(default_factory=list)
    acknowledged: bool = False
    body_failed: bool = False

    @property
    def missing_receipt(self):
        return self.requested and self.in_step and (not self.acknowledged or self.body_failed)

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
        composing = send or bool(_UNSENT.search(direct) or _COMPOSE.search(direct))
        return cls(send and not draft, composing, instruction=text, expected=expected)

    def begin_step(self, text, inputs):
        step = self.for_request(text)
        self.in_step = step.requested
        self.composing = step.composing
        self.typed = ""
        self.acknowledged = self.body_failed = False
        self.instruction = text
        self.expected = step.expected
        if self.in_step and self.expected is None and len(inputs) == 1:
            # The upstream step, not the action planner, owns the final text.
            self.expected = next(iter(inputs.values()))

    def navigates(self, cmd):
        """Typing goes to the address bar or a search engine's page."""
        if cmd.verb == "el_type":
            element = cmd.args.get("element")
            return address_field(element) or search_field(element) or self.field == "engine"
        return cmd.verb == "type" and self.field in ("address", "engine")

    def track(self, cmd, keys, *, app=None, field=False):
        """Follow where keyboard input goes, in dispatch order, after a line
        is allowed. `app`: the app the client reports in front. `field`: a
        click lands on a text field."""
        verb, args = cmd.verb, cmd.args
        if verb == "open":
            target = str(args.get("text", "")).strip().casefold()
            site = bool(_ADDRESS.fullmatch(target))
            self.browser = bool(_BROWSER.fullmatch(target)) or site
            self.field = "engine" if site and _engine(target) else ""
            return
        if verb in ("wait", "say", "note", "done", "inspect", "box", "scroll", "move", "point"):
            return
        browser = self.browser or bool(app and _BROWSER.fullmatch(str(app).strip().casefold()))
        if verb == "press":
            if keys in _ADDRESS_KEYS:
                self.field, self.address = ("address", "") if browser else ("", "")
            elif keys == {"return"}:
                if self.field == "address":
                    self.field = "engine" if _engine(self.address) else ""
            elif not keys <= _EDIT_KEYS:
                self.field = ""  # a shortcut may move focus anywhere
            return
        if verb in ("type", "el_type"):
            element = args.get("element")
            if verb == "el_type" and address_field(element):
                self.field, self.address = "address", ""
            elif verb == "el_type" and not (search_field(element) or self.field == "engine"):
                self.field = ""
            if self.field == "address":
                text = args.get("text", "")
                self.address += text.rstrip("\r\n")
                if text.endswith(("\n", "\r")):
                    self.field = "engine" if _engine(self.address) else ""
            return
        element = args.get("element")
        if verb in ("el_focus", "el_press") and address_field(element):
            self.field, self.address = "address", ""
        elif not (verb in ("click", "double") and field and self.field == "engine"):
            self.field = ""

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
        # A failed write may have left a different draft in the field.
        # Clearing typed must not turn Return into an ordinary keystroke.
        enter = ("return" in keys and "shift" not in keys and (self.typed or self.body_failed)
                 and not (search and keys == {"return"}))
        multiline = (cmd.verb in ("type", "el_type") and any(c in cmd.args["text"] for c in "\n\r")
                     and not (self.navigates(cmd) and "\n" not in cmd.args["text"].rstrip("\r\n")))
        if not (button or self.composing and (shortcut or enter or multiline)):
            return verdict, False
        if self.submitted and (not self.typed.strip() or self.typed in self.sent):
            return Verdict("deny", "That message was already sent. Check the conversation before retrying."), False
        if not self.requested or not self.in_step:
            return Verdict("deny", "No delivery requested for this step."), False
        if self.expected is not None and self.typed != self.expected:
            return Verdict("deny", "Message differs from the approved text or previous step."), False
        if not self.typed.strip():
            return Verdict("deny", "No message body to verify."), False
        if cmd.verb in ("double", "hold", "release") or multiline:
            return Verdict("deny", "Use one explicit Send action."), False
        return Verdict("confirm", "delivery review", verdict.risk, verdict.decision_ms, verdict.backend), True
