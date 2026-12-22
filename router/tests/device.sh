#!/bin/sh
# Hands-free device test for glbattlimit on a real Mudi 7: docs/TESTING.md sections 1-6,
# every item that needs no hands (no unplug, no heat, no GUI clicks).
#
#   M7_PASS='<router root password>' sh router/tests/device.sh [router-ip]     # exit 0 = no FAIL
#
# Runs on the Mac. It installs this checkout's router/glbattlimit and router/glbattlimit-ssh,
# reboots the router 3 times, runs drain mode (the router runs on battery for up to ~40 min),
# uninstalls through the app key, then reinstalls and restores the limit, drain setting and app
# key found at the start. About 45-75 min. The charger must stay plugged in.
# NO_REBOOT=1 skips the reboots and the checks that need them.
# Host key: the one the app pinned (M7 Manager known_hosts) or M7_KNOWN_HOSTS; never trusts a new one.
set -u
HOST=${1:-192.168.8.1}
: "${M7_PASS:?set M7_PASS to the router root password}"
cd "$(dirname "$0")/../.." || exit 1
APPD="$HOME/Library/Application Support/M7Manager"
AK="$APPD/id_ed25519"
W=$(mktemp -d) || exit 1
cp "${M7_KNOWN_HOSTS:-$APPD/known_hosts}" "$W/kh" || { echo "no pinned host key: run the app setup first or set M7_KNOWN_HOSTS"; exit 1; }
printf '#!/bin/sh\nprintf "%%s\\n" "$M7_PASS"\n' > "$W/askpass"; chmod 700 "$W/askpass"
export M7_PASS SSH_ASKPASS="$W/askpass" SSH_ASKPASS_REQUIRE=force
O="-F /dev/null -o UserKnownHostsFile=$W/kh -o StrictHostKeyChecking=yes -o ControlPath=$W/cm -o ConnectTimeout=8 -o ServerAliveInterval=5 -o ServerAliveCountMax=3"
G=/usr/bin/glbattlimit
NP=0 NF=0 NS=0 WP="" FOREIGN="" RESTORED="" ORIG_CONF="" ORIG_DRAIN="" ORIG_KEY="" HW=""

# Defined on the router before every command.
PRE='B=/sys/class/power_supply/charger/device/sgm41542s P=/sys/class/power_supply/sgm41600-standalone/device/sgm41600
T=/sys/class/power_supply/cw221X-bat C=/sys/class/power_supply/charger G=/usr/bin/glbattlimit
up() { cut -d. -f1 /proc/uptime; }
regs() { echo "up=$(up) cap=$(cat $T/capacity) mV=$(( $(cat $T/voltage_now) / 1000 )) mA=$(cat $T/current_now) temp=$(cat $T/temp) online=$(cat $C/online) pump=$(cat $P/charge_en) buck=$(cat $B/charge_en) vreg=$(cat $B/vreg) hiz=$(cat $B/hiz_mode) vbus=$(cat $B/vbus_adc) gated=$([ -e /tmp/glbattlimit.gated ] && echo y || echo n)"; }
iscut() { [ "$(cat $B/hiz_mode)" = 1 ]; }
gated() { [ -e /tmp/glbattlimit.gated ] && [ "$(cat $P/charge_en)" = 0 ] && [ "$(cat $B/charge_en)" = 0 ] && v=$(cat $B/vreg) && [ "$v" -ge 3900000 ] && [ "$v" -lt 4400000 ]; }
released() { [ ! -e /tmp/glbattlimit.gated ] && [ "$(cat $B/vreg)" -le 4400000 ] && [ "$(cat $B/charge_en)" = 1 ]; }
nwatch() { ps w | grep -c "[g]lbattlimit _watch"; }
glog() { logread | grep glbattlimit; }
'
# The master can die when the Mac switches link after a reboot: reopen it, never fall back to keys.
r() { ssh $O -O check root@"$HOST" 2>/dev/null || connect 120 || return 255; ssh $O -o BatchMode=yes root@"$HOST" "$PRE$1"; }
# App key, forced command: what the Mac app can do.
a() { ssh -F /dev/null -i "$AK" -o IdentitiesOnly=yes -o UserKnownHostsFile="$W/kh" -o StrictHostKeyChecking=yes -o BatchMode=yes -o ControlPath=none root@"$HOST" "$1" 2>&1; }
# After a router reboot the Mac may auto-join another Wi-Fi first, and the router's USB (gsi.ecm)
# link receives nothing until a replug: rejoin the router's Wi-Fi (its live SSID and key, read at start).
WIFI="" WIFIKEY=""
WIFIDEV=$(networksetup -listallhardwareports | awk '/Wi-Fi/{getline; print $2}')
connect() {   # $1 = seconds to keep trying (the router may be rebooting)
    e=$(( $(date +%s) + ${1:-30} )); n=0
    until ssh $O -o ControlMaster=yes -o ControlPersist=yes -o PubkeyAuthentication=no -fN root@"$HOST" </dev/null 2>/dev/null; do
        [ "$(date +%s)" -lt "$e" ] || return 1
        n=$((n + 1))
        [ -z "$WIFI" ] || [ $((n % 6)) != 0 ] || ping -c1 -t2 "$HOST" >/dev/null 2>&1 ||
            networksetup -setairportnetwork "$WIFIDEV" "$WIFI" "$WIFIKEY" >/dev/null 2>&1
        sleep 5
    done
}

say()  { printf '\n== %s  (%s)\n' "$*" "$(date +%H:%M:%S)"; }
pass() { echo "PASS  $*"; NP=$((NP + 1)); }
fail() { echo "FAIL  $*"; NF=$((NF + 1)); r regs 2>/dev/null | sed 's/^/      /'; return 1; }
skip() { echo "SKIP  $*"; NS=$((NS + 1)); }
chk()  { if r "$2" >/dev/null 2>&1; then pass "$1"; else fail "$1"; fi; }
# waitfor DESC SECONDS COND: poll every 5 s; long waits print the registers every minute.
waitfor() {
    s=$(date +%s); i=0
    while :; do
        r "$3" >/dev/null 2>&1 && { pass "$1 ($(( $(date +%s) - s )) s)"; return 0; }
        [ $(( $(date +%s) - s )) -lt "$2" ] || { fail "$1 (not within $2 s)"; return 1; }
        i=$((i + 1)); [ "$2" -le 300 ] || [ $((i % 12)) != 0 ] || r regs 2>/dev/null | sed 's/^/      /'
        sleep 5
    done
}
# never DESC SECONDS COND: COND must stay false the whole time.
never() {
    s=$(date +%s)
    while [ $(( $(date +%s) - s )) -lt "$2" ]; do
        r "$3" >/dev/null 2>&1 && { fail "$1"; return 1; }
        sleep 5
    done
    pass "$1 ($2 s)"
}
showlog() { r "glog | tail -n ${1:-12}" 2>/dev/null | sed 's/^/   log| /'; }
reboot_router() {
    showlog 15
    echo "   rebooting ..."
    r 'reboot' >/dev/null 2>&1
    ssh $O -O exit root@"$HOST" 2>/dev/null
    sleep 40
    connect 400 || { fail "router back after reboot"; exit 1; }
    echo "   back, uptime $(r up) s"
}
install() {
    for f in glbattlimit glbattlimit-ssh; do r "cat > /tmp/$f.new" < "router/$f" || return 1; done
    r 'for f in glbattlimit glbattlimit-ssh; do sh -n /tmp/$f.new && chmod 755 /tmp/$f.new && mv /tmp/$f.new /usr/bin/$f || exit 1; done' || return 1
    [ "$(r 'md5sum /usr/bin/glbattlimit /usr/bin/glbattlimit-ssh' | awk '{print $1}' | tr '\n' ' ')" = "$(md5 -q router/glbattlimit router/glbattlimit-ssh | tr '\n' ' ')" ]
}
unforeign() {   # undo the test's own manual cut: write the opposite of the cutting value, verify
    [ -n "$FOREIGN" ] || return 0
    r '[ "$(cat $B/hiz_mode)" = 0 ] || { echo '"$(( 1 - HW ))"' > $B/hiz_mode; sleep 3; [ "$(cat $B/hiz_mode)" = 0 ]; }' && FOREIGN="" && return 0
    echo "!! could not reconnect the test's manual cut: unplug and replug the charger"; return 1
}
restore() {
    [ -z "$RESTORED" ] || return 0; RESTORED=1
    say "Restore the state found at start"
    [ -z "$WP" ] || r "kill -CONT $WP" 2>/dev/null
    if connect 400; then
        unforeign
        r "[ -x $G ] && [ -x /usr/bin/glbattlimit-ssh ]" || install || echo "!! reinstall failed"
        [ -z "$ORIG_KEY" ] || printf '%s\n' "$ORIG_KEY" | r 'K=/etc/dropbear/authorized_keys; grep -q " m7-manager$" $K || cat >> $K'
        if [ -n "$ORIG_CONF" ]; then
            r "$G on $ORIG_CONF" >/dev/null
            if [ -n "$ORIG_DRAIN" ]; then r "$G drain on" >/dev/null; else r "$G drain off" >/dev/null; fi
        else
            r "$G off" >/dev/null
        fi
        r "$G status" | sed 's/^/   /'
        ssh $O -O exit root@"$HOST" 2>/dev/null
    else
        echo "!! router unreachable: check it by hand (glbattlimit status)"
    fi
    rm -rf "$W"
    printf '\n== RESULT: %s PASS, %s FAIL, %s SKIP\n' "$NP" "$NF" "$NS"
}
trap 'restore; [ "$NF" = 0 ]; exit $?' EXIT
trap 'exit 130' INT TERM

# ---------------------------------------------------------------------------
say "1. Offline"
for s in dash sh; do
    if sh router/tests/run.sh "$s" >"$W/t.out" 2>&1; then pass "router tests under $s"; else fail "router tests under $s"; tail -20 "$W/t.out"; fi
done
if swift build >"$W/b.out" 2>&1 && .build/debug/M7Manager --selftest >"$W/s.out" 2>&1; then pass "swift build + selftest"; else fail "swift build + selftest"; tail -20 "$W/b.out" "$W/s.out"; fi

say "Connect $HOST"
connect 30 || { echo "cannot log in to $HOST (password, host key or network)"; RESTORED=1; exit 1; }
WIFI=$(r 'iw dev | awk "/ssid/{print \$2; exit}"')   # the live AP, not a disabled uci section
# networksetup cannot read the keychain (-3900): take the key of the enabled section with that SSID.
WIFIKEY=$(r "for s in \$(uci show wireless | sed -n \"s/^wireless\\.\\([^.]*\\)\\.ssid='$WIFI'\$/\\1/p\"); do [ \"\$(uci -q get wireless.\$s.disabled)\" = 1 ] || { uci -q get wireless.\$s.key; break; }; done")
echo "   Wi-Fi to rejoin after a reboot: ${WIFI:-none} on $WIFIDEV"
ORIG_CONF=$(r 'cat /etc/glbattlimit.conf 2>/dev/null')
ORIG_DRAIN=$(r '[ -e /etc/glbattlimit.drain ] && echo 1')
ORIG_KEY=$(r 'grep " m7-manager$" /etc/dropbear/authorized_keys')
FW=$(r 'cat /etc/glversion')
echo "   firmware $FW, armed limit '${ORIG_CONF:-off}', drain '${ORIG_DRAIN:-off}', app key $([ -n "$ORIG_KEY" ] && echo present || echo absent)"
r regs | sed 's/^/   /'

say "2. Phase 0 probe -> docs/probe-$FW.txt"
r 'cat /etc/glversion; uname -a; dropbear -V 2>&1 | head -1; cat /proc/sys/kernel/random/boot_id
pidof crond; cat /etc/crontabs/root; cat /etc/sysupgrade.conf
for d in $T $B $P; do echo "== $d"; for f in $d/*; do [ -f "$f" ] && printf "%s=%s\n" "${f##*/}" "$(cat "$f" 2>/dev/null)"; done; done' > "docs/probe-$FW.txt" 2>&1
chk "vreg reads in uV (3.5-4.77 V)" 'v=$(cat $B/vreg); [ "$v" -ge 3500000 ] && [ "$v" -le 4770000 ]'
chk "voltage_now in uV" 'v=$(cat $T/voltage_now); [ "$v" -ge 3000000 ] && [ "$v" -le 4500000 ]'
chk "temp in tenths of C (0-60 C)" 't=$(cat $T/temp); [ "$t" -ge 0 ] && [ "$t" -le 600 ]'
chk "health file reads Good" '[ "$(cat $T/health)" = Good ]'
chk "hiz_mode reads 0 or 1, vbus_adc numeric" 'case "$(cat $B/hiz_mode)" in 0|1) ;; *) exit 1 ;; esac; case "$(cat $B/vbus_adc)" in ""|*[!0-9]*) exit 1 ;; esac'
echo "   dropbear: $(r 'dropbear -V 2>&1 | head -1')  (>= 2020.79 supports the restrict key option)"
echo "   buck attributes: $(r 'ls $B | tr "\n" " "')"

say "Install this checkout's script and wrapper"
if install; then pass "installed (md5 matches router/)"; else fail "install"; exit 1; fi
r "$G off" | sed 's/^/   /'; chk "off releases what the old script left" "$G status | grep -q '^Limit *: off' && ! iscut"
# online reads 0 during a drain cut: only after off (which reconnects) does it tell whether a charger is in.
waitfor "charger plugged in (needed by this test)" 20 '[ "$(cat $C/online)" = 1 ]' || { echo "plug the charger in and run again"; exit 1; }
chk "status: Version first, matches GLBL_VERSION" "[ \"\$($G status | head -1)\" = 'Version   : $(sed -n 's/^GLBL_VERSION=//p' router/glbattlimit)' ]"
chk "status: Buck vreg last" "$G status | tail -1 | grep -q '^Buck vreg'"

CAP=$(r 'cat $T/capacity')
L=$((CAP - 3)); H=$((CAP + 5)); [ "$H" -le 100 ] || H=100
say "3.1 Limit basics (gauge $CAP %, gate at $L, release at $H)"
if [ "$L" -lt 50 ]; then
    skip "3.1-3.5 need the gauge at 53 % or more"
else
    r "$G on $L" | sed 's/^/   /'
    waitfor "gate held: pump 0, buck 0, vreg 3.9-4.4 V" 60 gated
    for f in /usr/bin/glbattlimit /usr/bin/glbattlimit-ssh /etc/glbattlimit.conf /etc/init.d/glbattlimit; do
        chk "sysupgrade keeps $f" "sysupgrade -l | grep -qx $f"
    done
    r "$G on $H" >/dev/null
    waitfor "above the gauge: gate released, vreg <= 4.4 V, buck on" 60 released
    waitfor "charging resumes" 120 '[ "$(cat $T/current_now)" -gt 0 ]'
    for v in 49 abc 101 080; do chk "on $v refused" "! $G on $v"; done
    r "$G off" >/dev/null
    chk "off: cron line gone" '! grep -q _failsafe /etc/crontabs/root'
    chk "off: Limit off, no Gate" "$G status | grep -q '^Limit *: off' && ! $G status | grep -q '^Gate' && [ \$(cat \$B/vreg) -le 4400000 ]"

    say "3.2 Full charge"
    r "$G on $L" >/dev/null
    waitfor "gate held" 60 gated
    r "$G full" >/dev/null
    chk "status shows the full charge" "$G status | grep -q 'full charge until 100 %'"
    waitfor "full: gate released" 60 released
    r "$G full off" >/dev/null
    waitfor "full off: gate back, no GUI round-trip" 60 "gated && [ \$(cat /etc/glbattlimit.conf) = $L ]"

    say "3.5 Lock and watcher"
    r "$G on $L >/dev/null & $G on $L >/dev/null & wait"
    sleep 5
    chk "two parallel on: one watcher" '[ "$(nwatch)" = 1 ] && ps w | grep "[g]lbattlimit _watch" | awk "{print \$1}" | grep -qx "$(cat /tmp/glbattlimit.pid)"'
    waitfor "gate held again" 60 gated
    chk "empty pid file: status returns at once" "p=\$(cat /tmp/glbattlimit.pid); : > /tmp/glbattlimit.pid; s=\$(up); $G status >/dev/null; e=\$(( \$(up) - s )); echo \$p > /tmp/glbattlimit.pid; [ \$e -le 2 ]"
    r 'kill -9 $(cat /tmp/glbattlimit.pid)'; sleep 2
    chk "kill -9 watcher: status says armed, watcher not running" "$G status | grep -q 'armed .*watcher not running'"
    r "$G on $L" >/dev/null
    waitfor "on again: gate held, one watcher" 60 'gated && [ "$(nwatch)" = 1 ]'

    say "3.3 Reboot while gated"
    if [ -n "${NO_REBOOT:-}" ]; then skip "3.3 (NO_REBOOT)"; else
    reboot_router
    # The first sample shows whether a reboot resets the chargers (Phase 0 question).
    echo "   first sample after boot: $(r regs)"
    early=""; [ "$(r up)" -lt 178 ] || early=late
    while :; do
        s=$(r 'echo "$(up) $(glog | grep -c "settled - limit")"; regs') || break
        set -- $s
        [ "$1" -ge 178 ] && break
        [ "$2" = 0 ] || early=1
        echo "$s" | sed -n '2s/^/      /p'
        sleep 15
    done
    case "$early" in
      "") pass "nothing gated before 180 s of uptime" ;;
      late) skip "nothing gated before 180 s: the Mac reached the router only after that" ;;
      *) fail "gated before 180 s of uptime" ;;
    esac
    waitfor "limit back after boot, one watcher" 150 'gated && [ "$(nwatch)" = 1 ]'
    showlog 8
    fi
fi

say "4. Drain mode"
CAP=$(r 'cat $T/capacity'); L=$((CAP - 1))
if [ "$L" -lt 51 ] || ! r '[ "$(cat $C/online)" = 1 ]'; then
    skip "4 needs gauge >= 52 % and the charger plugged in"
else
    r "$G off; $G drain on" | sed 's/^/   /'
    r '/etc/init.d/cron stop' >/dev/null 2>&1
    chk "our crond stopped for the no-cron check" '! ps w | grep -q "[c]rond .*-c /etc/crontabs"'
    r "$G on $L" >/dev/null
    waitfor "drain: input cut at gauge $CAP > limit $L" 90 iscut
    chk "our crond running when the cut happened (script started it)" 'ps w | grep -q "[c]rond .*-c /etc/crontabs"'
    chk "cron failsafe line present" 'grep -qx "\* \* \* \* \* /usr/bin/glbattlimit _failsafe" /etc/crontabs/root'
    HW=$(r 'cat /tmp/glbattlimit.hiz')
    echo "   cutting write: echo $HW > hiz_mode (reads 1 while cut, 0 connected)"
    chk "/etc/glbattlimit.hiz holds the write and this boot_id" '[ "$(cat /etc/glbattlimit.hiz)" = "$(cat /tmp/glbattlimit.hiz) $(cat /proc/sys/kernel/random/boot_id)" ]'
    waitfor "on battery: current negative" 30 '[ "$(cat $T/current_now)" -lt 0 ]'
    chk "status: draining" "$G status | grep -q 'draining (charger input cut)'"

    WP=$(r 'cat /tmp/glbattlimit.pid')
    r "kill -STOP $WP"
    waitfor "hung watcher (STOP): failsafe reconnects" 240 '[ "$(cat $B/hiz_mode)" = 0 ] && glog | grep -q "failsafe: reconnected"'
    r "kill -CONT $WP"; WP=""

    r "$G on $L" >/dev/null
    waitfor "new watcher cuts again (after PLUG_SETTLE)" 120 iscut
    if r "$G off" >/dev/null; then pass "off during a cut: exit 0"; else fail "off during a cut: exit 0"; fi
    chk "off: input connected, markers and cron line gone" '[ "$(cat $B/hiz_mode)" = 0 ] && [ ! -e /tmp/glbattlimit.hiz ] && [ ! -e /etc/glbattlimit.hiz ] && ! grep -q _failsafe /etc/crontabs/root'

    say "4. Reboot during a cut"
    r "$G drain on; $G on $L" >/dev/null
    if waitfor "cut before the reboot" 60 iscut && [ -z "${NO_REBOOT:-}" ]; then
        reboot_router
        echo "   first sample after boot: $(r regs)"
        chk "after boot: no cut left from the earlier boot" '! iscut || [ "$(cut -d" " -f2 /etc/glbattlimit.hiz)" = "$(cat /proc/sys/kernel/random/boot_id)" ]'
        chk "/etc/glbattlimit.hiz gone or holds the new boot_id" '[ ! -e /etc/glbattlimit.hiz ] || [ "$(cut -d" " -f2 /etc/glbattlimit.hiz)" = "$(cat /proc/sys/kernel/random/boot_id)" ]'
        showlog 8
    fi

    say "4. Drain down to the limit $L (up to 40 min)"
    waitfor "limit reached: input connected, gate held, gauge <= $L" 2400 "[ \$(up) -ge 200 ] && ! iscut && gated && [ \$(cat \$T/capacity) -le $L ]"
    never "no second cut in this plug-in" 90 iscut

    say "4. A cut that is not ours"
    r "$G drain off" >/dev/null
    if [ -z "$HW" ]; then
        skip "foreign cut: cutting value unknown"
    else
        FOREIGN=1
        r "echo $HW > \$B/hiz_mode"
        if waitfor "manual cut (no marker) lands" 10 iscut; then
            r "$G _failsafe"
            never "failsafe and watcher leave it alone" 30 '[ "$(cat $B/hiz_mode)" = 0 ]'
            chk "no marker file" '[ ! -e /etc/glbattlimit.hiz ] && [ ! -e /tmp/glbattlimit.hiz ]'
            [ -n "${NO_REBOOT:-}" ] || {
            reboot_router
            echo "   first sample after boot: $(r regs)"
            r 'while [ $(up) -lt 200 ]; do sleep 5; done'
            chk "boot: no orphaned-cut action on a foreign cut" '! glog | grep -q "orphaned"'
            echo "   hiz_mode at uptime 200: $(r 'cat $B/hiz_mode') (1 = still cut: the test reconnects it now)"
            }
        fi
        if unforeign; then pass "test cut reconnected"; else fail "test cut reconnected"; fi
    fi
fi

say "5. App key (forced command)"
if [ -z "$ORIG_KEY" ] || [ ! -r "$AK" ]; then
    skip "5: no app key on the router or on this Mac"
else
    chk "key line: forced command, ends with m7-manager" 'grep -q "^command=\"/usr/bin/glbattlimit-ssh\",.* m7-manager$" /etc/dropbear/authorized_keys'
    for c in id 'on 49 gui' 'on 70 gui; id' 'status; id' 'on 70'; do
        if a "$c" | grep -q 'ERROR: command not allowed'; then pass "app key refuses '$c'"; else fail "app key refuses '$c'"; fi
    done
    if [ "$(a status | head -1)" = "Version   : $(sed -n 's/^GLBL_VERSION=//p' router/glbattlimit)" ]; then pass "app key: status, Version first"; else fail "app key: status"; fi
    for c in 'on 70 gui' full 'full off' 'drain on' 'drain off' off; do
        o=$(a "$c")
        if [ $? = 0 ] && echo "$o" | tail -1 | grep -q '^Buck vreg'; then pass "app key: '$c' + status"; else fail "app key: '$c'"; echo "$o" | sed 's/^/      /'; fi
    done
    if tmutil isexcluded "$APPD" "$AK" | grep -c '\[Excluded\]' | grep -qx 2; then pass "app folder and key excluded from backups"; else fail "Time Machine exclusion"; fi

    say "5.3 Remove from router (uninstall via the app key)"
    r "$G on $L" >/dev/null
    if [ "$(a uninstall | tail -1)" = uninstalled ]; then pass "uninstall prints uninstalled"; else fail "uninstall"; fi
    chk "nothing of ours left" 'ls /usr/bin/glbattlimit* /etc/glbattlimit* /etc/init.d/glbattlimit /tmp/glbattlimit* >/dev/null 2>&1 && exit 1; ! grep -q glbattlimit /etc/crontabs/root /etc/sysupgrade.conf && ! grep -q m7-manager /etc/dropbear/authorized_keys'
    chk "chargers back: vreg 4400000, buck on" '[ "$(cat $B/vreg)" = 4400000 ] && [ "$(cat $B/charge_en)" = 1 ]'
    waitfor "charging resumes" 120 '[ "$(cat $T/current_now)" -gt 0 ]'
fi
# restore (EXIT trap) reinstalls, puts the key back and re-arms what was found at start
