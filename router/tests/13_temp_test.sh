#!/bin/sh
# temp_ok: only a readable 0..42.0 C counts as ok; unreadable or implausible does not.
. "$(dirname "$0")/lib.sh"
load

check() { echo "$1" > "$bat/temp"; temp_ok; r=$?; expect "temp '$1'" "$r" "$2"; }
check 250 0; check 0 0; check 420 0
check 421 1; check -5 1; check 460 1; check 1000 1; check -300 1; check 99999999 1; check abc 1
rm "$bat/temp"; temp_ok; expect "unreadable" $? 1
: > "$bat/temp"; temp_ok; expect "empty" $? 1

# need() now requires the temperature file.
rm -f "$bat/temp"; out=$(run status 2>&1); case "$out" in *"ERROR: "*temp*missing*) ;; *) echo "FAIL: need() ignores a missing temp file: $out"; fail=1 ;; esac

finish 13_temp_test
