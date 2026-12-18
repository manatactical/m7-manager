#!/bin/sh
# full off cancels a running full charge without touching the chargers.
. "$(dirname "$0")/lib.sh"
echo 5 > "$root/tmp/glbattlimit.full"
out=$(run full off); expect "rc" $? 0
absent "FULLF" "$root/tmp/glbattlimit.full"
run full bogus >/dev/null; expect "bad arg" $? 1
expect "registers untouched" "$(cat "$buck/vreg") $(cat "$pump/charge_en")" "4400000 2"
finish 19_full_off_test
