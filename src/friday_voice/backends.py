"""Speech backends: ElevenLabs (cloud), local neural (Kokoro), macOS `say`, and none (dry run).

Playback is started as a background process whose pid is recorded, so a newer
utterance can stop an older one instead of talking over it.
"""

from __future__ import annotations

import json
import logging
import os
import shutil
import signal
import socket
import subprocess
import time
import urllib.error
import urllib.parse
import urllib.request
from dataclasses import dataclass
from pathlib import Path
from typing import Protocol

from .config import PROJECT_ROOT, Config, ElevenLabsSettings, NeuralSettings, SaySettings, state_dir

log = logging.getLogger(__name__)

ELEVENLABS_URL = "https://api.elevenlabs.io/v1/text-to-speech/{voice_id}"
KEYCHAIN_SERVICE = "skydive-friday-voice"
KEYCHAIN_ACCOUNT = "elevenlabs"
PLAYER_COMMANDS = frozenset({"afplay", "say"})


class SpeechError(RuntimeError):
    pass


class Backend(Protocol):
    name: str

    def speak(self, text: str) -> None: ...


# --- credentials (read-only) ------------------------------------------------


def elevenlabs_api_key() -> str | None:
    """API key from the environment, else the macOS Keychain. Never stored by us."""
    key = os.environ.get("ELEVENLABS_API_KEY", "").strip()
    if key:
        return key
    try:
        result = subprocess.run(
            [
                "security",
                "find-generic-password",
                "-s",
                KEYCHAIN_SERVICE,
                "-a",
                KEYCHAIN_ACCOUNT,
                "-w",
            ],
            capture_output=True,
            text=True,
            timeout=5,
            check=False,
        )
    except (OSError, subprocess.TimeoutExpired):
        return None
    key = result.stdout.strip()
    return key if result.returncode == 0 and key else None


# --- playback bookkeeping ---------------------------------------------------


def _pid_file() -> Path:
    return state_dir() / "player.pid"


def stop_playback() -> bool:
    """Stop the player this kit last started. Returns True if one was stopped."""
    path = _pid_file()
    try:
        pid = int(path.read_text().strip())
    except (OSError, ValueError):
        return False
    path.unlink(missing_ok=True)
    # Only signal the pid if it is still one of our players (guards pid reuse).
    try:
        comm = subprocess.run(
            ["ps", "-p", str(pid), "-o", "comm="],
            capture_output=True,
            text=True,
            timeout=2,
            check=False,
        ).stdout.strip()
    except (OSError, subprocess.TimeoutExpired):
        return False
    if os.path.basename(comm) not in PLAYER_COMMANDS:
        return False
    try:
        os.kill(pid, signal.SIGTERM)
    except ProcessLookupError:
        return False
    return True


def _play(argv: list[str], wait: bool) -> int | None:
    """Start a player (stopping any earlier one). With wait, returns its exit code;
    a negative code means it was stopped by a signal (someone pressed Stop)."""
    stop_playback()
    proc = subprocess.Popen(
        argv,
        stdin=subprocess.DEVNULL,
        stdout=subprocess.DEVNULL,
        stderr=subprocess.DEVNULL,
        start_new_session=True,
    )
    _pid_file().write_text(str(proc.pid))
    if wait:
        return proc.wait()
    return None


# --- backends ---------------------------------------------------------------


@dataclass
class SayBackend:
    settings: SaySettings
    wait: bool = True
    name: str = "say"

    def speak(self, text: str) -> None:
        _play(
            ["say", "-v", self.settings.voice, "-r", str(self.settings.rate), "--", text],
            self.wait,
        )


@dataclass
class ElevenLabsBackend:
    settings: ElevenLabsSettings
    api_key: str
    wait: bool = True
    name: str = "elevenlabs"

    def synthesize(self, text: str) -> bytes:
        if not self.settings.voice_id:
            raise SpeechError("no ElevenLabs voice_id configured")
        url = ELEVENLABS_URL.format(voice_id=urllib.parse.quote(self.settings.voice_id, safe=""))
        url += "?" + urllib.parse.urlencode({"output_format": self.settings.output_format})
        body = {
            "text": text,
            "model_id": self.settings.model_id,
            "voice_settings": {
                "stability": self.settings.stability,
                "similarity_boost": self.settings.similarity_boost,
                "style": self.settings.style,
                "use_speaker_boost": self.settings.use_speaker_boost,
                "speed": self.settings.speed,
            },
        }
        request = urllib.request.Request(
            url,
            data=json.dumps(body).encode(),
            method="POST",
            headers={
                "xi-api-key": self.api_key,
                "Content-Type": "application/json",
                "Accept": "audio/mpeg",
            },
        )
        try:
            with urllib.request.urlopen(request, timeout=self.settings.timeout_seconds) as resp:
                audio = resp.read()
        except urllib.error.HTTPError as exc:
            raise SpeechError(f"ElevenLabs HTTP {exc.code}") from exc
        except (urllib.error.URLError, TimeoutError, OSError) as exc:
            raise SpeechError(f"ElevenLabs unreachable: {exc}") from exc
        if not audio:
            raise SpeechError("ElevenLabs returned no audio")
        return audio

    def speak(self, text: str) -> None:
        audio = self.synthesize(text)
        clip = state_dir() / "last.mp3"
        clip.write_bytes(audio)
        _play(["afplay", str(clip)], self.wait)


NEURAL_PYTHON = PROJECT_ROOT / ".venv-tts" / "bin" / "python"
NEURAL_HELPER = PROJECT_ROOT / "tts" / "neural_say.py"
NEURAL_MODEL = PROJECT_ROOT / "models" / "tts" / "kokoro-v1.0.onnx"


# Voices offered in menus. Voice 1 (George) is the default; voice 3 (Daniel) the alternative.
NEURAL_VOICES = {"bm_george": "George", "bm_daniel": "Daniel", "bm_lewis": "Lewis", "bm_fable": "Fable"}


def _voice_file() -> Path:
    return state_dir() / "neural-voice"


def chosen_neural_voice(settings: NeuralSettings) -> str:
    """The voice picked in a menu (shared by Friday and Friday Speaker), else the config's."""
    try:
        picked = _voice_file().read_text().strip()
    except OSError:
        picked = ""
    return picked if picked in NEURAL_VOICES else settings.voice


def set_neural_voice(voice: str | None) -> None:
    """Save the menu's voice choice; None clears it (back to the config's voice)."""
    if voice is None:
        _voice_file().unlink(missing_ok=True)
        return
    if voice not in NEURAL_VOICES:
        raise ValueError(f"unknown voice {voice!r}; choose from {sorted(NEURAL_VOICES)}")
    _voice_file().write_text(voice + "\n")


def neural_available() -> bool:
    """True when the local neural voice is installed (TTS environment, helper and model)."""
    return NEURAL_PYTHON.exists() and NEURAL_HELPER.exists() and NEURAL_MODEL.exists()


def _voice_socket() -> Path:
    return state_dir() / "voice.sock"


def _warm_voice_request(request: dict, timeout: float) -> "socket.socket":
    """Send a request to the warm voice process, starting it first if it isn't running.

    The process stays loaded between replies and exits on its own after 10 idle minutes.
    """
    path = _voice_socket()

    def connect() -> socket.socket | None:
        s = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
        try:
            s.connect(str(path))
            return s
        except OSError:
            s.close()
            return None

    conn = connect()
    if conn is None:
        try:
            subprocess.Popen(
                [str(NEURAL_PYTHON), str(NEURAL_HELPER), "--serve", str(path), "--idle", "600"],
                stdin=subprocess.DEVNULL, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL,
                start_new_session=True,   # survives this command; exits when idle
            )
        except OSError as exc:
            raise SpeechError(f"neural voice failed to start: {exc}") from exc
        deadline = time.monotonic() + timeout
        while conn is None and time.monotonic() < deadline:
            time.sleep(0.05)
            conn = connect()
        if conn is None:
            raise SpeechError("neural voice did not start")
    conn.sendall((json.dumps(request) + "\n").encode())
    return conn


@dataclass
class NeuralBackend:
    """Local neural voice: synthesises a WAV with Kokoro on this Mac, then plays it."""

    settings: NeuralSettings
    wait: bool = True
    name: str = "neural"

    def synthesize(self, text: str) -> Path:
        if not neural_available():
            raise SpeechError("local neural voice not installed")
        clip = state_dir() / "last.wav"
        argv = [
            str(NEURAL_PYTHON), str(NEURAL_HELPER),
            "--voice", chosen_neural_voice(self.settings),
            "--speed", str(self.settings.speed),
            "--lang", self.settings.lang,
            "--out", str(clip),
        ]
        try:
            result = subprocess.run(
                argv, input=text, capture_output=True, text=True,
                timeout=self.settings.timeout_seconds, check=False,
            )
        except (OSError, subprocess.TimeoutExpired) as exc:
            raise SpeechError(f"neural voice failed: {exc}") from exc
        if result.returncode != 0 or not clip.exists():
            raise SpeechError(f"neural voice failed: {result.stderr.strip()[-200:]}")
        return clip

    def speak(self, text: str) -> None:
        if not self.wait:
            clip = self.synthesize(text)
            _play(["afplay", str(clip)], self.wait)
            return
        self.speak_streaming(text)

    def speak_streaming(self, text: str) -> None:
        """Play sentence by sentence while the rest is still being generated."""
        if not neural_available():
            raise SpeechError("local neural voice not installed")
        stream = state_dir() / "stream"
        shutil.rmtree(stream, ignore_errors=True)
        stream.mkdir(parents=True)
        request = {
            "text": text, "voice": chosen_neural_voice(self.settings),
            "speed": self.settings.speed, "lang": self.settings.lang, "stream_dir": str(stream),
        }
        conn = _warm_voice_request(request, self.settings.timeout_seconds)
        played = 0
        deadline = time.monotonic() + self.settings.timeout_seconds
        try:
            index = 0
            while True:
                clip = stream / f"{index:03d}.wav"
                if clip.exists():
                    code = _play(["afplay", str(clip)], wait=True)
                    played += 1
                    if code is not None and code < 0:
                        return  # stopped by the user
                    index += 1
                    deadline = time.monotonic() + self.settings.timeout_seconds
                    continue
                if (stream / "done").exists():
                    if clip.exists():
                        continue
                    break
                if time.monotonic() > deadline:
                    raise SpeechError("neural voice timed out")
                time.sleep(0.02)
            if played == 0:
                raise SpeechError("neural voice produced no audio")
        finally:
            (stream / "cancel").touch()   # tell the warm voice to stop generating
            conn.close()


@dataclass
class NoneBackend:
    name: str = "none"
    spoken: list[str] | None = None

    def speak(self, text: str) -> None:
        if self.spoken is not None:
            self.spoken.append(text)
        log.info("dry run, would say: %s", text)


@dataclass
class FallbackBackend:
    """Try the primary; on any SpeechError, fall back to the secondary."""

    primary: Backend
    secondary: Backend
    name: str = "fallback"

    def speak(self, text: str) -> None:
        try:
            self.primary.speak(text)
        except SpeechError as exc:
            log.warning("%s failed (%s); falling back to %s", self.primary.name, exc, self.secondary.name)
            self.secondary.speak(text)


def choose(config: Config, *, allow_cloud: bool, wait: bool = True) -> Backend:
    """Pick the backend for this utterance.

    allow_cloud=False never permits cloud requests, whatever the config says.
    """
    say = SayBackend(config.say, wait=wait)
    if config.backend == "none":
        return NoneBackend()
    if config.backend == "say":
        return say
    # Best local voice: the neural one when installed (falls back to say on any error).
    local: Backend = (
        FallbackBackend(NeuralBackend(config.neural, wait=wait), say) if neural_available() else say
    )
    if config.backend == "mimo":
        from .mimo import MimoBackend, mimo_api_key
        key = mimo_api_key() if allow_cloud else None
        return MimoBackend(config.mimo, key or "", wait=wait)
    if config.backend == "neural" or not allow_cloud:
        if config.backend == "neural" and not neural_available():
            log.warning("neural voice selected but not installed; using say")
        return local
    key = elevenlabs_api_key()
    if not key or not config.elevenlabs.voice_id:
        if config.backend == "elevenlabs":
            log.warning("ElevenLabs selected but key or voice_id missing; using the local voice")
        return local
    return FallbackBackend(ElevenLabsBackend(config.elevenlabs, key, wait=wait), local)
