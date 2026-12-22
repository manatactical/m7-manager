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
# A slower waiter saw the dead owner 999999, a faster one ($$) has the lock by now: hands off.
break_lock 999999
expect "taken over meanwhile: lock untouched" "$(cat "$root/tmp/glbattlimit.lock/pid" 2>&1)" $$
grep -q busy "$root/out" || { echo "FAIL: no busy message"; fail=1; }


# _failsafe with the lock held by a live process: it waits (the 1 s retries, a fake
# sleep here) then skips with rc 0 and touches nothing; cron retries next minute.
printf '#!/bin/sh\necho . >> "$GL_LOG"\n' > "$root/bin/sleep"; chmod +x "$root/bin/sleep"
: > "$GL_LOG"
echo 1 > "$buck/hiz_mode"; echo "1 b" > "$root/etc/glbattlimit.hiz"   # a cut the failsafe would reconnect
echo $$ > "$root/tmp/glbattlimit.lock/pid"
run _failsafe > "$root/out"; expect "_failsafe, lock busy: rc" $? 0
expect "_failsafe, lock busy: waited" "$(grep -c . "$GL_LOG")" 14
expect "_failsafe, lock busy: cut untouched" "$(cat "$buck/hiz_mode")" 1
expect "_failsafe, lock busy: silent" "$(cat "$root/out")" ""

finish 11_lock_test
