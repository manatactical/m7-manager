# Testing glbattlimit and M7 Manager

Use this checklist after a change to `router/glbattlimit`, `router/glbattlimit-ssh` or `Sources/M7Manager/main.swift`, and before a release.
Run the sections in order. Stop at the first failure.

Hands-free run of every item below that needs no hands (no unplug, heat or GUI clicks), on the Mac with the router plugged in, about 45-75 min, 3 reboots:
`M7_PASS='<root password>' sh router/tests/device.sh [router-ip]`. It installs this checkout's script, writes `docs/probe-<firmware>.txt`, restores the limit, drain setting and app key it found, and exits 0 only with no FAIL. With `NO_REBOOT=1` it skips the three reboots and what only they can show.
After a router reboot the Mac's USB link to the router stays down (169.254 address) until the cable is replugged; this is GL firmware behaviour. The runner rejoins the router's Wi-Fi with its key instead, but that rejoin has not been seen to work on its own yet.

## Status

Last hands-free run: 2026-12-19, Mudi 7 on firmware 4.10.4, branch `safety-hardening` (d6e8c25): 76 PASS, 0 FAIL, 0 SKIP. Sections 1, 2, 3.1, 3.2, 3.3 (reboot), 3.5, 4 and the command side of 5 (app key, uninstall) passed. Probe: `docs/probe-4.10.4.txt`.

Still open (needs hands, or not covered by the runner):
- 3.3: unplug while gated, and a quick replug (under 5 s).
- 3.4: above 42 °C `gate_off` writes nothing (log only if it happens); `off` with the temperature unreadable is covered offline by test 03 only.
- 4: the floor (input reconnects near 20 % or 3600 mV) is covered offline only.
- 5.1: the whole setup in the app: "Trust this router?" alert, Cancel, a changed host key, a second router in `known_hosts`, an app update with the old router script.
- 5.2: every control in the popover, the drain confirmation, a router warning shown in the app, a network switch.
- 5.3: clicking "Remove from router…" in the app; removal refused while a drain cut cannot be released.
- 6: a real firmware upgrade (`sysupgrade -l` lists our files on 4.10.4, but nothing was flashed).

Safety while testing on the router:
- Stay near the router. Have the original charger at hand.
- Do not test drain mode with a power bank as the only power source.
- If anything looks wrong, run `glbattlimit off`. If `off` refuses, run `glbattlimit drain off`, then unplug and replug the charger. If that is not enough, reboot: the chargers go back to their factory defaults.

Paths used below (router, firmware 4.8.5 and 4.10.4):

```sh
BAT=/sys/class/power_supply/cw221X-bat
BUCK=/sys/class/power_supply/charger/device/sgm41542s
PUMP=/sys/class/power_supply/sgm41600-standalone/device/sgm41600
```

## 1. Offline (Mac, no router)

```sh
dash -n router/glbattlimit && sh -n router/glbattlimit && dash -n router/glbattlimit-ssh
sh router/tests/run.sh dash      # every line PASS, exit 0
sh router/tests/run.sh sh        # same
sh router/tests/run.sh "busybox sh"   # same, on Linux (CI does this on every push)
swift build                      # Build complete, no new warnings
.build/debug/M7Manager --selftest; echo "exit=$?"   # every line "ok", exit=0
```

The router tests use a fake sysfs (`GLBATTLIMIT_ROOT`), so they do not exercise the real drivers (and BusyBox ash only where `busybox` is installed: Linux, CI). That is what sections 2-5 are for.

## 2. Phase 0 probe (router, read-only)

Run once per firmware version and save the output in `docs/probe-<firmware>.txt`. Nothing here writes to the charger.

```sh
cat /etc/glversion; uname -a
dropbear -V 2>&1 | head -1                 # >= 2020.79 means the `restrict` key option is supported
cat /proc/sys/kernel/random/boot_id
pidof crond; cat /etc/crontabs/root
cat /etc/sysupgrade.conf; sysupgrade -l | grep -E 'glbattlimit|dropbear'
for d in $BAT $BUCK $PUMP; do
  echo "== $d"
  for f in $d/*; do [ -f "$f" ] && printf '%s=%s\n' "${f##*/}" "$(cat "$f" 2>/dev/null)"; done
done
```

Questions this answers (the code assumes them, see `router/README.md`):
- [ ] `vreg` is in µV, and `vbus_adc` / `voltage_now` are in the units the script expects.
- [ ] A `health` file exists in `$BAT` and reads `Good` at room temperature.
- [ ] `temp` is in tenths of °C.
- [ ] Is there a watchdog attribute on the buck? What does it read?
- [ ] dropbear version (decides whether the key line can use `restrict`).
- [ ] `sysupgrade -l` lists the glbattlimit files after `glbattlimit on` (it adds them to `/etc/sysupgrade.conf`).

## 3. Router script on the device

Install it with the app (section 5.1) or by hand, as in `router/README.md`. Run `logread -f -e glbattlimit` in a second SSH session for the whole section.

### 3.1 Limit basics
- [ ] `glbattlimit status` prints every line, `Version : N` comes first and matches `GLBL_VERSION` in the bundled script (`grep ^GLBL_VERSION= router/glbattlimit`), and `Buck vreg` comes last.
- [ ] `glbattlimit on 70` with the charger plugged in and the gauge above 70: within about 60 s after plug-in (180 s after boot), `Gate : held` shows, the pump reads `charge_en=0`, the buck reads `charge_en=0`, and `vreg` is between 3900000 and 4400000.
- [ ] Gauge below the limit: the gate is released, `vreg` goes back to the saved value (at most 4400000), and charging resumes (`Current` > 0).
- [ ] `glbattlimit on 49` and `glbattlimit on abc` are refused.
- [ ] `glbattlimit off`: the gate is released, the cron line is gone (`grep _failsafe /etc/crontabs/root` prints nothing), and `status` shows `Limit : off`.

### 3.2 Full charge
- [ ] `glbattlimit full`: `status` shows `full charge until 100 %`, and the battery charges.
- [ ] `glbattlimit full off`: back to the armed limit, with no GUI value round-trip.

### 3.3 Plug, unplug, reboot
- [ ] Unplug while gated: `status` shows `on battery, applies at next plug-in`, with no errors in the log.
- [ ] Quick replug (under 5 s): the watcher counts it as a new plug-in and waits PLUG_SETTLE again.
- [ ] Reboot while gated: after boot, nothing is written before 180 s of uptime. Then the limit comes back. A gate still in the registers is adopted, not doubled.

### 3.4 Temperature
- [ ] A normal `temp` keeps the normal behaviour.
- [ ] Hard to cause safely, so check it in the log only if it happens: above 42 °C, `gate_off` writes nothing (no `vreg` change every 15 s).
- [ ] `glbattlimit off` with the temperature unreadable or out of range (a sensor fault; if you cannot cause one, run the offline test 03) releases anyway: exit 0, `Gate` gone, `vreg` back to the saved value (never above 4400000), and the buck stays off if `health` is not `Good`.

### 3.5 Lock and watcher
- [ ] Two `glbattlimit on 70` calls at the same time: one watcher only (`pidof` / `ps | grep _watch`).
- [ ] `echo -n > /tmp/glbattlimit.pid; glbattlimit status` returns at once (no busy spin).
- [ ] `kill -9 <watcher PID>`: within a minute the cron failsafe handles it (log line), and `status` shows `armed ... watcher not running`.

## 4. Drain mode on the device (riskiest: do it last, with the charger at hand)

Before you start: the battery is above the limit and above 20 %, the charger is plugged in, and `pidof crond` prints a PID.

- [ ] `glbattlimit drain on`, then wait for PLUG_SETTLE. `status` shows `Drain : on - draining (charger input cut)`, `Current` is negative, and the router stays up.
- [ ] Note the raw `hiz_mode` value while cut and while connected. Firmware 4.8.5 and 4.10.4 are inverted: `echo 0` cuts. Record it in the probe file.
- [ ] The gauge reaches the limit: the input reconnects and the gate holds. There is no second cut until an unplug and replug (one cut per plug-in).
- [ ] Floor: with the cut active and the battery near 20 % or 3600 mV, the input reconnects by itself.
- [ ] Hung watcher: `kill -STOP <watcher PID>` during a cut. Within about 2 min (HB_STALE 90 s plus the cron minute) the failsafe reconnects the input. Then `kill -CONT <PID>`.
- [ ] No cron: stop crond (`/etc/init.d/cron stop`). The script either restarts it or refuses to cut. A cut must never happen without crond running. Start crond again afterwards.
- [ ] `glbattlimit off` during a cut: the input reconnects, then `off` completes. If the reconnect cannot be verified, `off` exits 1 and keeps the cron failsafe.
- [ ] Reboot during a cut: after boot the input is connected again (orphaned-cut reconnect), and `/etc/glbattlimit.hiz` holds the new `boot_id` or is gone.
- [ ] Reboot with an input cut that is not ours (`/etc/glbattlimit.hiz` absent, for example one GL's own firmware made): nothing is written to `hiz_mode`, and the log has no "orphaned" line. With the file present, it is reconnected.
- [ ] `glbattlimit drain off`.

## 5. Mac app against the router

### 5.1 Setup and host key
- [ ] Fresh setup (delete `~/Library/Application Support/M7Manager/known_hosts` first): a "Trust this router?" alert shows the fingerprint before the password is used. Compare it with the `Fingerprint:` line of `dropbearkey -y -f /etc/dropbear/dropbear_ed25519_host_key` on the router (older dropbear prints MD5; then compare the key itself with `ssh-keyscan -t ed25519 <router>`).
- [ ] Choose Cancel: the setup stops, and nothing is installed on the router (`ls /usr/bin/glbattlimit*`).
- [ ] Trust and Continue: the setup finishes, and the Settings fingerprint matches.
- [ ] Changed host key (edit the key in `known_hosts`): every command is refused with the identity-changed message. "Trust new router" removes only that host's line, and the next setup asks again.
- [ ] `tmutil isexcluded ~/Library/Application\ Support/M7Manager ~/Library/Application\ Support/M7Manager/id_ed25519` reports both as excluded.
- [ ] On the router, the key line in `/etc/dropbear/authorized_keys` has `command="/usr/bin/glbattlimit-ssh"` and ends with ` m7-manager`.
- [ ] The restricted key cannot run anything else: `ssh -i ~/Library/Application\ Support/M7Manager/id_ed25519 root@<router> id` prints `ERROR: command not allowed`.

- [ ] `known_hosts` already holds a second router or another key type: setup appends this router and does not wipe the other entries. A router that only has an RSA or ECDSA host key still gets the fingerprint prompt.
- [ ] App update with the OLD router script still installed (older `GLBL_VERSION` or no `Version` line): the popover shows only the "Router update needed" setup form, with no Cancel, until setup installs the bundled script; then the controls come back. Before setup, Remove (Settings) fails with "command not allowed", not silently.

### 5.2 Controls
- [ ] Limit presets and Off update `status` in the popover.
- [ ] Full charge, then press it again: the app sends `full off`, and the limit is back.
- [ ] Drain toggle on: a confirmation alert with the power-bank warning. Cancel leaves it off. Turning it off needs no confirmation.
- [ ] A warning from the router (for example a drain cut that cannot be reconnected) shows in the app, not just a silent status.
- [ ] Switch Wi-Fi or network and back: the API data recovers by itself (new login), with no error.

### 5.3 Remove from router
- [ ] Settings → Router → "Remove from router…" → Remove. The app goes back to setup.
- [ ] On the router, all of these print nothing:
  ```sh
  ls /usr/bin/glbattlimit* /etc/glbattlimit* /etc/init.d/glbattlimit /tmp/glbattlimit* 2>/dev/null
  grep -E 'glbattlimit' /etc/crontabs/root /etc/sysupgrade.conf
  grep m7-manager /etc/dropbear/authorized_keys
  ```
- [ ] The chargers are back to factory values: `vreg` 4400000, the buck `charge_en` 1, and charging resumes.
- [ ] With a drain cut that cannot be released, removal fails, the router's message shows in the app, and the key stays.

### 5.4 CI
- [ ] Before a release: the latest GitHub Actions run (workflow `test`) is green on the release commit, including the router tests under `busybox sh`.

## 6. Firmware upgrade (only when a new GL firmware is out)

- [ ] Before flashing: `glbattlimit drain off` (as the README says).
- [ ] Flash with "Keep settings". After boot, check that `/usr/bin/glbattlimit`, `/usr/bin/glbattlimit-ssh`, `/etc/glbattlimit.conf` and `/etc/init.d/glbattlimit` are still there, the limit resumes, and the app still connects without setup.
- [ ] If any file is missing, `sysupgrade.conf` is not honoured on this firmware: note it in the probe file and in `router/README.md`.
- [ ] Repeat sections 2 and 3.1 on the new firmware before trusting it.
