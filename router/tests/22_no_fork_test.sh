#!/bin/sh
# The once-a-second wait (pwait, plugged) launches no cat, and a missing or empty file is "not plugged in".
. "$(dirname "$0")/lib.sh"
load
since=-100   # long since plugged in: fresh() is over
sleep() { :; }
real=$(command -v cat)
printf '#!/bin/sh\necho x >> "%s"\nexec %s "$@"\n' "$root/cats" "$real" > "$root/bin/cat"; chmod +x "$root/bin/cat"
: > "$root/cats"

pwait 15
expect "plugged in: cat launches" "$(grep -c x "$root/cats")" 0
echo 0 > "$chg/online"; echo 0 > "$buck/otg_pin"; : > "$HIZF"   # draining
plugged; expect "draining: plugged" $? 0
expect "draining: cat launches" "$(grep -c x "$root/cats")" 0
echo 1 > "$buck/otg_pin"; plugged; expect "powering a phone: not plugged" $? 1
rm -f "$buck/otg_pin" "$buck/vbus_adc"; plugged; expect "vbus missing: not plugged" $? 1
echo 5x > "$buck/vbus_adc"; plugged; expect "vbus garbage: not plugged" $? 1
rm -f "$HIZF"; echo 5200 > "$buck/vbus_adc"
: > "$chg/online"; plugged; expect "online empty: not plugged" $? 1
rm -f "$chg/online"; plugged; expect "online missing: not plugged" $? 1
rm -f "$buck/vreg"; expect "vreg missing: empty" "$(vreg_now)" ""
printf 1 > "$chg/online"; plugged; expect "no trailing newline: plugged" $? 0

finish 22_no_fork_test
