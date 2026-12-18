#!/bin/sh
# watcher_pids / stop_watcher against a fake /proc: our watcher is found under any
# install path; look-alikes (other comm, same comm without _watch) are not, nor is this shell.
. "$(dirname "$0")/lib.sh"
load
SELF=/usr/bin/glbattlimit   # sourced, so $0 is this test

proc() { mkdir -p "$root/proc/$1"; echo "$2" > "$root/proc/$1/comm"; printf "$3" > "$root/proc/$1/cmdline"; }
proc 101 glbattlimit 'sh\0/opt/other/glbattlimit\0_watch\0'
proc 102 glbattlimit-ssh 'sh\0/usr/bin/glbattlimit-ssh\0_watch\0'
proc 103 glbattlimit 'vi\0glbattlimit\0notes\0'
proc 104 glbattlimit 'sh\0/usr/bin/glbattlimit\0status\0'
proc 105 glbattlimit2 'sh\0/usr/bin/glbattlimit2\0_watch\0'
proc $$ glbattlimit 'sh\0/usr/bin/glbattlimit\0_watch\0'   # this shell is never "another watcher"
expect "found" "$(watcher_pids | tr '\n' ' ')" "101 "

# stop_watcher signals only that PID (kill stubbed: the PIDs are fake).
kill() { [ "$1" = -0 ] && return 0; echo "$*" >> "$root/kills"; return 0; }
: > "$root/kills"; stop_watcher
expect "TERM then KILL" "$(tr '\n' ';' < "$root/kills")" "101;-KILL 101;"

finish 21_watcher_pids_test
