#!/bin/sh
# Ownership: boot_id in HIZP, a marker from another boot is checked against hiz_mode,
# and a marker is forgotten only after hiz_mode still reads 0 3+ s later.
. "$(dirname "$0")/lib.sh"
load
boot_id() { echo bootB; }

# A fresh cut records "<write> <boot_id>".
dfail=""; drained=""; hiz_enter 90 80
expect "HIZP content" "$(cat "$root/etc/glbattlimit.hiz")" "1 bootB"
hiz_forget; echo 0 > "$buck/hiz_mode"

# Stale marker from boot A, nothing cut: forgotten after the re-read.
echo "1 bootA" > "$root/etc/glbattlimit.hiz"
hiz_exit "test"
absent "stale HIZP forgotten" "$root/etc/glbattlimit.hiz"
absent "stale HIZF forgotten" "$root/tmp/glbattlimit.hiz"
grep -q "earlier boot" "$GL_LOG" || { echo "FAIL: stale boot not logged"; fail=1; }

# Marker from boot A and a cut that really persisted: reconnected (value 1 cut, so write 0... opposite of the marker).
echo "1 bootA" > "$root/etc/glbattlimit.hiz"; echo 1 > "$buck/hiz_mode"
hiz_exit "test"
expect "persisted cut reconnected" "$(cat "$buck/hiz_mode")" 0
absent "marker dropped after reconnect" "$root/etc/glbattlimit.hiz"

# A cut that lands late (reads 0 first, 1 on the next read): the failsafe must not forget the marker.
echo "1 bootB" > "$root/etc/glbattlimit.hiz"; rm -f "$root/tmp/glbattlimit.hiz"
echo 1 > "$buck/hiz_mode"; echo 0 > "$root/cnt"
hiz_state() { n=$(( $(cat "$root/cnt") + 1 )); echo "$n" > "$root/cnt"; if [ "$n" = 1 ]; then echo 0; else cat "$buck/hiz_mode"; fi; }
watcher_alive() { return 0; }
: > "$root/etc/glbattlimit.drain"; echo 80 > "$root/etc/glbattlimit.conf"; uptime_s > "$root/tmp/glbattlimit.hb"
failsafe
exists "late cut: marker kept" "$root/etc/glbattlimit.hiz"
expect "late cut: left in place (watcher fine)" "$(cat "$buck/hiz_mode")" 1

finish 07_ownership_test
