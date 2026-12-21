"""Adapter for the ChatGPT desktop app's documented `Stop` hook.

Contract (learn.chatgpt.com/docs/hooks): one JSON object on stdin with
`hook_event_name`, `session_id`, `turn_id`, `stop_hook_active` and
`last_assistant_message` (string or null). A Stop hook that exits 0 must
print JSON on stdout. We print `{}` and exit 0 on every path, including
errors, so this hook can never block or alter the agent's turn.
"""

from __future__ import annotations

import hashlib
import json
import logging
import time
from dataclasses import dataclass
from typing import Any, TextIO

from . import backends
from .config import Config, state_dir
from .speechify import speechify

log = logging.getLogger(__name__)

HOOK_OK = "{}"


@dataclass(frozen=True)
class StopEvent:
    event: str
    session_id: str
    turn_id: str
    message: str | None


def parse_payload(raw: str) -> StopEvent:
    data: Any = json.loads(raw)
    if not isinstance(data, dict):
        raise ValueError("hook payload is not a JSON object")
    message = data.get("last_assistant_message")
    if message is not None and not isinstance(message, str):
        raise ValueError("last_assistant_message is not a string")
    return StopEvent(
        event=str(data.get("hook_event_name", "")),
        session_id=str(data.get("session_id", "")),
        turn_id=str(data.get("turn_id", "")),
        message=message,
    )


def is_muted() -> bool:
    return (state_dir() / "muted").exists()


def set_muted(muted: bool) -> None:
    flag = state_dir() / "muted"
    if muted:
        flag.touch()
    else:
        flag.unlink(missing_ok=True)


def _probe(event: StopEvent) -> None:
    """Record that a hook fired, without recording what was said."""
    record = {
        "time": time.strftime("%Y-%m-%dT%H:%M:%S%z"),
        "event": event.event,
        "session": hashlib.sha256(event.session_id.encode()).hexdigest()[:12],
        "has_message": event.message is not None,
        "message_chars": len(event.message or ""),
    }
    with (state_dir() / "probe.jsonl").open("a") as handle:
        handle.write(json.dumps(record) + "\n")


def handle(
    raw: str,
    config: Config,
    *,
    probe: bool = False,
    backend: backends.Backend | None = None,
) -> str | None:
    """Process one payload. Returns the text spoken (or planned), else None."""
    event = parse_payload(raw)
    if probe:
        _probe(event)
        return None
    if event.event and event.event not in {"Stop", "SubagentStop"}:
        return None
    if not config.hook.enabled or is_muted():
        return None
    text = speechify(event.message or "", config.hook.max_chars, config.speech.address)
    if not text:
        return None
    chosen = backend or backends.choose(
        config, allow_cloud=config.hook.allow_cloud, wait=False
    )
    chosen.speak(text)
    return text


def run(stdin: TextIO, stdout: TextIO, config_loader: Any, *, probe: bool = False) -> int:
    """Entry point used by the CLI. Always prints `{}` and returns 0."""
    try:
        handle(stdin.read(), config_loader(), probe=probe)
    except Exception:  # noqa: BLE001 - a voice failure must never break the agent
        logging.getLogger(__name__).exception("hook failed")
    stdout.write(HOOK_OK + "\n")
    stdout.flush()
    return 0
