#!/bin/sh
# off keeps the failsafe while a cut it owns is in place, and turns drain off and
# removes cron when nothing is owned; uninstall removes everything, last the script.
. "$(dirname "$0")/lib.sh"

# Install the script into the fake root so SELF is the fake /usr/bin/glbattlimit.
cp "$SCRIPT" "$root/usr/bin/glbattlimit"; cp "$here/../glbattlimit-ssh" "$root/usr/bin/glbattlimit-ssh"
G=$(readlink -f "$root/usr/bin/glbattlimit")   # what the script sees as SELF
mkdir -p "$root/etc/init.d" "$root/etc/crontabs" "$root/etc/dropbear"
printf '#!/bin/sh\nexit 0\n' > "$root/etc/init.d/glbattlimit"; chmod +x "$root/etc/init.d/glbattlimit"
run() { GLBATTLIMIT_ROOT=$root $SH "$G" "$@"; }
setup() {
    echo 80 > "$root/etc/glbattlimit.conf"; : > "$root/etc/glbattlimit.drain"
    printf '%s\n' '* * * * * /sbin/other' "* * * * * $G _failsafe" > "$root/etc/crontabs/root"
    printf '%s\n' /etc/other "$G" /etc/glbattlimit.conf /etc/glbattlimit.drain /etc/glbattlimit.hiz /etc/init.d/glbattlimit > "$root/etc/sysupgrade.conf"
    printf '%s\n' 'ssh-ed25519 AAA user@host' 'ssh-ed25519 BBB m7-manager' > "$root/etc/dropbear/authorized_keys"
    chmod 644 "$buck/hiz_mode"; echo 0 > "$buck/hiz_mode"
    rm -f "$root/etc/glbattlimit.hiz" "$root/tmp/glbattlimit.hiz"
}

# A cut of ours that cannot be reconnected (hiz_mode not writable, reads 1).
setup; echo 1 > "$buck/hiz_mode"; chmod 444 "$buck/hiz_mode"
echo "1 b" > "$root/etc/glbattlimit.hiz"
run off > "$root/out"; expect "off with a stuck cut: rc" $? 1
grep -q '_failsafe$' "$root/etc/crontabs/root" || { echo "FAIL: cron line removed while a cut is in place"; fail=1; }
exists "conf kept" "$root/etc/glbattlimit.conf"
run uninstall > "$root/out"; expect "uninstall with a stuck cut: rc" $? 1
exists "uninstall removed nothing: script" "$G"
exists "uninstall removed nothing: init" "$root/etc/init.d/glbattlimit"

# Clean off: drain flag and cron line go.
setup
run off > "$root/out"; expect "off: rc" $? 0
absent "off: drain flag" "$root/etc/glbattlimit.drain"
absent "off: conf" "$root/etc/glbattlimit.conf"
grep -q '_failsafe' "$root/etc/crontabs/root" && { echo "FAIL: cron line kept after off"; fail=1; }
grep -q other "$root/etc/crontabs/root" || { echo "FAIL: other cron line lost"; fail=1; }

# A gate that cannot be released (vreg reads mV, the guard refuses it): off must not
# claim normal charging, and leaves the limit, the gate marker and a watcher that retries.
setup; echo 3900 > "$buck/vreg"; echo 0 > "$buck/charge_en"; echo 0 > "$pump/charge_en"
: > "$root/tmp/glbattlimit.gated"; echo "4400000 1" > "$root/tmp/glbattlimit.saved"
run off > "$root/out"; expect "off, gate stuck: rc" $? 1
expect "off, gate stuck: first line" "$(head -1 "$root/out" | cut -c1-6)" "ERROR:"
grep -q 'normal charging' "$root/out" && { echo "FAIL: off claims normal charging"; fail=1; }
expect "off, gate stuck: conf" "$(cat "$root/etc/glbattlimit.conf" 2>&1)" 80
exists "off, gate stuck: gate marker" "$root/tmp/glbattlimit.gated"
grep -q '_failsafe$' "$root/etc/crontabs/root" || { echo "FAIL: cron line removed while the gate is stuck"; fail=1; }
n=0; until [ -s "$root/tmp/glbattlimit.pid" ] || [ "$n" -ge 50 ]; do sleep 0.1; n=$((n + 1)); done
kill -0 "$(cat "$root/tmp/glbattlimit.pid" 2>/dev/null)" 2>/dev/null || { echo "FAIL: no watcher left to retry"; fail=1; }
killw() { w=$(cat "$root/tmp/glbattlimit.pid" 2>/dev/null); [ -z "$w" ] || kill -KILL "$w" 2>/dev/null; rm -f "$root/tmp/glbattlimit.pid" "$root/tmp/glbattlimit.limit"; }
killw
run uninstall > "$root/out"; expect "uninstall, gate stuck: rc" $? 1
exists "uninstall, gate stuck: script" "$G"
grep -q m7-manager "$root/etc/dropbear/authorized_keys" || { echo "FAIL: key removed while the gate is stuck"; fail=1; }
n=0; until [ -s "$root/tmp/glbattlimit.pid" ] || [ "$n" -ge 50 ]; do sleep 0.1; n=$((n + 1)); done
killw; echo 4400000 > "$buck/vreg"; rm -f "$root"/tmp/glbattlimit.*

# A file that cannot be rewritten: uninstall changes and deletes nothing (it used to empty the file).
keys=$root/etc/dropbear/authorized_keys
stuck() {   # $1 = what, $2 = file whose rewrite fails
    before=$(cat "$2")
    run uninstall > "$root/out"; expect "uninstall, $1: rc" $? 1
    expect "uninstall, $1: file unchanged" "$(cat "$2")" "$before"
    grep -qx uninstalled "$root/out" && { echo "FAIL: 'uninstalled' printed, $1"; fail=1; }
    exists "uninstall, $1: script" "$G"; exists "uninstall, $1: wrapper" "$root/usr/bin/glbattlimit-ssh"
    grep -q m7-manager "$keys" || { echo "FAIL: app key removed, $1"; fail=1; }
}
for f in "$keys" "$root/etc/sysupgrade.conf"; do
    setup; mkdir "$f.new"   # not writable as a file, also for root
    stuck "${f##*/}.new blocked" "$f"
    rm -rf "$f.new"
done
# Full flash: the copy is cut short and grep does not say so.
setup; real=$(command -v grep)
cat > "$root/bin/grep" <<EOS
#!/bin/sh
case "\$*" in *authorized_keys) [ -p /dev/stdout ] || { : ; exit 0; } ;; esac
exec $real "\$@"
EOS
chmod +x "$root/bin/grep"
stuck "silent short write" "$keys"
rm -f "$root/bin/grep"

# off cannot rewrite the crontab: other jobs stay.
setup; mkdir "$root/etc/crontabs/root.new"
run off > "$root/out"; expect "off, crontab blocked: rc" $? 0
grep -q '^WARNING' "$root/out" || { echo "FAIL: no warning for the crontab"; fail=1; }
expect "off, crontab blocked: lines" "$(grep -c . "$root/etc/crontabs/root")" 2
rm -rf "$root/etc/crontabs/root.new"

# uninstall. The app's key is the only line here, and the file keeps its mode.
setup; echo 'ssh-ed25519 BBB m7-manager' > "$keys"; chmod 600 "$keys"; cp "$G" "$root/keep"; cp "$root/usr/bin/glbattlimit-ssh" "$root/keep-ssh"
run uninstall > /dev/null; expect "uninstall, only key: rc" $? 0
exists "uninstall, only key: file" "$keys"; expect "uninstall, only key: empty" "$(cat "$keys")" ""
expect "uninstall, only key: mode" "$(ls -l "$keys" | cut -c1-10)" "-rw-------"
cp "$root/keep" "$G"; cp "$root/keep-ssh" "$root/usr/bin/glbattlimit-ssh"
printf '#!/bin/sh\nexit 0\n' > "$root/etc/init.d/glbattlimit"; chmod +x "$root/etc/init.d/glbattlimit"
setup; : > "$root/tmp/glbattlimit.gated"
out=$(run uninstall); expect "uninstall: rc" $? 0
expect "uninstall: last line" "$(echo "$out" | tail -1)" uninstalled
absent "script" "$G"; absent "wrapper" "$root/usr/bin/glbattlimit-ssh"; absent "init script" "$root/etc/init.d/glbattlimit"
absent "conf" "$root/etc/glbattlimit.conf"; absent "drain flag" "$root/etc/glbattlimit.drain"
expect "sysupgrade.conf keeps only foreign lines" "$(cat "$root/etc/sysupgrade.conf")" "/etc/other"
expect "authorized_keys" "$(cat "$root/etc/dropbear/authorized_keys")" "ssh-ed25519 AAA user@host"
expect "state files" "$(ls "$root"/tmp | tr '\n' ' ')" ""

finish 10_off_uninstall_test
