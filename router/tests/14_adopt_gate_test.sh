#!/bin/sh
# A gate found at watcher start (reboot, killed watcher) is adopted, not assumed released.
. "$(dirname "$0")/lib.sh"
load
echo 80 > "$root/etc/glbattlimit.conf"
gated() { echo 0 > "$buck/charge_en"; echo 3950000 > "$buck/vreg"; rm -f "$root/tmp/glbattlimit.gated"; }

gated; adopt_gate
exists "buck off + low vreg while armed: adopted" "$root/tmp/glbattlimit.gated"
gate_off
expect "release restores vreg" "$(cat "$buck/vreg")" 4400000

gated; echo 4400000 > "$buck/vreg"; adopt_gate
absent "vreg normal: not ours" "$root/tmp/glbattlimit.gated"
gated; echo 1 > "$buck/charge_en"; adopt_gate
absent "buck on: nothing to adopt" "$root/tmp/glbattlimit.gated"
gated; echo 4000 > "$buck/vreg"; adopt_gate
absent "vreg in mV: not touched" "$root/tmp/glbattlimit.gated"
gated; rm "$root/etc/glbattlimit.conf"; adopt_gate
absent "not armed: not ours" "$root/tmp/glbattlimit.gated"

finish 14_adopt_gate_test
