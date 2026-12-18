#!/bin/sh
# Low-risk hardening: unsafe SELF refused, lim validated, stop_watcher re-checks PIDs
# before KILL, gate_on skips writes that would not change a register.
. "$(dirname "$0")/lib.sh"

# SELF with a shell metacharacter would land in root's crontab: refused.
mkdir "$root/a;b"; cp "$SCRIPT" "$root/a;b/glbattlimit"
out=$(GLBATTLIMIT_ROOT=$root $SH "$root/a;b/glbattlimit" status 2>&1); rc=$?
expect "unsafe SELF: rc" "$rc" 1
case "$out" in *"unsafe script path"*) ;; *) echo "FAIL: no message: $out"; fail=1 ;; esac

load

# lim in LIMF: garbage, leading zero and out-of-range values fall back to the default; 100 and 63 stand.
armed_of() {
    echo "$1" > "$root/tmp/glbattlimit.limit"; : > "$GL_LOG"
    log() { echo "$*" >> "$GL_LOG"; case "$*" in armed*) exit 0 ;; esac; }
    ( watch_loop ) 2>/dev/null
    sed -n 's/^armed, limit \([0-9]*\)%$/\1/p' "$GL_LOG"
}
expect "lim 63" "$(armed_of 63)" 63
expect "lim 100" "$(armed_of 100)" 100
expect "lim 080" "$(armed_of 080)" 80
expect "lim 5" "$(armed_of 5)" 80
expect "lim 101" "$(armed_of 101)" 80
expect "lim x;y" "$(armed_of 'x;y')" 80
expect "lim empty" "$(armed_of '')" 80
log() { echo "$*" >> "$GL_LOG"; }

# stop_watcher: a PID that stopped being a watcher meanwhile is not KILLed.
kill() { echo "$*" >> "$root/kills"; return 0; }
echo 0 > "$root/n"
watcher_pids() { n=$(( $(cat "$root/n") + 1 )); echo "$n" > "$root/n"; [ "$n" = 1 ] || [ -n "${again:-}" ] && echo 4242; }
again=""; : > "$root/kills"; stop_watcher
grep -q -- "-KILL" "$root/kills" && { echo "FAIL: KILL sent to a PID that is no watcher any more"; fail=1; }
again=1; echo 0 > "$root/n"; : > "$root/kills"; stop_watcher
grep -q -- "-KILL 4242" "$root/kills" || { echo "FAIL: stuck watcher not KILLed"; fail=1; }

# wr_diff leaves an unchanged register alone.
echo 0 > "$root/reg"; touch -t 200001010000 "$root/reg"; touch -t 200101010000 "$root/ref"
wr_diff 0 "$root/reg"; [ ! "$root/reg" -nt "$root/ref" ] || { echo "FAIL: same value rewritten"; fail=1; }
wr_diff 1 "$root/reg"; expect "changed value written" "$(cat "$root/reg")" 1

finish 20_hardening_test
