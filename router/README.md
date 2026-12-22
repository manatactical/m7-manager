# glbattlimit

Charge limit script for the **GL.iNet Mudi 7 (GL-E5800)**. Stops charging at a
configurable state of charge while the router keeps running from USB-C power —
so you no longer have to pull the battery out for stationary 24/7 operation,
and the UPS behaviour during a power blip stays intact.

Using a Mac? The [M7 Manager app](../README.md) installs and controls this
script for you, no SSH needed. This page is for everyone else, and for anyone
who wants the details.

> [!WARNING]
> **Unofficial third-party script**, not affiliated with GL.iNet. It changes how
> the Mudi 7 charges its battery. The author is not responsible for any damage
> to the device, its battery or anything else, or for a lost warranty. **You use
> it at your own risk.** See [Disclaimer](#disclaimer).

Tested on firmware **4.8.5** and **4.10.4**. No kernel module, no patched firmware: a single
POSIX shell script writing to sysfs attributes that the stock drivers already
expose. What it writes to flash: the armed limit (`/etc/glbattlimit.conf`), a
small init script, lines in `/etc/sysupgrade.conf`, and with drain mode the
drain flag (`/etc/glbattlimit.drain`), a cut marker (`/etc/glbattlimit.hiz`,
only while the input is cut) and a cron line. `off` removes them again, and
`uninstall` removes everything.

```
# glbattlimit on 80 gui
GUI 80 % -> gauge 71 % (estimate, see README)
Charge limit active: 71 % gauge / ~80 % GUI
Currently: 65 % gauge / ~71 % GUI
Stays armed across unplug/replug and reboot until 'glbattlimit off'.
```

> **The router displays a different percentage than the fuel gauge reports.**
> The script understands both scales. See
> [The two percentage scales](#the-two-percentage-scales) before picking a number.

---

## Quick start (no Mac)

You need a Mudi 7 (GL-E5800) on firmware 4.8.x or 4.10.x and a computer on its Wi-Fi or
LAN. On Windows, PowerShell has `ssh` built in. Log in with the Admin Panel
password:

```sh
ssh root@192.168.8.1
```

Install the script on the router:

```sh
TAG=v1.3.1  # a release tag, never "main"
cd /tmp && wget -O glbattlimit.new https://raw.githubusercontent.com/manatactical/m7-manager/$TAG/router/glbattlimit
echo "568359b7e29855b20df338232bb9dc429ebf62b41dd0aaeb5d175ce27a719026  glbattlimit.new" | sha256sum -c - && sh -n glbattlimit.new && chmod +x glbattlimit.new && mv glbattlimit.new /usr/bin/glbattlimit && glbattlimit status
```

Turn the limit on (80 % as shown on the touchscreen; any value from 70 to 90):

```sh
glbattlimit on 80 gui
```

- `glbattlimit off`: charge normally again.
- `glbattlimit full`: charge to 100 % once, then the limit comes back.
- `glbattlimit drain on|off`: above the limit, run from the battery down to it
  (see [Drain mode](#drain-mode-opt-in)).
- `glbattlimit status`: show the current state.

The limit stays on through reboots and unplugging. Before a firmware update run
`glbattlimit drain off`; afterwards check that the script is still there and, if
not, install it and run `on` again (see [Install](#install)). Type `exit` to leave SSH.

## Install

### Option A — package, no SSH needed

> This installs the original upstream v1.0.0: no `full` command and the limit
> does not come back after a reboot. Use Option B for the current script.

Download
[`glbattlimit_1.0.0-1_all.ipk`](https://github.com/ChiliApple/mudi7-battery-limit/releases/latest)
and install it from the router's web interface:

**LuCI** (Admin Panel → System → Advanced Settings) → **System** → **Software** →
**Upload Package…**

LuCI will warn that the source is untrusted and show the checksums — that is
normal for any manually uploaded package, since opkg only verifies signatures on
feed indexes, not on individual files. Compare the MD5 against the release page
and continue.

Verified working on firmware 4.8.5: the package then appears in the GL.iNet
Admin Panel under **APPLICATIONS → Plug-ins** with an uninstall button.
Uninstalling releases the limit first, so the charger returns to its factory
state even when removed from the GUI. The size column may read *unknown* there —
that value comes from a feed index, which a manually installed package has none
of.

Or install over SSH:

```sh
cd /tmp && wget -O gbl.ipk https://github.com/ChiliApple/mudi7-battery-limit/releases/download/v1.0.0/glbattlimit_1.0.0-1_all.ipk && opkg install gbl.ipk
```

### Option B — script, via SSH

```sh
TAG=v1.3.1  # a release tag, never "main"
cd /tmp && wget -O glbattlimit.new https://raw.githubusercontent.com/manatactical/m7-manager/$TAG/router/glbattlimit
echo "568359b7e29855b20df338232bb9dc429ebf62b41dd0aaeb5d175ce27a719026  glbattlimit.new" | sha256sum -c - && sh -n glbattlimit.new && chmod +x glbattlimit.new && mv glbattlimit.new /usr/bin/glbattlimit && glbattlimit status
```

The script runs as root, so it is checked before it replaces anything:
it is downloaded to `/tmp` from a **pinned release tag** (not `main`, which can
change under you), `sha256sum -c` compares it with the hash published for that
tag, `sh -n` checks the syntax, and only then does `mv` put it in place. If the
check fails nothing is installed. The hash in the command belongs to the script
at that tag: for another tag, use the SHA-256 of a copy you have read
(`shasum -a 256 glbattlimit` on a Mac).

`status` must print a complete block ending with the `Buck vreg` line. If it
does not, the download was incomplete — do not use the file.

`wget` on OpenWrt may report a **smaller** transfer size than the file actually
has, because GitHub serves the raw file gzip-compressed. Check the file, not
the transfer counter:

```sh
wc -c /usr/bin/glbattlimit; sh -n /usr/bin/glbattlimit && echo "SYNTAX OK"
```

**Before flashing firmware run `glbattlimit drain off`**, so the charger input
is connected while the router reboots. `on` adds the script, `/etc/glbattlimit.*`
and the init script to `/etc/sysupgrade.conf`, so a firmware update should keep
them; check with `ls /usr/bin/glbattlimit` afterwards and re-run the install
line if it is gone. (On 4.10.4 `sysupgrade -l` lists them; an actual firmware
update has not been tested yet.) If our marker (`/etc/glbattlimit.hiz`) survived and the cut is
still in place at boot (cable in, `hiz_mode` 1, `online` 0), the boot-time
resume reconnects it and logs it. A cut with no marker of ours is GL's own and
is never touched.

## Usage

| Command | Effect |
|---|---|
| `glbattlimit on [PERCENT]` | enable limit on the **gauge** scale (default 80, range 50–100) |
| `glbattlimit on [PERCENT] gui` | enable limit on the **GUI** scale, converted automatically |
| `glbattlimit off` | release the limit, turn drain off, resume normal charging; exits 1 and keeps the cron failsafe if a cut input could not be reconnected |
| `glbattlimit uninstall` | `off`, then remove the script, init script, state and the Mac app key (see [Uninstall](#uninstall)) |
| `glbattlimit full` | lift the limit once, until the battery is truly full (gauge 100 % and charger done), then re-arm it automatically; a reboot, `on` or `off` cancels it |
| `glbattlimit full off` | cancel a running `full` and go back to the configured limit |
| `glbattlimit drain on\|off` | opt-in [drain mode](#drain-mode-opt-in): above the limit, run from the battery down to it instead of just holding the charge |
| `glbattlimit status` | current state in both scales, plus voltage, current and charger state |

```
# glbattlimit status
Limit     : active (71 % gauge / ~80 % GUI, PID 26302)
Capacity  : 65 % gauge / ~71 % GUI (estimated)
Voltage   : 4145 mV
Current   : 0 mA  (+charging -discharging 0=blocked)
Charger   : online=1
Pump      : charge_en=0  (0=off 1=bypass 2=2:1)
Drain     : off
Input     : hiz_mode=0 vbus=5250 mV
Buck vreg : 3900000 uV  (factory 4400000)
```

`Current : 0 mA` together with `online=1` is the working state: the charger is
connected, the router runs from it, and nothing flows into the cell.

The limit **stays armed until you run `off`**. When the charger is unplugged,
the watcher leaves the chargers alone and waits; when the charger is plugged
back in, the limit is re-applied (or released, if the battery is below it)
once the plug-in has settled — no need to run `on` again. The armed limit is saved to
`/etc/glbattlimit.conf` and `/etc/init.d/glbattlimit` resumes it after a
reboot. `on` also works with no charger connected: the limit applies at the
next plug-in. After `off` nothing of ours runs in the background (no watcher, no
cron line), except that if a drain cut could not be reconnected `off` exits 1 and
leaves the watcher and the cron failsafe running until it can.

After `full` the battery sits at about 100 %, above any limit, and stays there:
the limit only stops charging, it does not discharge. It is held near 100 %
until [drain mode](#drain-mode-opt-in) runs it down or the charger is unplugged
and plugged in again and the battery has since dropped below the limit.

## Drain mode (opt-in)

By default, a battery that is already above the limit when you plug in simply
holds its charge there. With `glbattlimit drain on` the router instead runs from
its battery, with the charger input cut, until it is down to the limit, then
reconnects the input and holds as usual. It is off by default and independent of
the limit: `drain off` turns it off again.

The input is cut through the buck charger's `hiz_mode` (`status` shows it on the
`Input` line: 1 = cut, 0 = connected). While it is cut the charger reports
`online=0` even though the cable is in; the script treats the cable as present
as long as `vbus_adc` stays above 4000 mV. Draining never runs during `full`, and
pauses outside 0..42 C.

A cut input that is never restored would run the router flat, so it is
reconnected on every way out: when the limit is reached, on unplug, when the
watcher stops (`off`, `on`, TERM), and at boot. On top of that, `drain on`
installs a cron line that runs `glbattlimit _failsafe` every minute and
reconnects the input if the watcher is gone, drain or the limit is off, or the
battery is at 20 % or below, or the cell is under 3600 mV. `drain off` removes it
once the input is back. Only a cut made by the script itself is ever undone
(it keeps a marker in `/etc/glbattlimit.hiz`, written once per cut, so this also
holds after a reboot); a cut by the stock firmware, e.g. when the battery is
full, is left alone.

It drains once per plug-in: after the input has been reconnected at the limit
(or because of temperature) it is not cut again until the charger has been
unplugged and replugged. If the cut does not take effect it is not retried
either. `drain on` refuses to enable unless `hiz_mode` and `vbus_adc` are
readable.

**Do not use drain mode on a power bank.** With the input cut the router draws
about 0 mA from it, and many power banks switch off then.

It is opt-in because it deliberately runs the router on its battery while a
charger is connected, and a power cut during that time finds a lower battery
than without it.

## The two percentage scales

Every value this script reads and prints comes from the **CW2217 fuel gauge**
(`/sys/class/power_supply/cw221X-bat/capacity`). The GL.iNet web GUI and the
touchscreen show a **different and consistently higher** number.

The relationship is not a fixed offset — it is linear with a slope of about
1.39, which is why the apparent gap grows with the state of charge. Four
measured pairs:

| gauge | GUI measured | linear fit | deviation |
|---|---|---|---|
| 62 | 67 | 67.0 | 0.0 |
| 65 | 71 | 71.2 | +0.2 |
| 71 | 80 | 79.5 | −0.5 |
| 78 | 89 | 89.2 | +0.2 |

```
GUI = 1.3867 * gauge - 18.93
```

Extrapolated, GUI 100 % corresponds to gauge ~86 and GUI 0 % to gauge ~14 — the
GUI stretches the usable window onto a 0–100 range. That is consistent with the
`v42_cap` symbol inside `quec_battery`: a capacity referenced to a 4.2 V full
charge on a cell that actually charges to 4.4 V, with the lower end near
`min_shutdown_mv` (3400 mV).

The script implements this conversion, so you can work in either scale:

```sh
glbattlimit on 71          # 71 % gauge  (~80 % GUI)
glbattlimit on 80 gui      # 80 % GUI    -> converted to 71 % gauge
```

| GUI target | `glbattlimit on` (gauge) |
|---|---|
| 70 % | 64 |
| 75 % | 68 |
| **80 %** | **71** |
| 85 % | 75 |
| 90 % | 79 |

One gauge point is worth about 1.4 GUI points, so not every GUI value can be
hit exactly. Round trips are stable up to roughly 85 %; above that they can
land one point high (GUI 90 → gauge 79 → GUI 91). `status` always prints both
numbers, so the value that actually applies is never in doubt.

### Wanted: data points near the edges

The formula is validated only between gauge 62 and 78. Outside that band it is
an extrapolation, and fuel gauges are typically non-linear near the ends — the
line may bend below ~40 % and above ~85 %. It may also differ between units and
with cell age.

If you use this script, please help: read the number shown by the GUI or
touchscreen, run `glbattlimit status` at the same moment, and report both.
Pairs around **40–50 %** and **82–95 %** are the most useful.

Open an [issue](https://github.com/manatactical/m7-manager/issues) with:

```
GUI: 80    gauge: 71    charger plugged: yes    firmware: 4.8.5
```

## Update

**Disable the limit first.** A running watcher is an executing shell script,
and `ash` reads scripts incrementally rather than loading them into memory —
replacing the file underneath a running instance leads to undefined behaviour.

```sh
glbattlimit off
```

Fetch and check the new version:

```sh
TAG=v1.3.1  # a release tag, never "main"
cd /tmp && wget -O glbattlimit.new https://raw.githubusercontent.com/manatactical/m7-manager/$TAG/router/glbattlimit
echo "568359b7e29855b20df338232bb9dc429ebf62b41dd0aaeb5d175ce27a719026  glbattlimit.new" | sha256sum -c - && sh -n glbattlimit.new && chmod +x glbattlimit.new && mv glbattlimit.new /usr/bin/glbattlimit && glbattlimit status
```

Re-enable with your limit:

```sh
glbattlimit on 80 gui
```

`off` restores the factory CV value before the file is replaced, so an
interrupted update cannot leave charging blocked. Should that ever happen
anyway, run `pkill -f 'glbattlimit _watch'` (the watcher survives unplugging
and would re-apply the limit), then unplug and replug the charger once to
restore the factory state.

> GitHub's raw CDN caches for a few minutes. Right after a release,
> `wget -qO- <raw-url> | wc -c` may still return the previous size.

## Uninstall

```sh
glbattlimit uninstall
```

`uninstall` runs `off` first (stops the watcher, reconnects a cut input, releases
the gate, turns drain off and removes the cron failsafe). If `off` fails,
because the input could not be reconnected or the charger gate could not be
released, it says why, exits 1 and removes nothing; the limit stays on and its
watcher keeps trying. If the crontab, `/etc/sysupgrade.conf` or
`authorized_keys` cannot be rewritten (full flash), that file is left as it was
and the script stays, so you can run `uninstall` again. Otherwise it removes the
init script, `/etc/glbattlimit.*`, `/tmp/glbattlimit.*`, its lines in
`/etc/sysupgrade.conf`, the Mac app's key (the `authorized_keys` line ending in
` m7-manager`), `/usr/bin/glbattlimit-ssh` and finally `/usr/bin/glbattlimit`,
and prints `uninstalled`. No UCI section is ever created.

Older versions without `uninstall`: chain the steps with `&&` so nothing is
removed if `off` fails:

```sh
glbattlimit drain off && glbattlimit off && rm -f /usr/bin/glbattlimit /tmp/glbattlimit.pid /tmp/glbattlimit.limit && echo "glbattlimit removed"
```

If the file was deleted while a limit is still active, also run
`pkill -f 'glbattlimit _watch'; rm -f /etc/glbattlimit.conf;
/etc/init.d/glbattlimit disable; rm -f /etc/init.d/glbattlimit`, then unplug
and replug the charger once. Unplugging alone is not enough: the watcher keeps
running and re-applies the limit on the next plug-in.

For the Mac app's key and wrapper on those older versions:

```sh
sed -i '/ m7-manager$/d' /etc/dropbear/authorized_keys && rm -f /usr/bin/glbattlimit-ssh
```

To remove the app from the Mac, see [../README.md](../README.md#uninstall).

## Prefer a GUI?

[**MudiModem**](https://github.com/kevinherzig/MudiModem) by Kevin Herzig
integrates this charge limit into a full web panel for the GL.iNet Admin UI —
a toggle with the gauge/GUI conversion shown inline, a persistent "armed" state
that re-applies the limit automatically when the charger reconnects, and (as of
their battery tab) a history chart of state of charge, voltage, current and
temperature. If you want a graphical front-end rather than the CLI, install that.

This repo remains the standalone, dependency-free script for anyone who wants
just the charge limit without the wider modem toolkit.

## Why

The Mudi 7 has an integrated battery, and in stationary use it sits at 100 %
around the clock. Until now the only mitigation was to physically remove the
battery — which also removes the UPS behaviour, and means opening the cover
repeatedly for anyone who alternates between stationary and travel use.

A previously published workaround caps `constant_charge_voltage` on the
SGM41542S buck charger from a hotplug script. That works for QC, fixed-PDO and
BC1.2 charging, but **not for USB-PD PPS** — which is what the stock Mudi 7
charger negotiates. This script covers the PPS case.

## How it works

The Mudi 7 charges through a two-stage architecture:

| Chip | Role | sysfs |
|---|---|---|
| **SGM41600** | switched-capacitor charger, 2:1 divider, fed directly from the PPS source | `/sys/class/power_supply/sgm41600-standalone/device/sgm41600/` |
| **SGM41542S** | buck charger with NVDC power path; supplies the system, charges on non-PPS sources | `/sys/class/power_supply/charger/device/sgm41542s/` |
| **CW2217** | fuel gauge | `/sys/class/power_supply/cw221X-bat/` |
| **AW35615** | USB-C / PD 3.0 controller (two ports) | `/sys/bus/i2c/drivers/aw35615/*/AW35615-*/` |

Under PPS the switched-capacitor charger does the work, which bypasses the
buck's CV setting entirely. Measured: `VBUS 8792 mV / VBAT 4288 mV = 2.05`, and
`ibus 1536 mA` against `ibat 2586 mA` — the classic 2:1 signature.

When the limit is reached the script therefore does two things:

1. `charge_en = 0` on the **SGM41600** turns the charge pump off. The vendor
   daemon `quec_battery` then re-enables the buck, exactly as the SGM41600
   datasheet requires: *"the host must disable the main charger before enabling
   the SGM41600"*.
2. `vreg` on the **SGM41542S** is set below the current cell voltage, so the
   buck does not charge either.

The result is **0 mA into the cell** while the router keeps running from the
adapter:

```
18:56:26 vnow=4008000 inow=0 cap=68
18:56:31 vnow=4008000 inow=0 cap=68
18:56:36 vnow=4008000 inow=0 cap=68
...held for 60 s, no drift
```

The gate lowers `vreg`, but a wrong write could raise it: the SGM41542S accepts
3.5 to 4.77 V and its own over-voltage protection trips only at 104 % of `vreg`,
so nothing else guards a 4.4 V cell. Every `vreg` write is therefore refused
outside 3.5 to 4.4 V and while the current value does not look like µV, and it
is read back (a reading above 4.4 V writes the floor and stops gating). With any
doubt the script writes nothing and the charger keeps the vendor's settings; the
failure mode is a limit that does not hold, not an overcharge. Draining adds
its own risks (a cut input on a battery that runs low), see
[Drain mode](#drain-mode-opt-in).

## Notes and caveats

- The cell is a **4.4 V high-voltage cell** (`vreg` factory default 4400000,
  `bat_ovp_uv` 4400000). Voltage-to-SoC rules of thumb for 4.2 V cells do not
  apply to it.
- `quec_battery` rewrites the charger registers on every plug **uevent**, not
  periodically. The watcher re-applies the gate every 15 s, which covers that.
- The armed limit lives in `/etc/glbattlimit.conf` and is resumed at boot by
  `/etc/init.d/glbattlimit`. A firmware update replaces `/usr/bin`; reinstall
  the script and run `on` again afterwards.
- `set_cap` / `gl_otg.typec1.threshold` is **not** a charge limit. It is the GUI
  setting for the minimum SoC at which USB power output is cut, and changing it
  has no effect on charging.
- `pd_full_mv` in `/etc/config/qlbattery` has no effect under PPS. Tested: set
  to 4000, the cell still charged to 4.29 V at full current.

## Disclaimer

Unofficial, not affiliated with GL.iNet.

The script only ever lowers the charge voltage and disables charging — it never
raises any limit, and `vreg` stays far below the cell's own over-voltage
threshold. Even so: it writes to charger registers that the vendor daemon also
manages, and GL.iNet's warranty terms exclude devices where *"the software has
been manipulated"*. Their warranty covers hardware rather than software
elements, and third-party plug-ins are explicitly outside their support scope.
This is a third-party tool. The author is not responsible for any damage to
the device, its battery or anything else, for data loss, or for a lost warranty.
You use it entirely at your own risk.

## Credits

Concurrency hardening (file lock, robust watcher teardown, owner-scoped state
cleanup) contributed by [@jayck88](https://github.com/jayck88) via the
[MudiModem](https://github.com/kevinherzig/MudiModem) project. Thanks!

## License

MIT, see [../LICENSE](../LICENSE).
