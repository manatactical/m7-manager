#!/bin/sh
# status must not call a recycled PID a watcher (PIDF names this live shell, which is no watcher).
. "$(dirname "$0")/lib.sh"
echo 80 > "$root/etc/glbattlimit.conf"
echo $$ > "$root/tmp/glbattlimit.pid"; echo 80 > "$root/tmp/glbattlimit.limit"
out=$(run status)
case "$out" in
  *"Limit     : armed (80 % gauge) but watcher not running"*) ;;
  *) echo "FAIL: status reports a watcher for a non-watcher PID: $out"; fail=1 ;;
esac

# The Mac app reads Version first and Buck vreg last; Version must match GLBL_VERSION.
want=$(sed -n 's/^GLBL_VERSION=\([0-9][0-9]*\)$/\1/p' "$SCRIPT")
expect "first line" "$(echo "$out" | sed -n 1p)" "Version   : $want"
expect "last line" "$(echo "$out" | tail -1 | cut -c1-11)" "Buck vreg :"

finish 12_status_test
