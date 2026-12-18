#!/bin/sh
# Lock: an empty or garbage pid file used to spin forever; a live owner still blocks.
. "$(dirname "$0")/lib.sh"
load
sleep() { :; }   # the retry waits are not what is tested

try() { ( acquire_lock ) > "$root/out" 2>&1; }

mkdir "$root/tmp/glbattlimit.lock"; : > "$root/tmp/glbattlimit.lock/pid"
try; expect "empty pid file: acquired" $? 0
mkdir "$root/tmp/glbattlimit.lock"; echo "abc" > "$root/tmp/glbattlimit.lock/pid"
try; expect "garbage pid file: acquired" $? 0
mkdir "$root/tmp/glbattlimit.lock"; echo 999999 > "$root/tmp/glbattlimit.lock/pid"
try; expect "dead owner: acquired" $? 0
mkdir "$root/tmp/glbattlimit.lock"
try; expect "no pid file at all: acquired" $? 0
mkdir "$root/tmp/glbattlimit.lock"; echo $$ > "$root/tmp/glbattlimit.lock/pid"
try; expect "live owner: busy" $? 1
grep -q busy "$root/out" || { echo "FAIL: no busy message"; fail=1; }

finish 11_lock_test
