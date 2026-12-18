#!/bin/sh
# vreg guard: only 3.5..4.4 V is written, read back, and a driver in mV is left alone.
. "$(dirname "$0")/lib.sh"
load

gate_on
expect "normal gate: vreg" "$(cat "$buck/vreg")" 3950000
expect "normal gate: pump" "$(cat "$pump/charge_en")" 0
expect "normal gate: buck" "$(cat "$buck/charge_en")" 0
exists "GATEF" "$root/tmp/glbattlimit.gated"

# Targets outside the range are refused, nothing written.
echo 4100000 > "$buck/vreg"; vstop=""
set_vreg 3000000; expect "below range rc" $? 1
expect "below range: untouched" "$(cat "$buck/vreg")" 4100000
vstop=""; set_vreg 4500000; expect "above range rc" $? 1
expect "above range: untouched" "$(cat "$buck/vreg")" 4100000

# A driver reporting mV: nothing is written, the chargers stay as they are.
rm -f "$root/tmp/glbattlimit.gated"; echo 2 > "$pump/charge_en"; echo 1 > "$buck/charge_en"
echo 4400 > "$buck/vreg"; vstop=""
gate_on; expect "mV driver: gate_on rc" $? 1
expect "mV driver: vreg untouched" "$(cat "$buck/vreg")" 4400
expect "mV driver: pump untouched" "$(cat "$pump/charge_en")" 2
expect "mV driver: buck untouched" "$(cat "$buck/charge_en")" 1
absent "mV driver: GATEF" "$root/tmp/glbattlimit.gated"
expect "mV driver: vstop" "$vstop" 1
gate_on; expect "after vstop gate_on rc" $? 1

# A read-back above 4.4 V after a write: floor written, gating stops.
echo 4100000 > "$buck/vreg"; vstop=""
vreg_now() { if [ "$(cat "$buck/vreg")" = 3950000 ]; then echo 4770000; else cat "$buck/vreg"; fi; }
gate_on; expect "bad read-back: gate_on rc" $? 1
expect "bad read-back: floor written" "$(cat "$buck/vreg")" 3900000
expect "bad read-back: vstop" "$vstop" 1
expect "bad read-back: pump untouched" "$(cat "$pump/charge_en")" 2

finish 02_vreg_guard_test
