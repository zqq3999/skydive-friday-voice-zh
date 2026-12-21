"""MiMo TTS backend. Cloud use is opt-in; no text or keys are logged here."""
from __future__ import annotations

import base64
import binascii
import json
import os
import stat
import subprocess
import tempfile
import urllib.error
import urllib.request
from dataclasses import dataclass

from .backends import SpeechError, _play
from .config import MimoSettings

API_URL = "https://api.xiaomimimo.com/v1/chat/completions"
KEYCHAIN_SERVICE = "friday-mimo"
KEYCHAIN_ACCOUNT = "api-key"

def mimo_api_key() -> str | None:
    """Read an explicitly configured key from the environment, local file, or macOS Keychain."""
    key = os.environ.get("MIMO_API_KEY", "").strip()
    if key:
        return key
    path = os.path.expanduser("~/.config/friday-voice/mimo-api-key.md")
    if not os.path.lexists(path):
        path = os.path.expanduser("~/.config/jarvis-voice/mimo-api-key.md")
    try:
        fd = os.open(path, os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK)
        with os.fdopen(fd, "r", encoding="utf-8") as secret:
            info = os.fstat(secret.fileno())
            if info.st_uid != os.getuid() or info.st_mode & 0o077 or not stat.S_ISREG(info.st_mode):
                return None
            key = secret.read(4096).strip()
            if key:
                return key
    except (OSError, UnicodeError):
        pass
    try:
        result = subprocess.run(
            ["security", "find-generic-password", "-s", KEYCHAIN_SERVICE,
             "-a", KEYCHAIN_ACCOUNT, "-w"],
            capture_output=True, text=True, timeout=120, check=False,
        )
    except (OSError, subprocess.TimeoutExpired):
        return None
    key = result.stdout.strip()
    return key if result.returncode == 0 and key else None

@dataclass
class MimoBackend:
    settings: MimoSettings
    api_key: str
    wait: bool = True
    name: str = "mimo"

    def synthesize(self, text: str) -> bytes:
        if not self.api_key:
            raise SpeechError("MiMo cloud speech is disabled or its key is missing")
        body = {
            "model": self.settings.model_id,
            "messages": [{"role": "assistant", "content": text}],
            "audio": {"format": "wav", "voice": self.settings.voice},
        }
        request = urllib.request.Request(
            API_URL,
            data=json.dumps(body, ensure_ascii=False).encode("utf-8"),
            headers={"api-key": self.api_key, "Content-Type": "application/json"},
            method="POST",
        )
        try:
            with urllib.request.urlopen(request, timeout=self.settings.timeout_seconds) as response:
                raw = response.read(32_000_001)
        except urllib.error.HTTPError as exc:
            raise SpeechError(f"MiMo HTTP {exc.code}") from exc
        except (urllib.error.URLError, TimeoutError, OSError) as exc:
            raise SpeechError("MiMo request failed") from exc
        if len(raw) > 32_000_000:
            raise SpeechError("MiMo response is too large")
        try:
            data = json.loads(raw)["choices"][0]["message"]["audio"]["data"]
            audio = base64.b64decode(data, validate=True)
        except (ValueError, KeyError, IndexError, TypeError, binascii.Error) as exc:
            raise SpeechError("MiMo returned invalid audio data") from exc
        if len(audio) < 12 or audio[:4] != b"RIFF" or audio[8:12] != b"WAVE":
            raise SpeechError("MiMo returned invalid WAV audio")
        return audio

    def speak(self, text: str) -> None:
        audio = self.synthesize(text)
        fd, path = tempfile.mkstemp(suffix=".wav")
        try:
            with os.fdopen(fd, "wb") as clip:
                clip.write(audio)
            # Wait so the temporary audio exists until playback finishes.
            _play(["afplay", path], True)
        finally:
            try:
                os.unlink(path)
            except FileNotFoundError:
                pass
