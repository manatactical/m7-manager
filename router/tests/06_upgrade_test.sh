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

# Orphaned cut: hiz reads cut, cable in (vbus 5.2 V), online 0, no marker of ours.
orphan() { echo 1 > "$buck/hiz_mode"; echo 0 > "$chg/online"; }
orphan; orphan_cut
expect "orphan reconnected" "$(cat "$buck/hiz_mode")" 0
grep -q "orphaned" "$GL_LOG" || { echo "FAIL: not logged"; fail=1; }

orphan; echo 1 > "$chg/online"; orphan_cut
expect "online=1: left alone" "$(cat "$buck/hiz_mode")" 1
orphan; echo 1000 > "$buck/vbus_adc"; orphan_cut
expect "vbus low (cable gone): left alone" "$(cat "$buck/hiz_mode")" 1
echo 5200 > "$buck/vbus_adc"
orphan; : > "$root/tmp/glbattlimit.hiz"; orphan_cut
expect "owned cut: left to the failsafe" "$(cat "$buck/hiz_mode")" 1

finish 06_upgrade_test
