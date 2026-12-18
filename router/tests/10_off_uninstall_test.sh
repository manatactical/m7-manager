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

# uninstall.
setup; : > "$root/tmp/glbattlimit.gated"
out=$(run uninstall); expect "uninstall: rc" $? 0
expect "uninstall: last line" "$(echo "$out" | tail -1)" uninstalled
absent "script" "$G"; absent "wrapper" "$root/usr/bin/glbattlimit-ssh"; absent "init script" "$root/etc/init.d/glbattlimit"
absent "conf" "$root/etc/glbattlimit.conf"; absent "drain flag" "$root/etc/glbattlimit.drain"
expect "sysupgrade.conf keeps only foreign lines" "$(cat "$root/etc/sysupgrade.conf")" "/etc/other"
expect "authorized_keys" "$(cat "$root/etc/dropbear/authorized_keys")" "ssh-ed25519 AAA user@host"
expect "state files" "$(ls "$root"/tmp | tr '\n' ' ')" ""

finish 10_off_uninstall_test
