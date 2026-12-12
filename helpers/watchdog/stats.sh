#!/usr/bin/env bash
# Freezes, wakes and weather failures per day, from the sketchybar log, so a
# fix can be checked against the days before it. Usage: stats.sh [days] (14)
#
# freezes      the watchdog found the bar silent and restarted it
# after_wake   ...of those, within 15 min of the sleep guard starting the bar
# display_fix  the sleep guard restarted a bar that had the wrong screens
# stacks       where the frozen bars were stuck: ls ~/.local/state/sketchybar/freezes
set -euo pipefail
days=${1:-14}
dir=$HOME/.local/state/sketchybar
{ cat "$dir/sketchybar.log.1" "$dir/sketchybar.log" 2>/dev/null || true; } | /usr/bin/python3 -I -c '
import sys, datetime as dt
days = int(sys.argv[1])
rows, last_start = {}, None
for line in sys.stdin:
    parts = line.split(" ", 2)
    try:
        t = dt.datetime.strptime(parts[0] + " " + parts[1], "%Y-%m-%d %H:%M:%S")
    except (ValueError, IndexError):
        continue
    r = rows.setdefault(t.date(), dict(freezes=0, after_wake=0, wakes=0, display_fix=0, weather_fail=0))
    if "[sleep_guard]" in line and "restarted sketchybar" in line:
        r["display_fix"] += 1
    elif "[sleep_guard]" in line and "started sketchybar" in line:
        r["wakes"] += 1; last_start = t
    elif "[watchdog]" in line and "restarting" in line:
        r["freezes"] += 1
        if last_start and (t - last_start).total_seconds() < 900:
            r["after_wake"] += 1
    elif "[weather] fetch failed" in line:
        r["weather_fail"] += 1
cols = ["freezes", "after_wake", "wakes", "display_fix", "weather_fail"]
print("date        " + "  ".join(f"{c:>12}" for c in cols))
for d in sorted(rows)[-days:]:
    print(f"{d}  " + "  ".join(f"{rows[d][c]:>12}" for c in cols))
' "$days"
