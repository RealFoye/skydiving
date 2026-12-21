"""Recognize control utterances only at a task's clarification boundary."""
from __future__ import annotations

import re
import unicodedata

from .intent import plain_request, requires_interaction


# These prompts convey no choice or target. A model may be asked once to
# replan from the original task. Never fabricate an answer or an approval.
_START = re.compile(
    r"(?:请问[, ]*)?(?:需要我|要我|要|我|我们|是否|是否能|是否可以|可以|能否|能|可否)?"
    r"(?:现在)?(?:可以|要)?(?:开始|继续)(?:执行|操作|进行)?(?:了)?(?:吗|么|嘛)?"
    r"|(?:shall i|can i|should i|may i|would you like me to|do you want me to) "
    r"(?:start|begin|continue|proceed)(?: now)?"
)
_CHECKPOINT = re.compile(
    r"确认|核对|等我|等一下|先问|问我|允许|同意|授权|批准|审核|检查后|如果|不要|别|不许|暂停"
    r"|发送|发给|付款|购买|删除|移除|上传|覆盖|提交|发布|转账|支付|下单|清空|密码|验证码"
    r"|\b(?:confirm|check with|ask|permission|review|approval|approve|wait|if|before|do not|don't|never"
    r"|send|buy|delete|remove|upload|overwrite|submit|publish|transfer|pay|purchase|password|passcode)\b"
)
_CANCEL_REPLY = re.compile(
    r"(?:请|麻烦)?(?:先)?(?:暂停|停一下|停一停|停下(?:来)?|停止|等一下|等等|等会儿?|取消|算了|不用了|我自己来|"
    r"(?:不要|不用|别)(?:再)?(?:操作|继续|动手?|执行|发(?:送)?(?:出去)?|做|点|点击|写|写入|提交|保存))"
    r"(?:这个任务|当前任务|任务|操作|执行|发送|一下)?(?:了|吧)?"
    r"|(?:please )?(?:wait(?: a moment)?|pause|cancel|stop)(?: (?:this|the|current))?(?: task| action| here| now| please)?"
    r"|(?:please )?(?:don't|do not) (?:act|operate|continue|proceed|send|submit|do it)"
)


def _text(raw: str) -> str:
    return " ".join(unicodedata.normalize("NFKC", raw).casefold().replace("’", "'").split())


def empty_start_prompt(prompt: str, request: str, drawing: bool) -> bool:
    """Only a request to get started. Do not skip choices or user checkpoints."""
    opening = _text(prompt).strip(" ?!。.")
    if not _START.fullmatch(opening):
        return False
    text = _text(plain_request(request))
    return not _CHECKPOINT.search(text) and (drawing or requires_interaction(request))


def cancels_question(answer: str) -> bool:
    """A stop is a complete leading clause. 'Pause button' names a control."""
    first = re.split(r"[,;。.!?]", _text(answer), maxsplit=1)[0].strip()
    return bool(_CANCEL_REPLY.fullmatch(first))
