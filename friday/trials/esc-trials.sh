#!/bin/sh
# Runs Esc-twice stop trials (see TESTING.md).
#
# Usage: friday/trials/esc-trials.sh COUNT "starting state label"
#   e.g. friday/trials/esc-trials.sh 5 "other app in front, idle"
#
# Each trial: waits until Skydive is listening (read from its panel), counts down 8 s so
# you can put the starting state in place, records the front app, runs
# `Friday --test-stop`, then records the result, whether listening really
# ended, and the front app afterwards. Appends one row per trial to
# recordings/esc-trials.tsv. Uses the Accessibility permission of the app running it.
# It never starts Skydive; you start listening yourself before each trial.
# WAIT_ENTER=1 adds a "press Return when ready" pause before the 8 s countdown.
set -eu
HERE="$(cd "$(dirname "$0")/../.." && pwd)"
BIN="$HERE/friday/build/Friday.app/Contents/MacOS/Friday"
OUT="$HERE/recordings/esc-trials.tsv"
COUNT="${1:-5}"
LABEL="${2:-unlabelled}"
[ -x "$BIN" ] || { echo "build Friday first: friday/build.sh"; exit 1; }
mkdir -p "$HERE/recordings"
[ -f "$OUT" ] || printf 'time\tstate\tfront_before\tresult\tlistening_after\tfront_after\tnote\n' > "$OUT"

listening() { "$BIN" --status 2>/dev/null | grep -q '^=> listening: *true'; }
front() { lsappinfo info -only name "$(lsappinfo front)" 2>/dev/null | sed -n 's/.*"LSDisplayName"="\(.*\)".*/\1/p'; }

i=1
while [ "$i" -le "$COUNT" ]; do
  echo ""
  echo "Trial $i of $COUNT ($LABEL): start Skydive listening."
  until listening; do sleep 1; done
  if [ "${WAIT_ENTER:-0}" = 1 ]; then
    printf '  Listening. Set up the starting state (%s), then press Return here: ' "$LABEL"
    read -r _ || true
    if ! listening; then echo "  Skydive stopped listening during setup; skipping this trial."; continue; fi
  fi
  echo "  Firing in 8 s: put the starting state in place ($LABEL)."
  for n in 8 7 6 5 4 3 2 1; do printf ' %s' "$n"; sleep 1; done; echo ""
  before="$(front)"
  result="$("$BIN" --test-stop 2>/dev/null | sed -n 's/^stop result: //p')" || true
  after="$(front)"          # read straight away, before you click back here for the note
  sleep 2
  if listening; then after_listen=yes; else after_listen=no; fi
  # The runner normally runs in the Claude app's terminal panel; set RUNNER_APP if you run it elsewhere.
  [ "$before" = "${RUNNER_APP:-Claude}" ] && echo "  Note: the runner's own app was in front, so this trial didn't have another app in front."
  echo "  result=$result  still listening=$after_listen  front before=$before  after=$after"
  printf 'Anything odd (Esc typed into another app, main window opened)? Note or Return: '
  read -r note || note=""
  printf '%s\t%s\t%s\t%s\t%s\t%s\t%s\n' "$(date -u +%FT%TZ)" "$LABEL" "$before" "$result" "$after_listen" "$after" "$note" >> "$OUT"
  i=$((i + 1))
done
echo ""
echo "Done. Results: $OUT"
