"""Local neural speech for friday-voice (Kokoro, via kokoro-onnx).

Run with the project's TTS environment, not the main interpreter:

    .venv-tts/bin/python tts/neural_say.py --voice bm_george --out /tmp/x.wav < text.txt
    .venv-tts/bin/python tts/neural_say.py --voice bm_george --stream-dir DIR < text.txt
    .venv-tts/bin/python tts/neural_say.py --list

With --serve SOCKET it stays loaded (warm) and answers requests on a local Unix socket,
exiting by itself after --idle seconds without requests. Requests are one JSON line:
{"text", "voice", "speed", "lang", "stream_dir"}; a "cancel" file in stream_dir stops it.

With --stream-dir it writes one WAV per sentence group (000.wav, 001.wav, …) as soon as
each is ready, then an empty "done" file, so playback can start after the first sentence.

Reads text on stdin, writes a WAV file. Everything runs on this Mac: the model files are
in models/tts/ and nothing is sent anywhere.
"""

from __future__ import annotations

import argparse
import json
import os
import socket
import re
import sys
import time
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
MODEL = ROOT / "models" / "tts" / "kokoro-v1.0.onnx"
VOICES = ROOT / "models" / "tts" / "voices-v1.0.bin"


def chunks(text: str, min_chars: int = 40) -> list[str]:
    """Split into sentences, joining very short ones so the voice keeps its rhythm."""
    parts = [p.strip() for p in re.split(r"(?<=[.!?;:])\s+", text) if p.strip()]
    out: list[str] = []
    for part in parts:
        if out and len(out[-1]) < min_chars:
            out[-1] = f"{out[-1]} {part}"
        else:
            out.append(part)
    return out


def stream(kokoro, sf, text: str, d: Path, voice: str, speed: float, lang: str, t0: float,
           timing: bool = False) -> None:
    for i, piece in enumerate(chunks(text)):
        if (d / "cancel").exists():
            break
        samples, rate = kokoro.create(piece, voice=voice, speed=speed, lang=lang)
        tmp = d / f".{i:03d}.wav"
        sf.write(str(tmp), samples, rate, format="WAV")
        os.replace(tmp, d / f"{i:03d}.wav")   # appears complete, never half-written
        if timing:
            print(f"chunk {i} ready at {time.perf_counter() - t0:.2f}s", file=sys.stderr)
    (d / "done").touch()


def serve(kokoro, sf, path: Path, idle: float) -> int:
    """Warm voice server on a Unix socket (owner-only), local to this Mac."""
    path.unlink(missing_ok=True)
    srv = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
    srv.bind(str(path))
    os.chmod(path, 0o600)
    srv.listen(4)
    srv.settimeout(idle)
    # Warm up the pronunciation engine so the first real request is fast.
    kokoro.create("Ready.", voice="bm_george", speed=1.0, lang="en-gb")
    try:
        while True:
            try:
                conn, _ = srv.accept()
            except TimeoutError:
                return 0  # idle: exit and free the memory
            with conn:
                try:
                    req = json.loads(conn.makefile("r").readline())
                    stream(kokoro, sf, req["text"], Path(req["stream_dir"]), req.get("voice", "bm_george"),
                           float(req.get("speed", 1.0)), req.get("lang", "en-gb"), time.perf_counter())
                    conn.sendall(b"ok\n")
                except Exception as exc:  # report and keep serving
                    conn.sendall(f"error {type(exc).__name__}\n".encode())
    finally:
        srv.close()
        path.unlink(missing_ok=True)


def main() -> int:
    ap = argparse.ArgumentParser()
    ap.add_argument("--voice", default="bm_george")
    ap.add_argument("--speed", type=float, default=1.0)
    ap.add_argument("--lang", default="en-gb")
    ap.add_argument("--out", type=Path)
    ap.add_argument("--stream-dir", type=Path)
    ap.add_argument("--serve", type=Path, help="stay warm and serve requests on this socket")
    ap.add_argument("--idle", type=float, default=600.0, help="--serve: exit after this many idle seconds")
    ap.add_argument("--list", action="store_true", help="list available voices")
    ap.add_argument("--timing", action="store_true", help="print load/synthesis times to stderr")
    args = ap.parse_args()

    t0 = time.perf_counter()
    import soundfile as sf
    from kokoro_onnx import Kokoro

    kokoro = Kokoro(str(MODEL), str(VOICES))
    t1 = time.perf_counter()
    if args.list:
        print("\n".join(sorted(kokoro.get_voices())))
        return 0
    if args.serve is not None:
        return serve(kokoro, sf, args.serve, args.idle)
    if args.out is None and args.stream_dir is None:
        ap.error("--out or --stream-dir is required")

    text = sys.stdin.read().strip()
    if not text:
        return 1
    if args.stream_dir is not None:
        stream(kokoro, sf, text, args.stream_dir, args.voice, args.speed, args.lang, t0, args.timing)
        return 0
    samples, rate = kokoro.create(text, voice=args.voice, speed=args.speed, lang=args.lang)
    sf.write(str(args.out), samples, rate)
    t2 = time.perf_counter()
    if args.timing:
        print(f"load {t1 - t0:.2f}s, synth {t2 - t1:.2f}s, audio {len(samples) / rate:.2f}s",
              file=sys.stderr)
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
