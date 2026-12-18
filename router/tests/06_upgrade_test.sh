#!/bin/sh
# Firmware upgrade: sysupgrade.conf keeps our files (idempotent); boot reconnects an orphaned cut.
. "$(dirname "$0")/lib.sh"
load

keep_files; keep_files
conf=$root/etc/sysupgrade.conf
expect "keep list lines" "$(wc -l < "$conf" | tr -d ' ')" 6
for f in /etc/glbattlimit.conf /etc/glbattlimit.drain /etc/glbattlimit.hiz /etc/init.d/glbattlimit "$SELF" /usr/bin/glbattlimit-ssh; do
    grep -qxF "$f" "$conf" || { echo "FAIL: $f not kept"; fail=1; }
done

# Boot reconnect of a cut of ours: hiz reads cut, cable in (vbus 5.2 V), online 0, HIZP present.
orphan() { echo 1 > "$buck/hiz_mode"; echo 0 > "$chg/online"; rm -f "$root/etc/glbattlimit.hiz" "$root/tmp/glbattlimit.hiz"; }
own() { echo "1 oldboot" > "$root/etc/glbattlimit.hiz"; }

# A cut without our marker is GL's own: nothing is written, not even a reconnect.
orphan; chmod 444 "$buck/hiz_mode"; orphan_cut
expect "no HIZP: left alone" "$(cat "$buck/hiz_mode")" 1
grep -q "orphaned" "$GL_LOG" && { echo "FAIL: acted without HIZP"; fail=1; }
chmod 644 "$buck/hiz_mode"

orphan; own; orphan_cut
expect "HIZP: reconnected" "$(cat "$buck/hiz_mode")" 0
grep -q "orphaned" "$GL_LOG" || { echo "FAIL: not logged"; fail=1; }
absent "HIZP forgotten after the reconnect" "$root/etc/glbattlimit.hiz"

orphan; own; echo 1 > "$chg/online"; orphan_cut
expect "online=1: left alone" "$(cat "$buck/hiz_mode")" 1
orphan; own; echo 1000 > "$buck/vbus_adc"; orphan_cut
expect "vbus low (cable gone): left alone" "$(cat "$buck/hiz_mode")" 1
echo 5200 > "$buck/vbus_adc"

finish 06_upgrade_test
