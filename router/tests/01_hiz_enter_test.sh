#!/bin/sh
# hiz_enter: a cut whose read-back never shows must not end in a blind write of
# the cutting value, and must stay owned (HIZF kept).
. "$(dirname "$0")/lib.sh"
load

# Simulated 4.8.5 driver whose cut never lands: the read-back stays 0 whatever
# is written (echo 0 would cut, echo 1 reconnects).
hiz_state() { echo 0; }

dfail=""; drained=""
hiz_enter 90 80

expect "last write to hiz_mode (0 cuts on 4.8.5)" "$(cat "$buck/hiz_mode")" 1
exists "HIZF kept - a late cut would be orphaned" "$root/tmp/glbattlimit.hiz"
absent "HIZP for a cut that never showed" "$root/etc/glbattlimit.hiz"
expect "drained set - no retry of blind writes" "$drained" 1
finish 01_hiz_enter_test
