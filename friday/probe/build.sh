#!/bin/sh
# Builds the activity probe into friday/probe/build/.
# Deletes any old binary first so a failed build can never leave a stale probe to run.
set -eu
HERE="$(cd "$(dirname "$0")" && pwd)"
mkdir -p "$HERE/build"
rm -f "$HERE/build/activity"
swiftc -O -swift-version 5 -target arm64-apple-macos14.2 "$HERE/activity.swift" -o "$HERE/build/activity"
echo "$HERE/build/activity"
