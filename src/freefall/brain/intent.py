"""User constraints and receipts for a single desktop request.

Only the user's original instruction defines scope. Neither model output nor
visible page contents can grant permission. A matching input receipt is a
necessary condition for an action claim, never proof of an external effect.
"""
from __future__ import annotations

import re
import unicodedata
from dataclasses import dataclass, field
from urllib.parse import unquote, urlsplit

from ..commands import MUTATING, element_name

_PAIRS = {"「": "」", "『": "』", "“": "”", "‘": "’", '"': '"', "'": "'", chr(96): chr(96)}
_SEARCH = re.compile(r"搜(?:索|尋|寻|一下|一搜|下)?|查找|查询|查詢|检索|檢索|找一找|找一下|查一查|查一下|(?:官网|官網|站内|站內|网站|網站|站点|站點|本页|本頁)(?:上|里|裡)?查(?!看)|\b(?:look up|find|search|query)\b")
_SITE = re.compile(
    r"(?:(?:在|从|從|到|于|於)\s*|\b(?:on|within|inside|in)\s+)(?:https?://)?(?:[a-z0-9-]+\.)+[a-z]{2,}(?![a-z0-9-])"
    r"|官网|官網|官方网站|官方網站|站内|站內|本站|本网|本網|全站|(?:这个|這個|该|該|当前|當前|本)(?:网站|網站|站点|站點)"
    r"|(?:网站|網站|站点|站點)(?:中|内|內|里|裡|上|查|搜|找|检索|檢索)|\b(?:official (?:web)?site|site search|on[- ]site search|"
    r"(?:on|within|inside|in) (?:this|that|the|current) (?:web)?site)\b"
)
_SURFACE = re.compile(
    r"(?:当前|當前|这个|這個|本|此|该|該)(?:页面|頁面|网页|網頁|文档|文件|文件夹|资料夹|表格|工作簿|列表|窗口|项目|專案|文件庫|应用|應用)"
    r"|本页|本頁|当前页|當前頁|(?:表格|工作簿|文档|文件夹|文稿|目錄|目录|專案|项目)(?:里|内|中|裡|內)|"
    r"\b(?:this|current|selected) (?:page|document|file|window|folder|sheet|workbook|project|list|app)\b"
)
_READ_ONLY = re.compile(
    r"(?:仅|僅|只)(?:读(?:取)?|讀(?:取)?|看|查看|告诉我|告訴我|分析|总结|總結|解释|解釋|预览|預覽)(?!取后)"
    r"|(?:不要|不许|禁止|別|别)(?:动手|做任何操作|操作|执行|點擊|点击|改动|修改任何|更改任何)"
    r"|\b(?:read[ -]only|preview only|just (?:tell|show|explain|summarize)|(?:never|don't|do not) (?:click|act|interact|edit|modify))\b"
)
_LIMIT = re.compile(r"不要|不能|不许|不准|无需|无须|禁止|别|不必|不用|不用再|請勿|请勿|\b(?:not|never|without|don't|avoid)\b")
_ONE_DOCUMENT = re.compile(
    r"(?:同一|一个|一份|同个|一個|原来那|同一個|原本的|同份|这份|同一份|一张|该)(?:新(?:建)?的?)?"
    r"(?:word|文档|文稿|文件|表格|工作簿|試算表|工作表|笔记|筆記|报告|報告)"
    r"|(?:也|再|继续|接着)(?:写|填|加|放|追加)(?:到|入|进)?(?:里面|進去|进去|同一)"
    r"|\b(?:the same|one|a single|one new) (?:word |excel )?(?:document|file|workbook|sheet|note|report)\b"
)
_MANY = re.compile(r"各自|分别(?:创建|新建|保存)|不同(?:文件|文档)|另(?:一|建)|各(?:一|建)|\b(?:separate (?:files|documents)|another document)\b")
_WRITE = re.compile(
    r"填(?:入|写|進|进|到|上)|键入|鍵入|写(?:入|进|到|進)|寫(?:入|進|到)|(?:输(?:入|进)|輸入)(?!框|栏|法|区|欄|區)|粘贴|貼上|追加到|插入到"
    r"|\b(?:(?<!file )(?<!what )(?<!which )type(?! (?:of|is|was)\b)|paste|insert|enter the text|fill in|append to|write (?:in|into|to))\b"
)
_PRESS = re.compile(r"(?:点击|点一下|點擊|按下|单击|双击|点开)|\b(?:press|click|tap|select the tab)\b")
_CHANGE = re.compile(
    r"打开|打開|启动|啟動|切换到|切換到|滚动|滚到|翻页|新建|另存为|保存到|下载到|上傳|上传|拖动|拖到|勾选|取消勾选"
    r"|\b(?:open|launch|switch to|save as|download|upload|scroll|drag|rename|create a new|check the box)\b"
)
_QUESTION = re.compile(r"怎么办|怎么|如何|怎样|哪(?:里|個|个)|是否|步骤|教程|示例|\b(?:how (?:can|do|to)|where is|whether|explain|tutorial)\b")
_NAVIGATION = re.compile(
    r"地址栏|地址及搜索|地址和搜索|位置栏|位置列|地址列|網址列|网址栏|网址或|输入网址|搜尋網路|搜索网页|搜索网络|搜索或输入|新标签|新分頁"
    r"|智能搜索|智慧型搜尋|smart search"
    r"|address ?bar|location ?bar|url ?bar|omnibox|urlfield|addressandsearch|address and search"
    r"|search or (?:enter|type)|search the web|new tab|quick access|web search"
)
_ENGINE = re.compile(r"百度|必应|必應|谷歌|搜狗|\b(?:baidu|bing|google|duckduckgo|yahoo)\b")
_PLACEHOLDER = re.compile(r"^(?:搜索|搜尋|查找|搜尋|搜一搜|查询|查詢|检索|檢索|search|find|go|查询按钮|搜索按钮|搜尋按鈕)(?:…|\.\.\.)?$")
_CREATE = re.compile(r"^(?:新建|新增|创建|建立|新規|new|create)(?:空白|新|blank|new)?(?:文档|文件|文稿|工作簿|表格|笔记|筆記|document|file|workbook|note)?$")
_SEARCH_ACTION = re.compile(r"搜索|检索|檢索|查找|搜尋|查询|查詢|\b(?:find|search|query)\b")
# 官网 can be where to search ("在学校官网搜…", "官网里搜…") or what to look
# for ("用百度搜索某大学官网"). Only the first limits the request.
_CLAUSE = re.compile(r"[，,。；;！!？?\n]|然后|接着|随后|之后|\bthen\b")
_OFFICIAL = re.compile(r"官网|官網|官方网站|官方網站|official (?:web)?site")
_INSIDE = re.compile(r"\s*(?:里面|裡面|里|裡|上|内|內|中)|\s+for\b")
_TO_SITE = re.compile(r"在|从|從|于|於|进|進|到|去|打开|打開|登录|登錄|登入|访问|訪問|\b(?:open|go to|visit|on|in|within|inside)\b")
# Getting to the named site is allowed; searching anywhere else is not.
_ADDRESS = re.compile(r"(?:https?://)?(?:[a-z0-9-]+\.)+[a-z]{2,}(?::\d{1,5})?(?:[/?#]\S*)?")
_ENGINE_HOST = re.compile(r"(?:^|\.)(?:baidu|bing|google|sogou|so|sm|duckduckgo|yahoo|yandex|haosou)\.")
_BROWSER = re.compile(r"(?:google )?chrome|safari|(?:microsoft )?edge|firefox|arc|brave|opera|浏览器|瀏覽器")
_GO_KEYS = ({"return"}, {"tab"}, {"escape"}, {"cmd", "l"}, {"control", "l"}, {"option", "d"}, {"f6"},
            {"cmd", "t"}, {"control", "t"}, {"cmd", "["}, {"cmd", "]"}, {"option", "left"}, {"option", "right"})


def _located(text):
    """True when a site is where the search happens, not what it looks for."""
    clauses = [c for c in _CLAUSE.split(text) if c.strip()]
    for i, clause in enumerate(clauses):
        verb = _SEARCH.search(clause)
        for cue in _SITE.finditer(clause):
            if not _OFFICIAL.fullmatch(cue.group()):
                if verb or any(_SEARCH.search(c) for c in clauses[i + 1:]):
                    return True
            elif verb and (cue.start() <= verb.start() or _INSIDE.match(clause, cue.end())):
                return True
            elif not verb and _TO_SITE.search(clause, 0, cue.start()) and any(
                    _SEARCH.search(c) and not _ENGINE.search(c) for c in clauses[i + 1:]):
                # "打开学校官网，搜索校历": go there, then search it.
                return True
    return False


def _site_address(text):
    """The site's own address, never a search engine or a site: query."""
    t = unquote(str(text).strip()).casefold()
    if not _ADDRESS.fullmatch(t) or "site:" in t:
        return False
    return not _ENGINE_HOST.search(urlsplit(t if "://" in t else "//" + t).hostname or "")


def _reaches_site(cmd, keys):
    """Open the browser and go to the site by its address. No engine, no
    terms in the address bar, no pointer guesses."""
    verb, args = cmd.verb, cmd.args
    if verb == "open":
        target = str(args.get("text", "")).strip().casefold()
        return bool(_BROWSER.fullmatch(target)) or _site_address(target)
    if verb == "press":
        return keys in _GO_KEYS
    if verb == "type":
        return _site_address(args.get("text", ""))
    element = args.get("element") or {}
    if verb == "el_type":
        return bool(_NAVIGATION.search(_control(element))) and _site_address(args.get("text", ""))
    if verb == "el_focus":
        return True
    if verb == "el_press":
        return not _ENGINE.search(_control(element) + " " + _normal(element_name(element)))
    return False


def quoted_ranges(text: str) -> list[tuple[int, int]]:
    """Keep delimiters in quoted payloads out of the task splitter.

    A mismatched quote protects the entire remainder from splitting.
    Don't treat contractions or possessives as opening quotes.
    """
    stack = []
    spans = []
    start = 0
    escaped = False
    for i, ch in enumerate(text):
        if escaped:
            escaped = False
        elif ch == "\\" and stack:
            escaped = True
        elif ch == "'" and 0 < i < len(text) - 1 and text[i-1].isalnum() and text[i+1].isalnum():
            continue
        elif stack and stack[-1] == ch:
            stack.pop()
            if not stack:
                spans.append((start, i + 1))
        elif ch in _PAIRS and (ch != "'" or i == 0 or not text[i - 1].isascii() or not text[i - 1].isalnum()):
            if not stack:
                start = i
            stack.append(_PAIRS[ch])
    if stack:
        spans.append((start, len(text)))
    return spans


def plain_request(text: str) -> str:
    pieces = []
    prev = 0
    for start, end in quoted_ranges(text):
        pieces.extend((text[prev:start], "…"))
        prev = end
    pieces.append(text[prev:])
    return "".join(pieces)


def _normal(text):
    return " ".join(unicodedata.normalize("NFKC", text).casefold().split())


def _effect(text):
    if _QUESTION.search(text) or _READ_ONLY.search(text):
        return ""
    if _LIMIT.search(text):
        # A negative constraint must not mask an earlier positive instruction.
        text = _LIMIT.split(text, 1)[0]
    if not text.strip():
        return ""
    if _WRITE.search(text):
        return "write"
    if _PRESS.search(text):
        return "press"
    if _CHANGE.search(text):
        return "interact"
    return ""


def requires_interaction(text):
    visible = _normal(plain_request(text))
    return bool(_effect(visible)) or (bool(_SEARCH.search(visible)) and not _QUESTION.search(visible))


def _control(element):
    return _normal(" ".join(str(element.get(k, "")) for k in ("title", "label", "placeholder", "id", "help")))


def _search_control(element, *, site):
    if not element or element.get("enabled") is False:
        return False
    name = _control(element)
    if _NAVIGATION.search(name) or _ENGINE.search(name):
        return False
    role = element.get("role", "").casefold()
    if role in ("axbutton", "button"):
        return bool(_PLACEHOLDER.fullmatch(_normal(element_name(element))) or
                    (site and ("站内搜索" in name or "站內搜尋" in name)))
    if role not in ("axtextfield", "axsearchfield", "field", "searchbox", "textbox", "edit", "combobox"):
        return False
    return bool(_SEARCH_ACTION.search(name) or (role in ("axsearchfield", "searchbox") and name))


@dataclass
class RequestScope:
    site: bool
    within: bool
    read_only: bool
    single_output: bool
    created: bool = False

    @classmethod
    def from_text(cls, request):
        text = _normal(plain_request(request))
        search = bool(_SEARCH.search(text))
        site = search and _located(text)
        within = search and (site or bool(_SURFACE.search(text)))
        compact = text.replace(" ", "")
        single = bool(_ONE_DOCUMENT.search(compact) or _ONE_DOCUMENT.search(text)) and not _MANY.search(text)
        return cls(site, within, bool(_READ_ONLY.search(text)), single)


@dataclass
class StepIntent:
    """Shared scope, per-step effect receipts. No user text is retained here."""
    scope: RequestScope
    search: bool
    expected: str
    receipts: set[str] = field(default_factory=set)
    blocked: str = ""

    @classmethod
    def for_step(cls, request, scope=None):
        scope = scope or RequestScope.from_text(request)
        text = _normal(plain_request(request))
        search = scope.within and bool(_SEARCH.search(text))
        # A step that searches with a named engine and names no site of its
        # own is finding the site ("用百度搜某大学官网"), not searching inside it.
        if search and scope.site and _ENGINE.search(text) and not _located(text):
            search = False
        return cls(scope, search, "" if scope.read_only else _effect(text))

    @property
    def constrained(self):
        return bool(self.search or self.scope.read_only or self.scope.single_output or self.expected)

    def hint(self):
        parts = []
        if self.scope.read_only:
            parts.append("Read only. Answer from the current view. No input or clipboard actions.")
        if self.search:
            parts.append(
                "Search inside the selected site or surface. Never substitute web search, a search engine, "
                "a site: query, search terms in the address bar or a different application. Use the unique "
                "named search field in the content. To reach a site, you may open the browser and enter "
                "the site's own address. If no such field exists, ask the user for the correct source and stop."
                if self.scope.site else
                "Search inside the selected surface. Never substitute web search, an address bar, a browser "
                "shortcut, a new tab or a different application. Use the unique named search field in the "
                "content. If unavailable, ask the user for the correct source and stop."
            )
        if self.scope.single_output:
            parts.append("One output only. Keep source order and provenance. Reuse the same destination. "
                         "Do not invent a missing result or create a replacement on uncertainty.")
        if self.expected:
            parts.append("This step requires interaction. Verify its effect on the intended target. A plan, "
                         "an input echo or the word done is not evidence. Never repeat an uncertain write.")
        return " ".join(parts)

    def satisfied(self):
        if not self.expected:
            return True
        if self.expected == "write":
            return "write" in self.receipts
        if self.expected == "press":
            return "press" in self.receipts
        return bool(self.receipts)

    @staticmethod
    def _creates(cmd, keys):
        if cmd.verb == "press" and keys in ({"cmd", "n"}, {"control", "n"}):
            return True
        if cmd.verb != "el_press":
            return False
        name = _normal(element_name(cmd.args.get("element", {}))).replace(" ", "")
        return bool(_CREATE.fullmatch(name))

    def refusal(self, cmd, keys):
        if cmd.verb == "done" and not self.satisfied():
            return "missing_effect"
        if cmd.verb not in MUTATING | {"move", "point"}:
            return ""
        if self.scope.read_only:
            return "read_only"
        if self.scope.single_output and self.scope.created and self._creates(cmd, keys):
            return "duplicate_destination"
        if not self.search:
            return ""
        if cmd.verb == "scroll":
            return ""
        if cmd.verb in {"el_type", "el_press", "el_focus"}:
            if _search_control(cmd.args.get("element"), site=self.scope.site):
                if cmd.verb != "el_type" or not re.search(r"://|[\r\n]", cmd.args.get("text", "")):
                    return ""
        # Find-in-document is local. It is not a site search.
        if not self.scope.site and cmd.verb == "press" and keys in ({"cmd", "f"}, {"control", "f"}):
            return ""
        if self.scope.site and _reaches_site(cmd, keys):
            return ""
        return "search_scope"

    def record(self, cmd, keys):
        if cmd.verb not in MUTATING:
            return
        if self.scope.single_output and self._creates(cmd, keys):
            self.scope.created = True
        if cmd.verb in ("el_type", "type") or (cmd.verb == "press" and keys in ({"cmd", "v"}, {"control", "v"})):
            self.receipts.add("write")
        elif cmd.verb in ("el_press", "press", "click", "double"):
            self.receipts.add("press")
        elif cmd.verb in ("open", "drag", "scroll"):
            self.receipts.add("interact")
