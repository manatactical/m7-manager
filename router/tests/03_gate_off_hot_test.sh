#!/bin/sh
# gate_off on a hot battery writes nothing (it used to write vreg every poll).
. "$(dirname "$0")/lib.sh"
load

gate_on
echo 460 > "$bat/temp"
snap() { cat "$buck/vreg" "$buck/charge_en" "$pump/charge_en"; }
before=$(snap)
gate_off; expect "46 C: rc" $? 1
expect "46 C: registers untouched" "$(snap)" "$before"
exists "46 C: gate kept" "$root/tmp/glbattlimit.gated"

echo 250 > "$bat/temp"
gate_off; expect "25 C: rc" $? 0
expect "25 C: vreg restored" "$(cat "$buck/vreg")" 4400000
absent "25 C: gate released" "$root/tmp/glbattlimit.gated"

finish 03_gate_off_hot_test
