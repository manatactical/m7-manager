#!/bin/sh
# hiz_enter: a cut whose read-back never shows must not end in a blind write of
# the cutting value, and must stay owned (HIZF kept). Run: sh router/tests/hiz_enter_test.sh
set -u
here=$(cd "$(dirname "$0")" && pwd)
root=$(mktemp -d)
trap 'rm -rf "$root"' 0
buck=$root/sys/class/power_supply/charger/device/sgm41542s
mkdir -p "$buck" "$root/tmp" "$root/etc"
echo 5200 > "$buck/vbus_adc"
echo 0 > "$buck/hiz_mode"

# Load the functions only (everything before the command dispatch).
sed '/^case "\$1" in/,$d' "$here/../glbattlimit" > "$root/lib.sh"
GLBATTLIMIT_ROOT=$root
. "$root/lib.sh"

# Simulated 4.8.5 driver whose cut never lands: the read-back stays 0 whatever
# is written (echo 0 would cut, echo 1 reconnects). Clock advances per call.
hiz_state() { echo 0; }
echo 0 > "$root/clock"
uptime_s() { t=$(( $(cat "$root/clock") + 1 )); echo "$t" > "$root/clock"; echo "$t"; }
nap() { :; }
log() { :; }

dfail=""; drained=""
hiz_enter 90 80

fail=0
last=$(cat "$buck/hiz_mode")
[ "$last" = "1" ] || { echo "FAIL: last write to hiz_mode is '$last' (0 cuts on 4.8.5)"; fail=1; }
[ -e "$root/tmp/glbattlimit.hiz" ] || { echo "FAIL: HIZF dropped - a late cut would be orphaned"; fail=1; }
[ ! -e "$root/etc/glbattlimit.hiz" ] || { echo "FAIL: HIZP written for a cut that never showed"; fail=1; }
[ "$drained" = "1" ] || { echo "FAIL: drained not set - the watcher would retry blind writes"; fail=1; }
[ "$fail" = 0 ] && echo "PASS hiz_enter_test"
exit "$fail"
