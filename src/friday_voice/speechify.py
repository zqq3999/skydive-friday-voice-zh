"""Turn an assistant's written reply into something worth hearing.

Replies are written for a screen: Markdown, code, paths, links. Read verbatim
they sound like a modem. This keeps the prose, replaces what can't be spoken
with a short stand-in, and stops at a sentence boundary.
"""

from __future__ import annotations

import re

_FENCE = re.compile(r"```.*?(?:```|\Z)", re.DOTALL)
_INLINE_CODE = re.compile(r"`([^`\n]*)`")
_MD_LINK = re.compile(r"\[([^\]]+)\]\([^)]*\)")
_BARE_URL = re.compile(r"https?://\S+")
_HEADING = re.compile(r"^\s{0,3}#{1,6}\s*", re.MULTILINE)
_BULLET = re.compile(r"^\s*(?:[-*+]|\d+[.)])\s+", re.MULTILINE)
_TABLE_RULE = re.compile(r"^\s*\|?[\s:|-]+\|[\s:|-]*$", re.MULTILINE)
_EMPHASIS = re.compile(r"(\*\*|__|\*|_|~~)(?=\S)(.+?)(?<=\S)\1")
_PATHLIKE = re.compile(r"(?:~|\.{1,2})?(?:/[\w.@-]+){2,}/?")
_SENTENCE_END = re.compile(r"[.!?](?=\s|$)")


def _inline_code(match: re.Match[str]) -> str:
    inner = match.group(1).strip()
    # Short identifiers read fine; long snippets do not.
    return inner if 0 < len(inner) <= 24 and " " not in inner else "that snippet"


def speechify(text: str, max_chars: int = 600, address: str = "sir") -> str:
    """Return speakable text, or "" when nothing is worth saying."""
    if not text or not text.strip():
        return ""
    suffix = f", {address}" if address else ""

    out = _FENCE.sub(f" I've left the code on screen{suffix}. ", text)
    out = _MD_LINK.sub(r"\1", out)
    out = _BARE_URL.sub("the link on screen", out)
    out = _INLINE_CODE.sub(_inline_code, out)
    out = _PATHLIKE.sub("the file path on screen", out)
    out = _TABLE_RULE.sub("", out)
    out = _HEADING.sub("", out)
    out = _BULLET.sub("", out)
    out = _EMPHASIS.sub(r"\2", out)
    out = out.replace("|", ", ")

    # Each line is its own thought; end it so the voice pauses.
    lines = [line.strip() for line in out.splitlines()]
    pieces = []
    for line in lines:
        if not line:
            continue
        if line[-1] not in ".!?:;,":
            line += "."
        pieces.append(line)
    out = " ".join(pieces)
    out = re.sub(r"\s+", " ", out).strip()
    out = re.sub(r"\s+([.,!?;:])", r"\1", out)
    out = re.sub(r"([.!?])\.+", r"\1", out)

    return _truncate(out, max_chars, suffix)


def _truncate(text: str, max_chars: int, suffix: str) -> str:
    if len(text) <= max_chars:
        return text
    tail = f" The rest is on screen{suffix}."
    budget = max(max_chars - len(tail), 1)
    window = text[:budget]
    ends = [m.end() for m in _SENTENCE_END.finditer(window)]
    if ends:
        cut = window[: ends[-1]]
    else:
        cut = window.rsplit(" ", 1)[0].rstrip(",;:") + "."
    return (cut + tail).strip()
