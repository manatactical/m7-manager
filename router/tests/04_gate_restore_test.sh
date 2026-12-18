#!/bin/sh
# Release restores what the vendor had before the first gate; a buck the vendor
# disabled (temperature zone) stays off, and a bad health blocks re-enabling.
. "$(dirname "$0")/lib.sh"
load

# Vendor had the buck off and vreg 4.2 V.
echo 0 > "$buck/charge_en"; echo 4200000 > "$buck/vreg"
gate_on
exists "saved file" "$root/tmp/glbattlimit.saved"
expect "saved values" "$(cat "$root/tmp/glbattlimit.saved")" "4200000 0"
gate_on   # a second poll must not overwrite the saved values with gated ones
expect "saved values kept" "$(cat "$root/tmp/glbattlimit.saved")" "4200000 0"
gate_off
expect "vendor vreg restored" "$(cat "$buck/vreg")" 4200000
expect "vendor-disabled buck stays off" "$(cat "$buck/charge_en")" 0
absent "gate released" "$root/tmp/glbattlimit.gated"
absent "saved file removed" "$root/tmp/glbattlimit.saved"

# Buck was on: re-enabled while Good, left off when health is not Good.
echo 1 > "$buck/charge_en"; echo 4400000 > "$buck/vreg"; gate_on; gate_off
expect "buck back on" "$(cat "$buck/charge_en")" 1
echo 1 > "$buck/charge_en"; gate_on; echo Overheat > "$bat/health"; gate_off
expect "buck stays off when not Good" "$(cat "$buck/charge_en")" 0
echo Good > "$bat/health"

# A saved vreg above 4.4 V is capped.
echo 1 > "$buck/charge_en"; echo 4700000 > "$buck/vreg"; gate_on
echo "4700000 1" > "$root/tmp/glbattlimit.saved"; gate_off
expect "restored vreg capped" "$(cat "$buck/vreg")" 4400000

# No saved file (gate from an older version): previous behaviour.
echo 4000000 > "$buck/vreg"; echo 0 > "$pump/charge_en"; echo 0 > "$buck/charge_en"; : > "$root/tmp/glbattlimit.gated"
gate_off
expect "legacy: vreg" "$(cat "$buck/vreg")" 4400000
expect "legacy: buck on" "$(cat "$buck/charge_en")" 1

finish 04_gate_restore_test
