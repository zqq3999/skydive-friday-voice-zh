"""Configuration: defaults, overlaid by an optional TOML file.

Everything this kit reads or writes lives inside the project folder, so a hook
invoked from any working directory still finds the same config and state.
"""

from __future__ import annotations

import os
import tomllib
from dataclasses import dataclass, field
from pathlib import Path
from typing import Any

PROJECT_ROOT = Path(__file__).resolve().parents[2]
"""The project folder (src/friday_voice/config.py -> project root)."""


def home() -> Path:
    """Root for config and state. Override with FRIDAY_VOICE_HOME (used by tests)."""
    override = os.environ.get("FRIDAY_VOICE_HOME")
    return Path(override) if override else PROJECT_ROOT


def state_dir() -> Path:
    path = home() / ".state"
    path.mkdir(parents=True, exist_ok=True)
    return path


@dataclass(frozen=True)
class ElevenLabsSettings:
    voice_id: str = ""
    model_id: str = "eleven_multilingual_v2"
    stability: float = 0.55
    similarity_boost: float = 0.80
    style: float = 0.25
    speed: float = 1.0
    use_speaker_boost: bool = True
    output_format: str = "mp3_44100_128"
    timeout_seconds: float = 20.0


@dataclass(frozen=True)
class MimoSettings:
    voice: str = "苏打"
    model_id: str = "mimo-v2.5-tts"
    timeout_seconds: float = 60.0


@dataclass(frozen=True)
class NeuralSettings:
    """Local neural voice (Kokoro via kokoro-onnx in .venv-tts). Runs entirely on this Mac."""

    voice: str = "bm_george"
    speed: float = 1.0
    lang: str = "en-gb"
    timeout_seconds: float = 60.0


@dataclass(frozen=True)
class SaySettings:
    voice: str = "Daniel"
    rate: int = 180


@dataclass(frozen=True)
class HookSettings:
    enabled: bool = True
    # Real assistant replies may be sent to the selected cloud TTS when this is true.
    allow_cloud: bool = False
    max_chars: int = 600


@dataclass(frozen=True)
class SpeechSettings:
    address: str = "sir"


@dataclass(frozen=True)
class Config:
    backend: str = "auto"  # auto | elevenlabs | neural | say | none
    elevenlabs: ElevenLabsSettings = field(default_factory=ElevenLabsSettings)
    mimo: MimoSettings = field(default_factory=MimoSettings)
    neural: NeuralSettings = field(default_factory=NeuralSettings)
    say: SaySettings = field(default_factory=SaySettings)
    hook: HookSettings = field(default_factory=HookSettings)
    speech: SpeechSettings = field(default_factory=SpeechSettings)


VALID_BACKENDS = frozenset({"auto", "elevenlabs", "mimo", "neural", "say", "none"})


class ConfigError(ValueError):
    pass


def _section(raw: dict[str, Any], name: str) -> dict[str, Any]:
    value = raw.get(name, {})
    if not isinstance(value, dict):
        raise ConfigError(f"[{name}] must be a table")
    return value


def _build[T](cls: type[T], values: dict[str, Any], section: str) -> T:
    defaults = cls()
    kwargs: dict[str, Any] = {}
    for key, value in values.items():
        if not hasattr(defaults, key):
            raise ConfigError(f"unknown key [{section}].{key}")
        expected = type(getattr(defaults, key))
        if expected is float and isinstance(value, int) and not isinstance(value, bool):
            value = float(value)
        if type(value) is not expected:
            raise ConfigError(
                f"[{section}].{key} must be {expected.__name__}, got {type(value).__name__}"
            )
        kwargs[key] = value
    return cls(**kwargs)


def parse(raw: dict[str, Any]) -> Config:
    voice = _section(raw, "voice")
    backend = voice.get("backend", "auto")
    if backend not in VALID_BACKENDS:
        raise ConfigError(f"[voice].backend must be one of {sorted(VALID_BACKENDS)}")
    hook = _build(HookSettings, _section(raw, "hook"), "hook")
    if hook.max_chars < 40:
        raise ConfigError("[hook].max_chars must be at least 40")
    return Config(
        backend=backend,
        elevenlabs=_build(ElevenLabsSettings, _section(raw, "elevenlabs"), "elevenlabs"),
        mimo=_build(MimoSettings, _section(raw, "mimo"), "mimo"),
        neural=_build(NeuralSettings, _section(raw, "neural"), "neural"),
        say=_build(SaySettings, _section(raw, "say"), "say"),
        hook=hook,
        speech=_build(SpeechSettings, _section(raw, "speech"), "speech"),
    )


def config_path() -> Path:
    return home() / "friday-voice.toml"


def load() -> Config:
    path = config_path()
    if not path.exists():
        return Config()
    with path.open("rb") as handle:
        return parse(tomllib.load(handle))
