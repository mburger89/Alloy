#!/bin/sh
# Queue driver commands and wait for them to finish. Usage: d.sh 'cmd' ['cmd' ...]
# Each argument is one driver line (see drive.swift). Set LOG=<file> to append every line, timestamped, to an action log.
# Exit 0 = done, 1 = the driver refused or failed (its message is printed), 2 = no answer in 60 s.
D=$(cd "$(dirname "$0")" && pwd)
Q=${UX_DRIVE_DIR:-$D/run}/q
[ -d "$Q" ] || { echo "driver not running: $Q missing (start it, see README.md)"; exit 1; }
n=$(date +%s)-$$-$(od -An -N4 -tu4 /dev/urandom | tr -d ' ')
f=$Q/$n.cmd
: > "$f.tmp"
for l in "$@"; do printf '%s\n' "$l" >> "$f.tmp"; [ -n "$LOG" ] && echo "$(date +%T) $l" >> "$LOG"; done
mv "$f.tmp" "$f"
i=0
while [ $i -lt 600 ]; do
  [ -f "$Q/$n.done" ] && { rm "$Q/$n.done"; echo ok; exit 0; }
  [ -f "$Q/$n.err" ] && { cat "$Q/$n.err"; rm "$Q/$n.err"; echo; exit 1; }
  sleep 0.1; i=$((i+1))
done
echo timeout; exit 2
