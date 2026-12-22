# Improvement plan: M7 Manager and glbattlimit

Audit date: 2026-12-21, at commit `87dd718`. No application code was changed.

**Short version.** The two problems to fix first are both in the router script's removal path:

1. If a temporary file cannot be written, `uninstall` empties `/etc/dropbear/authorized_keys` and still reports success.
2. If the charger gate cannot be released, `off` and `uninstall` report "normal charging" while charging stays blocked, and nothing is left running to retry.

Both were reproduced. The performance work is worthwhile but modest. The largest measured wins are replacing `cat` launches in the router watcher with a shell builtin, and cutting about 3.3 MB of symbols from the shipped app. The biggest waste in the app is polling at full speed while nobody is looking.

---

## 1. Scope, method and stack

### Scope

Every tracked text file was read: the app source, the router script and its SSH wrapper, all 16 offline tests, the device runner, CI, build and release scripts (five of them are git-ignored but present on this Mac), the docs and the firmware probe.

### Detected stack

| Part | Technology |
|---|---|
| Mac app | One file, `Sources/M7Manager/main.swift` (2314 lines). SwiftUI and AppKit, Combine, Network, CryptoKit, Keychain. macOS 15+, Swift tools 5.9, no sandbox |
| Dependency | Sparkle only: `from: 2.6.0` in `Package.swift:7`, resolved to 2.11.0 |
| App to router | `/usr/bin/ssh` with a restricted key, plus GL.iNet JSON-RPC over plain HTTP (`main.swift:279`) |
| Router | POSIX shell for BusyBox ash: `router/glbattlimit` (1011 lines), forced-command wrapper `router/glbattlimit-ssh` (15 lines), cron failsafe |
| Tests | Shell tests on a fake sysfs, an on-device runner, the app's `--selftest` |
| CI | GitHub Actions: Ubuntu (dash and BusyBox) and macOS (`swift build` and self-test) |

### Checks that were run

All on this Mac, with scripts and build output kept outside the repository.

| Check | Result |
|---|---|
| `sh router/tests/run.sh dash` | 16 tests passed, 5.41 s |
| Same 16 tests, six at a time (`xargs -P 6`) | 16 passed, 3.59 s |
| `swift build -c release` | succeeded, 18.5 s |
| `M7Manager --selftest` | 63 checks passed, 0 failed |
| Reproductions of findings 1, 2 and 9 in a fake root | reproduced |
| Benchmark compiled from the app's own source | see section 3 |
| `gh run list -R manatactical/m7-manager` | latest run (tag v1.3.1) passed; the four before it failed or were cancelled |

### Not checked

- Nothing was run on a real router, so router-side costs are counts of process launches, not CPU or battery figures.
- The app's window was not opened. UI findings come from the code.
- BusyBox and ShellCheck are not installed on this Mac. BusyBox is covered by CI.

---

## 2. Findings

Paths: `main.swift` means `Sources/M7Manager/main.swift`.

### 2.1 Confirmed by reproduction or measurement

#### 1. `uninstall` can wipe the router's SSH keys — high (data loss)

- **Where:** `strip_lines`, `router/glbattlimit:599-605`, called at `:977-978`.
- **Cause:** it runs `grep -v … > "$f.new"` and then `cat "$f.new" > "$f"` without checking that the first step worked. The second step truncates the target regardless.
- **Evidence:** with the temporary file made unwritable, `uninstall` left `/etc/dropbear/authorized_keys` and `/etc/sysupgrade.conf` at 0 bytes, printed `uninstalled` and exited 0. An unrelated key was lost.
- **Realistic trigger:** a full flash overlay. That exact condition was not simulated.
- **Impact:** every key login to the router is lost, and files the owner chose to keep across firmware upgrades are no longer listed. Password login should be unaffected (not tested).
- **Same weakness:** `cron_install` (`:593-594`) and `cron_remove` (`:627-628`) replace root's crontab without checking the write. Found by reading, not reproduced.

#### 2. `off` and `uninstall` report success while charging stays blocked — high

- **Where:** `router/glbattlimit:842`. `gate_off` returns early at `:206` when the voltage register write is refused, before it re-enables the charger at `:210-212`.
- **Evidence:** with the register reading `3900` (looks like mV, so the guard refuses it), `off` printed the warning, then `Charge limit off - normal charging.`, and exited 0. The buck charger's `charge_en` was still 0 and the saved limit was gone. `uninstall` then also deleted the script.
- **Impact:** the router does not charge, the user is told it does, and no watcher or script remains to fix it. Unplugging or rebooting may recover it; not verified.
- **Likelihood:** low. It needs a firmware or driver that reports the register differently. The guard exists for exactly that case.
- **Docs disagree:** `router/README.md:328-331` promises that a failing `off` exits 1 and removes nothing. It also lists battery temperature as a reason to fail, but `off` deliberately skips that check (`router/glbattlimit:196-200`).

#### 3. The app hides that warning — medium

- **Where:** `Router.run`, `main.swift:873-894`. If the reply contains a `Limit` line, the error is cleared and any `WARNING:` line is dropped.
- **Evidence:** feeding the output of finding 2 to the app's parser gives "limit off" with no error. `docs/TESTING.md:137` expects router warnings to be visible.
- `removeFromRouter` (`:897-910`) also ignores warnings, as long as the reply contains `uninstalled`.

#### 4. Duplicate row identity for data usage — medium

- **Where:** `ForEach(router.data, id: \.slot)`, `main.swift:1841`. `parseTraffic` (`:406-416`) returns one row per slot **and** type.
- **Evidence:** two types on slot 2 gave ids `[2, 2]` and the texts "SIM 2: 5 GB of 10 GB" and "SIM 2: 7 GB used".
- **Impact:** SwiftUI does not define the result for duplicate ids, so a row can be wrong or missing, and the two labels look the same.

#### 5. Seasonal data limits show no reset text — low

- `main.swift:394` lists `season` as a period, but `dataText` (`:433`) has no entry for it. Confirmed: the text ends after the limit.

#### 6. Each poll announces seven changes even when nothing changed — low CPU, easy fix

- **Where:** `refreshAPI`, `main.swift:814-823`. Each announcement redraws the menu bar image through `updateLabel` (`:2187`, `:2268-2269`).
- **Evidence:** 7 `objectWillChange` events for one poll with identical values. Building and drawing the image takes about 0.35 ms.
- **Impact:** roughly 2.5 ms of drawing per poll (calculated), so about 0.05 % of one core. SwiftUI's own update cost was not measured.

#### 7. The router watcher starts far more processes than it needs — medium

- **Where:** `pwait` (`router/glbattlimit:671-678`) calls `plugged` (`:433-441`) every second, which runs `cat` (`:127`).
- **Evidence:** one 15 s wait starts 15 `cat` and 15 `sleep` processes when plugged in, and 45 `cat` and 15 `sleep` while draining. That is about 172,800 launches a day when plugged in (calculated).
- **Cost on this Mac:** 2000 one-line reads took 6.3–6.7 s with `$(cat file)` and 0.03–0.04 s with the `read` builtin.

#### 8. Child process output is read only after the process exits — low today

- **Where:** `runSSH` (`main.swift:689-692`) and `SpeedTest.run` (`:1104-1108`).
- **Evidence:** the same pattern finished with 60,000 bytes of output and hung with 200,000.
- **Impact:** `status` output is under 1 KB, so SSH is safe now. The speed test has no timeout, so a large or stuck `networkQuality` run would wait until the user cancels.

#### 9. Two waiting commands can both get the lock — low

- **Where:** `acquire_lock`, `router/glbattlimit:263-266`. A slow waiter can delete the lock that a faster waiter has just taken over from a dead owner.
- **Evidence:** forced interleaving made both processes hold the lock. It needs a killed owner and two waiters at the same moment.

#### 10. The shipped app carries unneeded bytes — low

- The universal executable is 6,526,416 bytes, and 3,186,840 after `strip -x`. `build-common.sh:40` copies it unstripped.
- Sparkle's XPC services take 408 KB. Sparkle documents their removal as optional for apps that are not sandboxed ([Sparkle: sandboxing](https://sparkle-project.org/documentation/sandboxing/)).
- The DMG is 2,423,287 bytes. The saving after compression was not measured.

### 2.2 Confirmed by reading the code

#### 11. "Remove from router" does not forget the password — medium (privacy)

- The confirmation (`main.swift:1511`) says "this Mac forgets it". The code (`:906`) deletes the SSH key files only.
- The router's root password stays in the Keychain (`m7-router`), and the API client keeps its session, so polling continues.

#### 12. Polling never slows down — medium (energy)

- `main.swift:783-798` polls every 5 s for as long as the app runs, whether the panel is open or not. That is two requests per poll, or 34,560 a day (calculated).

#### 13. When the router is unreachable, each poll starts one SSH process per API call — medium

- `GL.call` (`main.swift:325-344`) verifies the router over SSH before every login, with no backoff for that failure. The comment at `:331` shows this is deliberate, so a returning router is found quickly.
- The waste is the repeat inside one poll: the status call repeats the check that the signal call has just failed. Each attempt can take 5 s (`ConnectTimeout=5`).

#### 14. The app quits itself after two minutes without the router — medium (usability)

- `main.swift:790-793`. This was added on purpose in commit `e6ef1fa`.
- For someone who starts the app at login away from the router, the icon vanishes and does not return. `README.md` does not mention it.

#### 15. One failed poll blanks the menu bar — medium (usability)

- `main.swift:817-823` clears the signal, battery and temperatures on the first error, so one lost request makes values disappear and come back.

#### 16. Script fixes may not reach routers — medium (latent)

- `scriptOutdated` (`main.swift:868-871`) compares only `GLBL_VERSION`. The rule at `router/glbattlimit:55-56` says to raise it only for wrapper or command changes, so a pure safety fix such as findings 1 and 2 would not trigger an update.
- The check is `!=`, so an older app also offers to "update" a newer script, which is a downgrade.
- No released version is affected: v1.3 and v1.3.1 ship the same script.

#### 17. Accessibility gaps — medium

- The menu bar item has no VoiceOver label: symbols are created without a description (`main.swift:2029-2030`) and the button gets none (`:2269`).
- The connection dot (`:1681-1683`) uses colour only.
- Animations ignore Reduce Motion (`:1147-1168`, `:2272`).
- The extra details open only with a double-click (`:1706`), with no button or keyboard route.

#### 18. Setup form friction — low

- Return does nothing in the password field (`main.swift:1223`, `:1244-1253`).
- After an app update, the form asks for the password (`:1217`), although an empty field already uses the saved one (`:987`).

#### 19. Controls lock while the panel loads — low

- Opening the panel starts a `status` call (`main.swift:2209`), and the limit buttons are disabled until it returns (`:1830`). Commands sent while busy are dropped silently (`:874`).

#### 20. Build, CI and documentation — low

- The scripts that assemble, sign and release the app are git-ignored (`.gitignore:5-9`), so they exist only on this Mac. Losing the disk loses the release process.
- `README.md:147-153` says to build with `swift build`, but that build has no bundled router scripts, so setup fails (`main.swift:1009`).
- `.github/workflows/test.yml` has no job timeout, no `permissions` block and no ShellCheck.
- `docs/TESTING.md:21` says CI has never run; it has. `README.md:67` and `:126-145` do not mention "Remove from router…". `README.md:111` omits `full off` and `uninstall` from the key's allowed commands.

### 2.3 Hypotheses, not verified

| Hypothesis | How to settle it |
|---|---|
| The gate rewrites the voltage register on most polls, because its target follows a jittering battery voltage (`router/glbattlimit:167-176`) | Log register writes on the router for one hour while gated |
| Reusing one SSH connection would make buttons respond faster | Time 10 `status` calls to the real router before considering it |
| A network change between the router check and the login could send the password hash to another host (`main.swift:332-335`) | Unit test with a fake client that changes network between the two steps |
| The global mouse monitor (`main.swift:2196-2201`) costs measurable energy while the panel is closed | Compare wakeups in Instruments with and without it |

### 2.4 Open questions

1. Does the GL.iNet API accept HTTPS with a certificate that could be pinned during setup? Login currently uses plain HTTP on the local network. The password itself is not sent, but a hash derived from it and the session id are.
2. Is quitting after two minutes still wanted, or is an "offline" icon better?
3. Does BusyBox on firmware 4.10.4 include `flock`? If so, it is the cleaner fix for finding 9.

---

## 3. Performance technology improvements

No new dependency is recommended. The current stack already contains what is needed. Impact figures marked *estimate* are not measurements.

### 3.1 Shell `read` builtin instead of `cat` (router)

- **Why it fits:** the watched files hold one short line, and `read` is part of POSIX shell, so BusyBox ash has it.
- **Change:** in `router/glbattlimit`, add one helper and use it in `plugged` (`:434`, `:437-438`), `vreg_now` (`:132`), `hiz_state` (`:392`) and `cap_num` (`:426`):

  ```sh
  # rd FILE: first line into $rv, empty when unreadable. No fork: this runs every second.
  rd() { rv=""; { read -r rv < "$1"; } 2>/dev/null || :; }

  plugged() {
      rd "$CHG/online"; [ "$rv" = "1" ] && return 0
      [ -e "$HIZF" ] || [ -e "$HIZP" ] || return 1
      rd "$BUCK/otg_pin"; [ "$rv" = "1" ] && return 1
      rd "$BUCK/vbus_adc"
      case "$rv" in ''|*[!0-9]*) return 1 ;; esac
      [ "$rv" -ge "$HIZ_VBUS_MIN" ]
  }
  ```

  Start with `plugged`: it accounts for nearly all launches. Leave `uptime_s` (`:385`) alone, because the tests replace `cut` to fake the clock (`router/tests/lib.sh:33-39`).
- **Expected impact:** launches in a 15 s wait fall from 30 to 15 when plugged in and from 60 to 15 while draining (from the measured counts). The battery effect on the router is unknown.
- **Effort:** small. **Risk:** low to medium, because this is the unplug detection. A missing file must still count as "not plugged in".
- **Measure:** count launches with a stub `cat` in the test harness, then compare the watcher's `utime+stime` in `/proc/<pid>/stat`, including child time, over one hour on the router.

### 3.2 Adaptive polling with `Task.sleep(for:tolerance:)` (app)

- **Why it fits:** it is standard Swift concurrency on macOS 13+, and the tolerance lets macOS group wakeups.
- **Change:** in `main.swift:796`, replace the fixed sleep:

  ```swift
  let visible = panelVisible
  try? await Task.sleep(for: .seconds(visible ? 5 : 30), tolerance: .seconds(visible ? 1 : 5))
  ```

  Opening the panel must also refresh at once: call `refreshAPI()` next to `run(["status"])` in `togglePanel` (`:2209`). Update `README.md:119`.
- **Expected impact:** up to 83 % fewer requests while the panel is closed (calculated: 30 s instead of 5 s). Network volume is small either way; the gain is fewer wakeups on both devices.
- **Trade-off:** the signal and battery in the menu bar can be up to 35 s old. If that is too slow, use 15 s.
- **Effort:** small. **Risk:** low. The offline countdown uses elapsed time, so it still works.
- **Measure:** requests per minute, and the app's idle wakeups in Activity Monitor or `powermetrics` over 10 minutes.

### 3.3 One failed router check per poll (app)

- **Change:** give the failure from `verifyRouter` (`main.swift:299-303`) its own error type. In `refreshAPI` (`:817-823`), skip `systemStatus()` when `cellInfo()` failed with it. Keep the second call for every other error, because a modem failure must not hide the battery (`README.md:119-121`).
- **Expected impact:** half the SSH processes while offline, and up to 5 s less per failed poll (from `ConnectTimeout=5`).
- **Effort:** small. **Risk:** low.
- **Measure:** count `ssh` launches in one minute with the router switched off.

### 3.4 Publish once per poll with a value type (app)

- **Why it fits:** Combine's `@Published` and `Equatable` are already used here. Moving to the Observation framework would be a larger change for the same result.
- **Change:** group the seven values from `refreshAPI` into one `Equatable` struct and assign it only when it differs. In `updateLabel` (`main.swift:2268`), skip drawing when the inputs equal the last ones drawn.
- **Expected impact:** from 7 announcements to 0 for an unchanged poll. The CPU saving is small, about 2.5 ms per poll at most (calculated).
- **Effort:** small to medium, because views read these properties by name. Computed properties keep the names. **Risk:** low.
- **Measure:** repeat the `objectWillChange` count; the target is 0 for identical values and 1 for a change.

### 3.5 `strip` and `dsymutil` in the build (app size)

- **Change:** in `build-common.sh`, after the copy at line 40 and before signing: create the dSYM with `dsymutil`, keep it beside the release, then run `strip -x` on the copied executable.
- **Expected impact:** 3.3 MB less on disk (measured on the v1.3.1 app). The download saving is unknown.
- **Effort:** small. **Risk:** crash reports need the dSYM, so archive it with each release. Stripping after signing would break the signature.
- **Measure:** executable and DMG size, then `codesign --verify --deep --strict`, the self-test and one real update.

### 3.6 Remove Sparkle's unused XPC services (app size)

- **Change:** in `build-common.sh`, after line 42, delete `Versions/B/XPCServices` and the top-level `XPCServices` link, and drop the two services from the signing list (`:14-24`).
- **Expected impact:** 408 KB less on disk (measured).
- **Effort:** small. **Risk:** medium for a small gain, because a mistake breaks updates for every user. Do it only together with a full update test from the previous version.

### 3.7 Quieter animation and event monitoring (app)

- **Change:** in `main.swift:2272`, set `chargeTimer?.tolerance = 0.2`, and start the timer only when the battery item is shown in the menu bar and Reduce Motion is off. Install the mouse monitor (`:2196`) when the panel opens and remove it when it closes, using the existing visibility publisher (`:2192`).
- **Expected impact:** *estimate:* fewer wakeups while charging and none from clicks while the panel is closed. CPU was already low, at about 0.35 ms per frame.
- **Effort:** small. **Risk:** low; check that clicking outside still closes the panel.
- **Measure:** idle wakeups while charging, before and after.

### Considered and not recommended

- **SSH connection reuse:** the safety check must open a fresh connection to prove which host it is talking to, and a shared connection adds socket and lifetime problems. Measure first.
- **Rewriting the router script in C, Lua or Go:** it would add a build chain for a script whose main cost is fixed by 3.1.
- **Speeding up the password hash:** it takes 2.8 ms and runs only at login.
- **Faster CI builds:** the macOS build takes 49 s, but the wait for a runner was about 5 minutes.

---

## 4. Prioritized recommendations

Effort: S = a few lines in one place, M = several places plus tests, L = a structural change.

### Do first: safety

| # | Change | Findings | Benefit | Trade-off or risk | Effort | Affects |
|---|---|---|---|---|---|---|
| 1 | Check the temporary file before replacing the target, in `strip_lines`, `cron_install` and `cron_remove` | 1 | No lost keys or crontab | `grep -v` returns 1 when no lines remain, which is valid; only 2 or more is an error | S | `uninstall`, `drain on`, `off`, the watcher; tests 10 and 20 |
| 2 | Make `off` fail when the gate is not released: keep the limit, restart the watcher, exit 1 | 2 | No false "normal charging", and something keeps retrying | `uninstall` refuses until the gate is released, as the README already promises | S | `off`, `uninstall`, the wrapper, the app's error text; tests 02, 03, 10 |
| 3 | Show router `WARNING:` lines in the app | 3 | The user sees real problems | Skip it for `drain on`: the app already showed that warning (`main.swift:1527`) | S | `Router.run`, `removeFromRouter` |
| 4 | Raise `GLBL_VERSION` for every script change and compare with `<` | 16 | Fixes reach routers, with no downgrades | Every script change makes users run setup once; item 7 makes that one click | S | `scriptOutdated`, `release.sh`, comment at `router/glbattlimit:55` |

Item 4 must ship with items 1 and 2. Otherwise existing users keep the old script.

### Quick wins

| # | Change | Findings | Benefit | Trade-off or risk | Effort |
|---|---|---|---|---|---|
| 5 | Delete the Keychain password and reset the API client on removal | 11 | The app does what it says | The user types the password again for a new setup | S |
| 6 | Unique row id (slot and type), distinct label, "season" text | 4, 5 | Correct data rows | The meaning of `type` must be confirmed before naming it | S |
| 7 | Return key submits setup; "Update" works with the saved password | 18 | Easier setup and updates | None known | S |
| 8 | Keep the last values for two failed polls, then clear them | 15 | No flicker | Values can be slightly old | S |
| 9 | Adaptive polling (3.2) | 12 | Less background work | Slower menu bar updates | S |
| 10 | One router check per failed poll (3.3) | 13 | Faster recovery, fewer processes | None known | S |
| 11 | VoiceOver labels, text for the dot, Reduce Motion, a details button | 17 | Usable without sight, colour or a mouse | Slightly more UI | M |
| 12 | `read` builtin in the watcher (3.1) | 7 | Half to a quarter of the launches while waiting | Touches unplug detection | S |
| 13 | Strip the executable (3.5) | 10 | 3.3 MB smaller | The dSYM must be archived | S |
| 14 | Documentation corrections, CI timeout and permissions, ShellCheck | 20 | Fewer surprises | ShellCheck needs some justified exclusions | S |

### Larger changes

| # | Change | Findings | Benefit | Trade-off or risk | Effort |
|---|---|---|---|---|---|
| 15 | Offline icon instead of quitting | 14 | The app is there when the router returns | Reverses a deliberate decision; needs the owner's call | M |
| 16 | Read pipes while the process runs, and add a speed test timeout | 8 | No possible hang | Touches every SSH call | M |
| 17 | Lock takeover that only one waiter can win | 9 | Closes the race | Depends on `flock`, or an atomic rename of the stale lock | M |
| 18 | Track the build and release scripts in git | 20 | Releases survive a lost disk | Check them for private paths and identities first | S |
| 19 | Split `main.swift` into parsers, router client and views, with a test target | none directly | The network and command logic becomes testable | A large diff with no visible benefit; do it only when those parts next change | L |

---

## 5. Phased implementation

Each phase can be released separately. For every bug, write the failing test first.

### Phase 1: router safety (items 1, 2, 4)

1. Add tests to `router/tests/`:
   - `uninstall` with an unwritable temporary file: both files are unchanged, the exit code is 1 and `uninstalled` is not printed.
   - Removing the only line in a file still works (`grep` returns 1).
   - `off` with a refused gate release: exit 1, the limit and gate marker are kept, the watcher is restarted, and there is no "normal charging" text.
   - `uninstall` in the same state: the script is still there.
2. Fix `strip_lines` so the caller can stop:

   ```sh
   strip_lines() {
       f=$1; shift
       [ -e "$f" ] || return 0
       grep -v "$@" "$f" > "$f.new"
       # 1 = no lines left, which is fine; 2 or more = the read or write failed
       [ $? -le 1 ] && [ -f "$f.new" ] || { rm -f "$f.new"; echo "ERROR: could not rewrite $f - left unchanged."; return 1; }
       cat "$f.new" > "$f" && rm -f "$f.new"
   }
   ```

   This sketch and the `rd` helper in 3.1 were run in dash and macOS `sh` and behaved as described. The sketch does not cover everything: a failed redirect also returns 1 in some shells, and the final `cat` can still fail on a full disk. The implementation should remove any old `$f.new` first and treat a failed redirect separately. Writing the new file with the original's mode and owner and then using `mv` avoids the truncation entirely. The setup code already rebuilds the key file through a checked temporary file (`main.swift:213-261`).
3. In `uninstall`, edit the two files before deleting anything, and stop on failure.
4. In `off`, follow the existing pattern for a stuck charger cut (`router/glbattlimit:835-840`).
5. Raise `GLBL_VERSION` to 3, change the comment at `:55-56`, use `<` in `scriptOutdated`, and make `release.sh` refuse a release when the script changed but the version did not.
6. Correct `router/README.md:328-331` and update the pinned hashes in the same file.

**Validate:** all offline tests in dash and BusyBox, the self-test, then `router/tests/device.sh` on the router (45–75 minutes, three reboots).

### Phase 2: app correctness and privacy (items 3, 5, 6, 7, 8)

1. Add self-test checks for a reply with a `WARNING:` line, two traffic types on one slot, and the seasonal text.
2. Make the changes. Put the warning extraction in a plain function so the self-test can reach it.
3. **Validate manually:** remove from the router, then confirm that Keychain Access has no `m7-router` item and that polling has stopped. Run setup again with Return. Run an update with an empty password field.

### Phase 3: less background work (items 9, 10, 12, plus 3.4 and 3.7)

1. Record the baselines from section 6 **before** changing anything.
2. Change the watcher and the app in separate commits, so either can be reverted alone.
3. Add a router test that fails if `cat` runs during `pwait`, and one where `online` is missing.
4. **Validate:** compare with the baselines, repeat the unplug and quick-replug checks on the device, and leave the router offline for three minutes.

Because this phase changes the router script, it needs another version increase.

### Phase 4: accessibility and offline behaviour (items 11, 15)

1. Get the owner's decision on quitting versus an offline icon. If quitting stays, document it in `README.md`.
2. **Validate:** operate the app with VoiceOver and the keyboard only, with Reduce Motion on, and start it with the router switched off.

### Phase 5: build, CI and robustness (items 13, 14, 16, 17, 18)

1. Track the build scripts, then add stripping and the archived dSYM.
2. Add `timeout-minutes`, `permissions: contents: read` and a ShellCheck step to `test.yml`.
3. Fix process output handling, with a self-test that reads 200,000 bytes from a child process.
4. Fix the lock, with a test based on the forced interleaving in finding 9.
5. **Validate:** signature check, notarization, and a real Sparkle update from v1.3.1. Consider 3.6 only once this passes.

---

## 6. Validation and benchmark plan

Run each measurement three times under the same conditions and compare medians. "To record" means there is no baseline yet; record it before Phase 3.

| Metric | Baseline | Target | How |
|---|---|---|---|
| Offline router tests | 16 pass, 5.41 s | all pass, new ones included | `sh router/tests/run.sh dash`, and BusyBox in CI |
| App self-test | 63 pass | all pass, new ones included | `M7Manager --selftest` |
| Files after a failed rewrite | 0 bytes, exit 0 | unchanged, exit 1 | new Phase 1 test |
| `off` with a refused release | exit 0, "normal charging" | exit 1, limit kept | new Phase 1 test |
| Launches per 15 s wait, plugged in | 15 `cat` + 15 `sleep` | 0 `cat` + 15 `sleep` | stub commands in the harness |
| Launches per 15 s wait, draining | 45 `cat` + 15 `sleep` | 0 `cat` + 15 `sleep` | same |
| Watcher CPU time on the router | to record | lower than baseline | `/proc/<pid>/stat` over one hour |
| Unplug detection on the router | to record | no slower | watcher log timestamps |
| Change events per identical poll | 7 | 0 | `objectWillChange` count |
| API requests per minute, panel closed | 24 (calculated) | about 4 | request counter in a debug build |
| SSH processes per failed poll | 2 (from the code) | 1 | process count with the router off |
| App idle wakeups, idle and charging | to record | lower than baseline | `powermetrics` for 10 minutes |
| Button press to updated status | to record | no slower | 10 timed `status` calls |
| Executable size | 6,526,416 bytes | about 3.2 MB | `stat` on the built app |
| DMG size | 2,423,287 bytes | smaller | `stat` on the release file |

**Stop and revert** if any offline test fails, unplug detection gets slower, the device run shows a new failure, or an update from v1.3.1 does not install.

Still open from the last device run (`docs/TESTING.md:10-22`), and best covered during Phases 1 and 3: unplugging while the gate is active, a quick replug, over-temperature, the drain floor, and a real firmware upgrade.
