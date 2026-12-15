# Mudi 7 Manager

A macOS menu bar app for the **GL.iNet Mudi 7 (GL-E5800)**. It sets a charge
limit so the battery stops charging at a level you choose (70-90 %) while the
router keeps running from USB-C power. No more pulling the battery out for
stationary 24/7 use, and the UPS behaviour during a power blip stays intact.

It also shows the network type, signal bars and battery level in the menu bar.

No Terminal, no Xcode, no command-line tools needed.

> No Mac? The charge limit also works without the app. See
> [router/README.md](router/README.md) for the script, the command line and
> SSH install.

Tested on firmware **4.8.5**.

---

## Tutorial

You need a Mac with macOS 13 or newer, and a Mudi 7 (GL-E5800) on firmware
4.8.x.

1. Download
   [**Mudi7Manager.dmg**](https://github.com/manatactical/mudi7-battery-limit/releases/latest/download/Mudi7Manager.dmg),
   open it and drag **Mudi 7 Manager** into **Applications**. Open the app. An
   icon appears in the menu bar (there is no Dock icon).
2. Connect the Mac to the Mudi 7 (Wi-Fi or LAN). Click the menu bar icon, keep
   the router address (`192.168.8.1` unless you changed it), type your router
   admin password (the one for the GL.iNet Admin Panel) and click **Set up**.
   The app installs the charge limit on the router by itself.
3. Pick a limit (70-90 %). Done. It stays on through reboots and when you
   unplug the charger. **Release limit** charges normally again. **Full
   charge** charges to 100 % once, then the limit comes back.

After a router firmware update, open the settings (cogwheel) -> **Router
setup...** and click **Set up** again.

The percentages in the app are the ones the router's own screen and Admin
Panel show (the "GUI" scale). The charge-limit script converts them for you.

## Settings

By default the menu bar shows the network type badge and signal bars, plus an
orange battery glyph when the battery is below 35 %. The cogwheel opens the
settings: badge, bars, battery icon (never / below 35 % / always) and battery %
are configurable, and the Details toggle lives there too.

## How it works

The app offers GUI targets of 70-90 %, "Release limit" and "Full charge". The
actual limiting is done by a small script on the router, `glbattlimit`; the
app installs it and talks to it over SSH. See [router/README.md](router/README.md)
for how the script works.

### What setup does

Over one password SSH session, **Set up** copies the bundled `glbattlimit` to
`/usr/bin`, installs `/usr/bin/glbattlimit-ssh`, and adds a key to
`/etc/dropbear/authorized_keys` that is restricted with:

```
command="/usr/bin/glbattlimit-ssh",no-port-forwarding,no-agent-forwarding,no-X11-forwarding,no-pty
```

That key can only run `status`, `off`, `full` and `on 50-100 gui`. It gives no
shell and no tunnels. The key lives in
`~/Library/Application Support/Mudi7Manager/`. If a limit is armed when the
script is updated, setup releases it and arms it again.

The admin password is stored in the macOS Keychain (item `mudi-router`). The
app uses it for setup and for GL.iNet's JSON-RPC API: signal
(`modem.get_cell_info`, tested on the Quectel RG650V) and battery
(`system.get_status` -> `system.mcu.charge_percent`), polled every 5 s. A modem
failure never affects the battery status. This password is full admin access to
the router, so it is only kept in the Keychain.

## Uninstall

On the Mac, delete the app from Applications and delete
`~/Library/Application Support/Mudi7Manager`.

To also remove the app's key and wrapper from the router (over SSH):

```sh
sed -i '/ mudi7-manager$/d' /etc/dropbear/authorized_keys; rm -f /usr/bin/glbattlimit-ssh
```

To remove the charge-limit script itself from the router, see
[router/README.md](router/README.md#uninstall).

## Build from source

For developers. Needs Xcode command line tools.

```sh
./run.sh   # builds "build/Mudi 7 Manager.app" (ad-hoc signed) and launches it with logs
NOTARY_PROFILE=<profile> ./build-release.sh   # notarized DMG
```

`NOTARY_PROFILE` is the name of your `xcrun notarytool store-credentials`
profile.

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
Use at your own risk.

## Credits

Fork of [ChiliApple/mudi7-battery-limit](https://github.com/ChiliApple/mudi7-battery-limit),
which created the charge-limit script.

Concurrency hardening (file lock, robust watcher teardown, owner-scoped state
cleanup) contributed by [@jayck88](https://github.com/jayck88) via the
[MudiModem](https://github.com/kevinherzig/MudiModem) project. Thanks!

## License

MIT, see [LICENSE](LICENSE).
