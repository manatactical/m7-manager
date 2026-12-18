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

# `off` releases whatever the temperature: GL's own firmware keeps its cutoff, and a
# refusal would leave the charger paused with nothing to retry. vreg still goes
# back per the saved value (never blindly 4.4 V), the buck only if Good.
for t in 460 -300 ""; do
    echo 4300000 > "$buck/vreg"; echo 1 > "$buck/charge_en"; echo 2 > "$pump/charge_en"
    echo 250 > "$bat/temp"; gate_on
    echo "$t" > "$bat/temp"
    echo 0 > "$pump/charge_en"
    out=$(run off); expect "off at temp '$t': rc" $? 0
    absent "off at temp '$t': gate released" "$root/tmp/glbattlimit.gated"
    expect "off at temp '$t': vreg restored to saved" "$(cat "$buck/vreg")" 4300000
    expect "off at temp '$t': buck back on" "$(cat "$buck/charge_en")" 1
done
echo 4300000 > "$buck/vreg"; echo 1 > "$buck/charge_en"; echo 250 > "$bat/temp"; gate_on
echo 460 > "$bat/temp"; echo Overheat > "$bat/health"; echo 0 > "$pump/charge_en"
out=$(run off); expect "off hot, health bad: rc" $? 0
expect "off hot, health bad: buck stays off" "$(cat "$buck/charge_en")" 0

finish 03_gate_off_hot_test
