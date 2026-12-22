# M7 Manager

A macOS menu bar app for the **GL.iNet Mudi 7 (GL-E5800)**. It sets a charge
limit so the battery stops charging at a level you choose (70-90 %) while the
router keeps running from USB-C power. No more pulling the battery out for
stationary 24/7 use, and the UPS behaviour during a power blip stays intact.

It also shows the network type, signal bars and battery level in the menu bar.

No Terminal, no Xcode, no command-line tools needed.

<p align="center"><img src="docs/screenshot.jpg" width="100%" alt="M7 Manager popover: battery 71 %, held at a 70 % charge limit, 5G signal, battery and CPU temperatures, charge limit buttons and data usage"></p>

> No Mac? The charge limit also works without the app. See
> [router/README.md](router/README.md) for the script, the command line and
> SSH install.

Tested on firmware **4.8.5** and **4.10.4**.

> [!WARNING]
> **Unofficial third-party app**, not affiliated with GL.iNet. It changes how
> the Mudi 7 charges its battery. The author is not responsible for any damage
> to the device, its battery or anything else, or for a lost warranty. **You use
> it at your own risk.** See [Disclaimer](#disclaimer).

---

## Tutorial

You need a Mac with macOS 15 (Sequoia) or newer, and a Mudi 7 (GL-E5800) on firmware
4.8.x or 4.10.x.

1. Download
   [**M7Manager.dmg**](https://github.com/manatactical/m7-manager/releases/latest/download/M7Manager.dmg),
   open it and drag **M7 Manager** into **Applications**. Open the app. An
   icon appears in the menu bar (there is no Dock icon).
2. Connect the Mac to the Mudi 7 (Wi-Fi or LAN). Click the menu bar icon, keep
   the router address (`192.168.8.1` unless you changed it), type your router
   admin password (the one for the GL.iNet Admin Panel) and click **Set up**.
   The app installs the charge limit on the router by itself.
3. Pick a limit (70-90 %). Done. It stays on through reboots and when you
   unplug the charger. **Release limit** charges normally again. **Full
   charge** charges to 100 % once, then the limit comes back.

After a router firmware update, open the settings (cogwheel) -> **Router**
-> **Run setup again...** and click **Set up**.

The percentages in the app are the ones the router's own screen and Admin
Panel show (the "GUI" scale). The charge-limit script converts them for you.

## Settings

The cogwheel opens the settings window, with six tabs:

- **General**: launch at login, and update checks (automatic, or **Check for
  Updates...**; new versions come from GitHub releases).
- **Popover**: show or hide each section (status, charge limit controls, data
  usage, live speed, top devices, temperatures) and switch to detailed info.
- **Menu Bar**: a mockup of the menu bar. Drag items (network type badge,
  signal bars, battery icon, battery %, data limit warning, battery and CPU
  temperature) into it, reorder
  them, or drag them out to remove them (right-click works too). The battery
  icon can show always or only below 35 %. With nothing to show, the app logo
  appears. By default: badge, signal bars and the warning, plus a battery glyph
  below 35 %.
- **Speed Test**: run a speed test from the Mac.
- **Router**: the router address, **Run setup again...**,
  the opt-in **Drain to the limit when plugged in** switch and **Remove from router...**.
- **About**: version and links.

## Data usage, speed and speed test

Below the charge limit the popover shows:

- **Data**: the SIM's usage from the router's data limit, e.g. "12.3 GB of
  50 GB, resets monthly on the 1st". Set the limit in the GL.iNet Admin Panel
  under Internet -> data limit; without one, the total used is shown.
- **Speed**: live download and upload of all devices on the router.
- **Top devices**: the three devices that used the most data.
- **Menu bar warning**: an orange alert icon from 80 % of the data limit, red at
  100 %.

The data section, live speed, top devices and the warning can be turned off in
the settings.

**Speed test** (Settings -> Speed Test): runs macOS's `networkQuality` on the
Mac, so it measures the Mac's Wi-Fi plus the 5G link. It uses data (a 5G test
can use several hundred MB) and can be cancelled.

## How it works

The app offers GUI targets of 70-90 %, "Release limit" and "Full charge". The
actual limiting is done by a small script on the router, `glbattlimit`; the
app installs it and talks to it over SSH. See [router/README.md](router/README.md)
for how the script works.

Draining is opt-in (Settings -> Router). Above the limit, the script cuts the
charger input so the router runs on its battery down to the limit, then holds
it there as usual. The script reconnects the input when it stops, at boot and
from a once-a-minute check, so a crash can't leave the router unpowered.

### What setup does

Over one password SSH session, **Set up** copies the bundled `glbattlimit` to
`/usr/bin`, installs `/usr/bin/glbattlimit-ssh`, and adds a key to
`/etc/dropbear/authorized_keys` that is restricted with:

```
command="/usr/bin/glbattlimit-ssh",no-port-forwarding,no-agent-forwarding,no-X11-forwarding,no-pty
```

That key can only run `status`, `off`, `full`, `full off`, `drain on|off`, `on 50-100 gui` and
`uninstall`. It gives no shell and no tunnels. The key lives in
`~/Library/Application Support/M7Manager/`. If a limit is armed when the
script is updated, setup restarts it with the new script.

The admin password is stored in the macOS Keychain (item `m7-router`). The
app uses it for setup and for GL.iNet's JSON-RPC API: signal
(`modem.get_cell_info`, tested on the Quectel RG650V) and battery
(`system.get_status` -> `system.mcu.charge_percent`), polled every 5 s
while the popover is open and every 30 s otherwise. A modem
failure never affects the battery status. When the router cannot be reached,
the menu bar shows a crossed-out Wi-Fi icon until it is back. This password is full admin access to
the router, so it is only kept in the Keychain. Before each login to the web
API, the app checks over SSH (with the pinned host key) that the host really is
your router, so the password hash is never sent to another device that happens
to answer on `192.168.8.1`.

## Uninstall

1. In the app, open Settings -> Router and click **Remove from router...**. This
   releases the limit, removes the script, its settings and the app's key from
   the router, and deletes the key and the saved router password from the Mac.
2. Quit the app and delete it from Applications.
3. Delete what is left of `~/Library/Application Support/M7Manager`.

Without the app, run `glbattlimit uninstall` on the router (see
[router/README.md](router/README.md#uninstall)) and delete the saved password
with `security delete-generic-password -s m7-router -a root`.

## Build from source

`./run.sh` builds the app and starts it (macOS 15, Xcode command line tools).
Plain `swift build` is enough to compile and to run the self-test
(`.build/debug/M7Manager --selftest`), but setup needs the packaged app: it
installs `router/glbattlimit` and `router/glbattlimit-ssh` from
`Contents/Resources`. Signed, notarized builds come from the
[releases](https://github.com/manatactical/m7-manager/releases).

## Prefer a web GUI?

[**MudiModem**](https://github.com/kevinherzig/MudiModem) by Kevin Herzig
integrates this charge limit into a full web panel for the GL.iNet Admin UI.
See [router/README.md](router/README.md#prefer-a-gui) for details.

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

Fork of [ChiliApple/mudi7-battery-limit](https://github.com/ChiliApple/mudi7-battery-limit),
which created the charge-limit script.

Concurrency hardening (file lock, robust watcher teardown, owner-scoped state
cleanup) contributed by [@jayck88](https://github.com/jayck88) via the
[MudiModem](https://github.com/kevinherzig/MudiModem) project. Thanks!

## License

MIT, see [LICENSE](LICENSE).
