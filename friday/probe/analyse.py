"""Score activity-probe recordings against the idle-detection rules.

Usage: python3 friday/probe/analyse.py recordings/s2.tsv [more.tsv ...]

For each recording: per-phase CPU summary, marks, and for each candidate rule the
false marks in quiet, marks during speech, and per-request coverage and longest gap.
Window changes in the first IGNORE_START seconds are skipped (Skydive's own panel
event about 30 s after listening starts).
"""

from __future__ import annotations

import csv
import statistics
import sys

IGNORE_START = 35.0
RULES = [(None, 0, True)] + [(t, d, w) for t in (45, 50, 55, 60) for d in (2, 4) for w in (False, True)]


def load(path):
    rows = list(csv.DictReader(open(path), delimiter="\t"))
    out = []
    for r in rows:
        try:
            out.append({"t": float(r["t"]), "phase": r["phase"], "cpu": float(r["cpu_pct"]),
                        "w": r["win_changed"] == "1", "audio": r["audio_out"] == "1",
                        "synth": r["synthetic"] == "1", "marks": r["marks"]})
        except (ValueError, KeyError):
            continue
    return out


def segments(rows):
    segs = []
    for r in rows:
        if not segs or segs[-1]["phase"] != r["phase"]:
            segs.append({"phase": r["phase"], "rows": []})
        segs[-1]["rows"].append(r)
    for s in segs:
        s["lo"], s["hi"] = s["rows"][0]["t"], s["rows"][-1]["t"] + 0.5
    return segs


def fire(rows, cpu_min, samples, use_windows):
    hits, run = [], 0
    for r in rows:
        run = run + 1 if cpu_min is not None and r["cpu"] >= cpu_min else 0
        if (cpu_min is not None and run >= samples) or (use_windows and r["w"] and r["t"] >= IGNORE_START):
            hits.append(r["t"])
    return hits


def request_windows(rows, segs):
    """Active spans: from each 's' mark to the following 'e' mark; else the whole request phase."""
    spans, start = [], None
    for r in rows:
        for m in filter(None, r["marks"].split(";")):
            if m == "request-spoken":
                start = r["t"]
            elif m == "reply-ended" and start is not None:
                spans.append((start, r["t"], "marked"))
                start = None
    if spans:
        return spans
    return [(s["lo"], s["hi"], "phase") for s in segs if s["phase"] in ("request", "longwait")]


def report(path):
    rows = load(path)
    segs = segments(rows)
    print(f"\n=== {path}: {len(rows)} samples, {rows[-1]['t']:.0f}s")
    for s in segs:
        c = sorted(r["cpu"] for r in s["rows"])
        print(f"  {s['phase']:9} {s['lo']:6.1f}-{s['hi']:6.1f}s  cpu median {statistics.median(c):3.0f}"
              f"  p90 {c[max(int(.9 * len(c)) - 1, 0)]:3.0f}  max {c[-1]:3.0f}"
              f"  win {sum(r['w'] for r in s['rows'])}  audio {sum(r['audio'] for r in s['rows'])}"
              f"  synth {sum(r['synth'] for r in s['rows'])}")
    marks = [(r["t"], r["marks"]) for r in rows if r["marks"]]
    print("  marks:", marks or "none")
    spans = request_windows(rows, segs)
    print("  request spans:", [(round(a, 1), round(b, 1), k) for a, b, k in spans])
    quiet = [s for s in segs if s["phase"] == "quiet"]
    speech = [s for s in segs if s["phase"] == "speech"]
    print(f"  {'rule':22} {'quiet false':>11} {'speech':>6}  per request: marks / longest gap")
    for cpu_min, samples, w in RULES:
        hits = fire(rows, cpu_min, samples, w)
        def count(lo, hi):
            return sum(lo <= t < hi for t in hits)
        qf = sum(count(s["lo"], s["hi"]) for s in quiet)
        sp = sum(count(s["lo"], s["hi"]) for s in speech)
        per = []
        for a, b, _ in spans:
            inside = [t for t in hits if a <= t <= b]
            pts = [a] + inside + [b]
            per.append(f"{len(inside)}/{max(y - x for x, y in zip(pts, pts[1:])):.0f}s")
        name = "windows only" if cpu_min is None else f"cpu>={cpu_min}% {samples * 0.5:.0f}s{' +win' if w else ''}"
        print(f"  {name:22} {qf:>11} {sp:>6}  {'  '.join(per)}")


if __name__ == "__main__":
    for p in sys.argv[1:]:
        report(p)
