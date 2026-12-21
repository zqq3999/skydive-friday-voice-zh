"""Command line: `friday-voice say|hook|mute|unmute|stop|status`."""

from __future__ import annotations

import argparse
import logging
import signal
import sys
from collections.abc import Sequence

from . import backends, config, hook
from .speechify import speechify


def _setup_logging(verbose: bool) -> None:
    handlers: list[logging.Handler] = [
        logging.FileHandler(config.state_dir() / "friday-voice.log")
    ]
    if verbose:
        handlers.append(logging.StreamHandler(sys.stderr))
    logging.basicConfig(
        level=logging.INFO,
        format="%(asctime)s %(levelname)s %(name)s: %(message)s",
        handlers=handlers,
        force=True,
    )


def _cmd_say(args: argparse.Namespace) -> int:
    cfg = config.load()
    text = " ".join(args.text) if args.text else sys.stdin.read()
    spoken = speechify(text, args.max_chars or cfg.hook.max_chars, cfg.speech.address)
    if not spoken:
        print("Nothing to say.", file=sys.stderr)
        return 1
    if args.dry_run:
        print(spoken)
        return 0
    allow_cloud = args.cloud or (cfg.backend == "mimo" and cfg.hook.allow_cloud)
    backend = backends.choose(cfg, allow_cloud=allow_cloud, wait=True)
    if backend.name == "mimo":
        print("[mimo] speaking", file=sys.stderr)
    else:
        print(f"[{backend.name}] {spoken}", file=sys.stderr)
    # Stop (SIGTERM from the app) must also stop the player and the voice generator.
    signal.signal(signal.SIGTERM, lambda *_: sys.exit(143))
    try:
        backend.speak(spoken)
    finally:
        backends.stop_playback()
    return 0


def _cmd_hook(args: argparse.Namespace) -> int:
    return hook.run(sys.stdin, sys.stdout, config.load, probe=args.probe)


def _cmd_status(_: argparse.Namespace) -> int:
    cfg = config.load()
    key = backends.elevenlabs_api_key() is not None
    print(f"config file:      {config.config_path()} ({'found' if config.config_path().exists() else 'defaults'})")
    print(f"backend:          {cfg.backend}")
    print(f"muted:            {hook.is_muted()}")
    print(f"ElevenLabs key:   {'found' if key else 'not set'}")
    print(f"ElevenLabs voice: {cfg.elevenlabs.voice_id or 'not set'}")
    neural = backends.neural_available()
    print(f"neural voice:     {backends.chosen_neural_voice(cfg.neural)} @ {cfg.neural.speed}x ({'installed' if neural else 'not installed'})")
    print(f"say voice:        {cfg.say.voice} @ {cfg.say.rate} wpm (fallback)")
    print(f"local voice used: {'neural' if neural else 'say'}")
    print(f"hook cloud TTS:   {'allowed' if cfg.hook.allow_cloud else 'off (replies use the local voice)'}")
    probe_log = config.state_dir() / "probe.jsonl"
    count = len(probe_log.read_text().splitlines()) if probe_log.exists() else 0
    print(f"probe events:     {count}")
    return 0


def _cmd_render(args: argparse.Namespace) -> int:
    """Save speech to a WAV file with the local neural voice (for instant replays)."""
    cfg = config.load()
    text = " ".join(args.text).strip()
    if not text or not backends.neural_available():
        print("nothing to render or neural voice not installed", file=sys.stderr)
        return 1
    try:
        clip = backends.NeuralBackend(cfg.neural).synthesize(text)
    except backends.SpeechError as exc:
        print(exc, file=sys.stderr)
        return 1
    import shutil
    shutil.copyfile(clip, args.out)
    return 0


def _cmd_voice(args: argparse.Namespace) -> int:
    """Show or set the neural voice shared by Friday and Friday Speaker."""
    cfg = config.load()
    if args.name == "default":
        backends.set_neural_voice(None)
    elif args.name:
        try:
            backends.set_neural_voice(args.name)
        except ValueError as exc:
            print(exc, file=sys.stderr)
            return 2
    print(backends.chosen_neural_voice(cfg.neural))
    return 0


def build_parser() -> argparse.ArgumentParser:
    parser = argparse.ArgumentParser(prog="friday-voice", description=__doc__)
    parser.add_argument("-v", "--verbose", action="store_true")
    sub = parser.add_subparsers(dest="command", required=True)

    say = sub.add_parser("say", help="speak text (argument or stdin)")
    say.add_argument("text", nargs="*")
    say.add_argument("--cloud", action="store_true", help="allow ElevenLabs for this text")
    say.add_argument("--dry-run", action="store_true", help="print, don't speak")
    say.add_argument("--max-chars", type=int, default=0)
    say.set_defaults(func=_cmd_say)

    hk = sub.add_parser("hook", help="Stop-hook adapter: JSON on stdin, {} on stdout")
    hk.add_argument("--probe", action="store_true", help="log that the hook fired; speak nothing")
    hk.set_defaults(func=_cmd_hook)

    sub.add_parser("mute").set_defaults(func=lambda _: (hook.set_muted(True), 0)[1])
    sub.add_parser("unmute").set_defaults(func=lambda _: (hook.set_muted(False), 0)[1])
    sub.add_parser("stop", help="stop current speech").set_defaults(
        func=lambda _: (backends.stop_playback(), 0)[1]
    )
    sub.add_parser("status").set_defaults(func=_cmd_status)
    rd = sub.add_parser("render", help="save speech to a WAV with the local neural voice")
    rd.add_argument("--out", required=True)
    rd.add_argument("text", nargs="+")
    rd.set_defaults(func=_cmd_render)
    vc = sub.add_parser("voice", help="show or set the neural voice (bm_george, bm_daniel, ... or default)")
    vc.add_argument("name", nargs="?")
    vc.set_defaults(func=_cmd_voice)
    return parser


def main(argv: Sequence[str] | None = None) -> int:
    args = build_parser().parse_args(argv)
    _setup_logging(args.verbose)
    try:
        return int(args.func(args))
    except config.ConfigError as exc:
        print(f"config error: {exc}", file=sys.stderr)
        return 2
