#!/bin/sh
# Drain safety: no cut on a stuck gauge, a vbus dip or a missing cron; one cut per
# plug-in; a stale heartbeat makes the failsafe reconnect.
. "$(dirname "$0")/lib.sh"
load

cut_state() { cat "$buck/hiz_mode"; }
fresh_try() { echo 0 > "$buck/hiz_mode"; rm -f "$root/tmp/glbattlimit.hiz" "$root/etc/glbattlimit.hiz"; dfail=""; drained=""; }

# Stuck gauge: reads 90 % but the voltage says the battery is nearly empty.
echo 3500000 > "$bat/voltage_now"
fresh_try; hiz_enter 90 80
expect "stuck gauge: no cut" "$(cut_state)" 0
absent "stuck gauge: no ownership" "$root/tmp/glbattlimit.hiz"
echo 4100000 > "$bat/voltage_now"
echo 15 > "$bat/capacity"; fresh_try; hiz_enter 90 80
expect "gauge at 15 %: no cut" "$(cut_state)" 0
echo 90 > "$bat/capacity"

# vbus dip: the cable is not really in.
echo 1000 > "$buck/vbus_adc"
fresh_try; hiz_enter 90 80
expect "vbus 1000 mV: no cut" "$(cut_state)" 0
echo 5200 > "$buck/vbus_adc"

# crond not running.
rm -f "$GL_CROND"
fresh_try; hiz_enter 90 80
expect "no crond: no cut" "$(cut_state)" 0
# Only GL's own crond (-c /tmp/gl_crontabs) runs: it never reads our failsafe line.
echo 4243 > "$GL_CROND"
fresh_try; hiz_enter 90 80
expect "only GL's crond: no cut" "$(cut_state)" 0
echo "4242 4243" > "$GL_CROND"

# All fine: one cut, cron line installed, and no second cut within the plug-in.
fresh_try; hiz_enter 90 80
expect "healthy: cut" "$(cut_state)" 1
expect "healthy: drained set" "$drained" 1
grep -q '_failsafe$' "$root/etc/crontabs/root" || { echo "FAIL: cron line missing"; fail=1; }

# Failsafe: fresh heartbeat keeps the cut, a stale one reconnects.
: > "$root/etc/glbattlimit.drain"; echo 80 > "$root/etc/glbattlimit.conf"
watcher_alive() { return 0; }
uptime_s > "$root/tmp/glbattlimit.hb"
failsafe
expect "fresh heartbeat: cut kept" "$(cut_state)" 1
echo 0 > "$root/tmp/glbattlimit.hb"; echo 1000 > "$GL_CLOCK"
failsafe
expect "stale heartbeat: reconnected" "$(cut_state)" 0
absent "stale heartbeat: ownership dropped" "$root/tmp/glbattlimit.hiz"

# Failsafe with an unreadable voltage counts as low.
fresh_try; hiz_enter 90 80
uptime_s > "$root/tmp/glbattlimit.hb"; rm "$bat/voltage_now"
failsafe
expect "unreadable voltage: reconnected" "$(cut_state)" 0

finish 05_drain_safety_test
