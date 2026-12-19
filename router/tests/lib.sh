# Shared harness for the router tests; source it from a test file:
#   . "$(dirname "$0")/lib.sh"
# Everything runs against a fake sysfs under $root (GLBATTLIMIT_ROOT); nothing
# touches a real router. Run all tests with: sh router/tests/run.sh [dash|sh|"busybox sh"]
here=$(cd "$(dirname "$0")" && pwd)
SCRIPT=$here/../glbattlimit
root=$(mktemp -d)
trap 'rm -rf "$root"' 0
fail=0
SH=${GL_SH:-sh}   # the shell under test (run.sh sets GL_SH), also for the script and wrapper themselves

bat=$root/sys/class/power_supply/cw221X-bat
chg=$root/sys/class/power_supply/charger
pump=$root/sys/class/power_supply/sgm41600-standalone/device/sgm41600
buck=$chg/device/sgm41542s
mkdir -p "$bat" "$chg" "$pump" "$buck" "$root/tmp" "$root/etc" "$root/usr/bin" "$root/bin"

# Healthy battery at 90 %, charger plugged in, nothing gated or cut.
echo 90 > "$bat/capacity"; echo 4100000 > "$bat/voltage_now"; echo 500 > "$bat/current_now"
echo 250 > "$bat/temp"; echo Good > "$bat/health"; echo Charging > "$bat/status"
echo 1 > "$chg/online"; echo 2 > "$pump/charge_en"; echo 1 > "$buck/charge_en"
echo 4400000 > "$buck/vreg"; echo 0 > "$buck/hiz_mode"; echo 5200 > "$buck/vbus_adc"

# BusyBox/Linux-only commands the script calls. cut reads /proc/uptime: fake a
# clock that advances one second per call so wait loops end. pidof crond prints
# the PIDs in $GL_CROND: 4242 runs root's crontab, 4243 is GL's own (/tmp/gl_crontabs).
GL_CLOCK=$root/clock; GL_LOG=$root/log; GL_CROND=$root/crond
echo 0 > "$GL_CLOCK"; : > "$GL_LOG"; echo "4242 4243" > "$GL_CROND"
mkdir -p "$root/proc/4242" "$root/proc/4243"
printf '/usr/sbin/crond\000-f\000-c\000/etc/crontabs\000-l\0005\000' > "$root/proc/4242/cmdline"
printf '/usr/sbin/crond\000-f\000-c\000/tmp/gl_crontabs\000-l\00010\000' > "$root/proc/4243/cmdline"
export GL_CLOCK GL_LOG GL_CROND
cat > "$root/bin/cut" <<'EOS'
#!/bin/sh
case "$*" in
  *"/proc/uptime"*) c=$(( $(cat "$GL_CLOCK") + 1 )); echo "$c" > "$GL_CLOCK"; echo "$c" ;;
  *) exec /usr/bin/cut "$@" ;;
esac
EOS
printf '#!/bin/sh\necho "$*" >> "$GL_LOG"\n' > "$root/bin/logger"
printf '#!/bin/sh\nc=$(cat "$GL_CROND" 2>/dev/null); [ -n "$c" ] && echo $c\n' > "$root/bin/pidof"
chmod +x "$root/bin/cut" "$root/bin/logger" "$root/bin/pidof"
PATH=$root/bin:$PATH

# Load the functions only (everything before the command dispatch), with logging
# and sleeping stubbed.
load() {
    sed '/^case "\$1" in/,$d' "$SCRIPT" > "$root/funcs.sh"
    GLBATTLIMIT_ROOT=$root
    . "$root/funcs.sh"
    log() { echo "$*" >> "$GL_LOG"; }
    nap() { :; }
}

# Run the real script (the verb dispatch) against the fake tree.
run() { GLBATTLIMIT_ROOT=$root $SH "$SCRIPT" "$@"; }

# expect <what> <got> <want>
expect() { [ "$2" = "$3" ] || { echo "FAIL: $1 (got '$2', want '$3')"; fail=1; }; }
exists() { [ -e "$2" ] || { echo "FAIL: $1 missing"; fail=1; }; }
absent() { [ ! -e "$2" ] || { echo "FAIL: $1 present"; fail=1; }; }
finish() { [ "$fail" = 0 ] && echo "PASS $1"; exit "$fail"; }
