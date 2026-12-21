"""One-request teaching intent, independent of the user's selected control mode.

Only direct wording at the start or a stand-alone no-action clause can
select it. "Search for how to ..." and quoted payloads are still ordinary
requests. Unmatched text goes through all the existing checks.
"""
from __future__ import annotations

import re
import unicodedata

from .intent import plain_request

_BREAK = re.compile(r"[\n,;.!?。！？]+")
_ZH_OPEN = re.compile(
    r"^(?:(?:请问|請問|请你|請你|你能不能|麻烦你|麻煩你|麻烦|麻煩|请|請|能不能|能否|可以|可否|你能|你可以|帮我|幫我)[,。 ]*){0,3}"
)
_ZH_GUIDE = re.compile(
    r"^(?:(?:只|仅|僅)(?:告诉我|告訴我|解释|解釋|说明|說明|教我|给我指引|給我指引"
    r"|指引|指导|指導|(?:给|給|提供)(?:我)?(?:步骤|步驟))"
    r"|(?:先)?(?:教我|指给我看|指給我看|给我指引|給我指引|指导我|指導我)"
    r"|(?:先)?(?:告诉我|告訴我|我只想知道|我想知道|我该|我該|我应该|我應該|我可以|我想问|我想問|解释一下|解釋一下)?"
    r"(?!(?:怎么|怎麼|怎样|怎樣)都(?:行|可以|好)(?:[,。;!?]|$))(?:怎么|怎麼|怎样|怎樣|如何|在哪[里裡儿兒]?|哪里可以|哪裡可以))"
)
_ZH_WHERE = re.compile(
    r"^(?:指出|指一下|告诉我|告訴我|请问|請問|这个|這個|那个|那個|…)?"
    r"[^,;。!?！？]{0,38}(?:按钮|按鈕|选项|選項|工具|功能|菜单|選單|入口|开关|開關|设置|設定|…)"
    r"在(?:哪里|哪裡|哪儿|哪兒|哪)(?:呢|啊|呀|吗|嗎)?[?!。！？]*$"
)
# Location queries may start with the control name. Do not misclassify
# an instruction to search or write that happens to end with this question.
_ZH_ACT = re.compile(r"^(?:搜|查|用|去|打开|打開|写|寫|输入|輸入|点击|點擊|在|把|给|給|帮忙搜|傳|发|發|找)")
_EN_GUIDE = re.compile(
    r"^(?:please )?(?:(?:can|could|would|will) you (?:please )?)?(?:just |only )?"
    r"(?:(?:tell|show) me (?:how|where|what|which|when)|(?:guide|walk|talk) me through|teach me"
    r"|explain (?:how|where|what|which)|how (?:can|do|would|should|could) i|where (?:is|are|can i|do i))\b"
)
_NO_ACTION = re.compile(
    r"(?:请|請)?(?:先)?(?:不要|请勿|請勿|别|別|不用|禁止|无需|無需|不要再)"
    r"(?:直接|替我|为我|為我|帮我|幫我|自行|实际|實際|亲自|親自|自己|进行|進行){0,2}"
    r"(?:做)?(?:任何)?(?:操作|动手|動手|执行|執行|点击|點擊|动鼠标|動滑鼠)(?:了|哦|啊)?"
    r"|(?:please )?(?:don't|do not|never) (?:act|operate|do (?:it|that) for me|do anything|perform any actions?"
    r"|take (?:any )?actions?|click(?: anything)?|interact)"
    r"|(?:guidance|instructions|explanation) only"
)


def guide_request(text: str) -> bool:
    """True means explain/point only, never authorize an action."""
    # Mask titles, quoted searches and document contents before punctuation
    # normalization. Keep apostrophes inside English contractions.
    raw = unicodedata.normalize("NFKC", text).casefold()
    visible = plain_request(raw).replace("’", "'")
    normal = " ".join(visible.split())
    if _EN_GUIDE.match(normal):
        return True
    zh = _ZH_OPEN.sub("", normal.replace(" ", ""), count=1)
    if _ZH_GUIDE.match(zh) or (not _ZH_ACT.match(zh) and _ZH_WHERE.fullmatch(zh)):
        return True
    return any(_NO_ACTION.fullmatch(" ".join(piece.split())) or _NO_ACTION.fullmatch("".join(piece.split()))
               for piece in _BREAK.split(visible) if piece.strip())
