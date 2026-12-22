import SwiftUI
import Combine
import Network
import CryptoKit
import Security
import os
import Sparkle
import ServiceManagement

// GUI-scale targets only; the Int is the sole value that reaches the remote shell.
let presets = [70, 75, 80, 85, 90]

/// glbattlimit's integer round trip (gui2gauge then gauge2gui): the router stores 90 GUI as gauge 79 and reports ~91.
func guiRoundTrip(_ gui: Int) -> Int {
    let gauge = (gui * 10000 + 189300 + 13867 / 2) / 13867
    return min(max((gauge * 13867 - 189300 + 5000) / 10000, 0), 100)
}

struct Status: Equatable {
    var limit: String?      // raw text after "Limit :", e.g. "active (71 % gauge / ~80 % GUI, PID 1)"
    var gauge: Int?
    var gui: Int?
    var currentMA: Int?
    var online: Bool?
    var drain: String?      // raw text after "Drain :"; nil on a router script from before the drain switch
    var version: Int?       // router script's "Version :"; nil on a script from before versioning
    /// One-off full charge in progress: the router appends "full charge" to the Limit line.
    var fullCharge: Bool { limit?.contains("full charge") ?? false }
    /// Armed limit on the GUI scale: "active (71 % gauge / ~80 % GUI, PID 1)" -> 80.
    var limitGUI: Int? {
        guard let l = limit, l.hasPrefix("active") else { return nil }
        let n = l.split { !$0.isNumber }.compactMap { Int($0) }
        return n.count >= 2 ? n[1] : nil
    }
    /// The router says the limit is off; an unparsed status must not look like "no limit".
    var limitOff: Bool { limit == "off" }
    /// "armed (71 % gauge) but watcher not running": a limit is saved but nothing enforces it.
    var armedNotRunning: Bool { limit?.hasPrefix("armed") ?? false }
    /// The drain switch; nil when the router script predates it.
    var drainOn: Bool? { drain.map { $0.hasPrefix("on") } }
    /// Above the limit the charger input is cut and the router runs on its battery.
    var draining: Bool { drain?.contains("draining") ?? false }
}

/// Swift's Int(Double) traps on NaN, infinity and huge values, which router JSON strings like "nan" or "1e300" can produce.
func finiteInt(_ d: Double) -> Int? { d.isFinite && abs(d) < 1e12 ? Int(d) : nil }

/// A JSON number (never a boolean) rounded to Int: 71.5 -> 72, false -> nil.
func jsonInt(_ v: Any?) -> Int? {
    guard let n = v as? NSNumber, CFGetTypeID(n) != CFBooleanGetTypeID() else { return nil }
    return finiteInt(n.doubleValue.rounded())
}

/// Parses `glbattlimit status` output; anything missing or malformed stays nil.
func parseStatus(_ out: String) -> Status {
    var f: [String: String] = [:]
    for line in out.split(whereSeparator: \.isNewline) {
        guard let i = line.firstIndex(of: ":") else { continue }
        f[line[..<i].trimmingCharacters(in: .whitespaces)] =
            line[line.index(after: i)...].trimmingCharacters(in: .whitespaces)
    }
    // "65 % gauge / ~71 % GUI (estimated)" -> [65, 71]
    let cap = (f["Capacity"] ?? "").split { !$0.isNumber }.compactMap { Int($0) }
    return Status(
        limit: f["Limit"],
        gauge: cap.count >= 2 ? cap[0] : nil,
        gui: cap.count >= 2 ? cap[1] : nil,
        currentMA: f["Current"]?.split(separator: " ").first.flatMap { Int($0) },
        online: f["Charger"].flatMap { $0.hasPrefix("online=") ? $0.dropFirst(7).first.map { $0 == "1" } : nil },
        drain: f["Drain"],
        version: f["Version"].flatMap { Int($0) }
    )
}

/// The router's `WARNING:` lines without the prefix; nil when there is none.
func routerWarnings(_ out: String) -> String? {
    let w = out.split(whereSeparator: \.isNewline).filter { $0.hasPrefix("WARNING:") }.map { $0.dropFirst(8).trimmingCharacters(in: .whitespaces) }
    return w.isEmpty ? nil : w.joined(separator: "\n")
}

/// The line to show for a failed command: `uninstall` can print the success line of its `off` before its own ERROR.
func errorLine(_ text: String) -> String? {
    let lines = text.split(whereSeparator: \.isNewline)
    return (lines.first { $0.hasPrefix("ERROR") } ?? lines.first).map(String.init)
}

/// A script newer than the bundled one is left alone (no downgrade); no version means one from before versioning.
func isOutdated(_ version: Int?, bundled: Int) -> Bool { (version ?? 0) < bundled }

/// The `GLBL_VERSION=N` of a router script's text; nil when it has none.
func scriptVersion(_ text: String) -> Int? {
    text.split(whereSeparator: \.isNewline).lazy.compactMap { l -> Int? in
        guard l.hasPrefix("GLBL_VERSION=") else { return nil }
        let d = l.dropFirst(13).prefix { $0.isNumber }
        return d.isEmpty ? nil : Int(d)
    }.first
}

struct Signal: Equatable {
    var rsrp: Int?          // dBm
    var rsrq: Int?          // dB
    var network: String?    // e.g. "5G NSA · B1 + B3"
    var strength: Int?      // router's own 0–4 bars, so the icon matches the modem's display
    var type: String?       // short menu bar badge, e.g. "5G", "4G+"

    var tier: (name: String, level: Double)? {
        guard let s = strength.map({ min(max($0, 0), 4) }) else { return nil }
        return (["None", "Poor", "Fair", "Good", "Excellent"][s], Double(s) / 4)
    }
}

/// Menu bar signal glyph: bars when there is service, a slashed antenna without service, a warning when the signal can't be read.
/// `s` is nil until the first answer from the router.
func signalSymbol(_ s: Signal?, failed: Bool) -> (name: String, value: Double?) {
    if failed { return ("wifi.exclamationmark", nil) }
    guard let s else { return ("cellularbars", 0) }
    guard let t = s.tier, t.level > 0 else { return ("antenna.radiowaves.left.and.right.slash", nil) }
    return ("cellularbars", t.level)
}

/// Parses a `modem.get_cell_info` result; anything unexpected stays nil. -32768 means "no value".
func parseCellInfo(_ data: Data) -> Signal {
    guard let o = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
          let cells = o["signal"] as? [[String: Any]] else { return Signal() }
    func v(_ c: [String: Any]?, _ k: String) -> Int? { jsonInt(c?[k]).flatMap { $0 == -32768 ? nil : $0 } }
    let primary = cells.first { jsonInt($0["ca"]) == 0 }
    let names = [2: "2G", 3: "3G", 4: "4G", 41: "4G+", 5: "5G SA", 51: "5G NSA"]
    let bands = cells.compactMap { c in v(c, "band").map { ([5, 51].contains(v(c, "network_type")) ? "n" : "B") + String($0) } }
    let parts = [v(o, "network_type").flatMap { names[$0] }, bands.isEmpty ? nil : bands.joined(separator: " + ")].compactMap { $0 }
    return Signal(rsrp: v(primary, "rsrp"), rsrq: v(primary, "rsrq"), network: parts.isEmpty ? nil : parts.joined(separator: " · "),
                  strength: v(primary, "strength"),
                  type: v(o, "network_type").flatMap { [2: "2G", 3: "3G", 4: "4G", 41: "4G+", 5: "5G", 51: "5G"][$0] })
}

struct GLError: LocalizedError {
    let errorDescription: String?
    let sessionExpired: Bool   // JSON-RPC -32000 "Access denied": the sid is no longer valid
    init(_ m: String, sessionExpired: Bool = false) { errorDescription = m; self.sessionExpired = sessionExpired }
}

/// The SSH check before a login failed: the router could not be verified, so no API call can work right now.
struct RouterUnreachable: LocalizedError { let errorDescription: String? }

/// SHA-256-crypt (Drepper), the `$5$` scheme GL.iNet's login challenge uses.
func sha256crypt(_ password: String, _ salt: String, rounds: Int = 5000) -> String {
    func h(_ b: [UInt8]) -> [UInt8] { Array(SHA256.hash(data: b)) }
    func rep(_ d: [UInt8], _ n: Int) -> [UInt8] { Array(Array(repeating: d, count: n).joined()) }
    func fill(_ d: [UInt8], _ n: Int) -> [UInt8] { Array(rep(d, n / 32 + 1).prefix(n)) }
    let pw = Array(password.utf8), sl = String(salt.prefix(16)), s0 = Array(sl.utf8)
    let b = h(pw + s0 + pw)
    var a = pw + s0 + fill(b, pw.count)
    var n = pw.count
    while n > 0 { a += n & 1 == 1 ? b : pw; n >>= 1 }
    a = h(a)
    let p = fill(h(rep(pw, pw.count)), pw.count)
    let s = fill(h(rep(s0, 16 + Int(a[0]))), s0.count)
    var c = a
    for i in 0..<rounds {
        var x = i & 1 == 1 ? p : c
        if i % 3 != 0 { x += s }
        if i % 7 != 0 { x += p }
        x += i & 1 == 1 ? c : p
        c = h(x)
    }
    let b64 = Array("./0123456789ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz")
    var out = ""
    func enc(_ b2: UInt8, _ b1: UInt8, _ b0: UInt8, _ k: Int) {
        var w = Int(b2) << 16 | Int(b1) << 8 | Int(b0)
        for _ in 0..<k { out.append(b64[w & 0x3f]); w >>= 6 }
    }
    for t in [(0, 10, 20), (21, 1, 11), (12, 22, 2), (3, 13, 23), (24, 4, 14), (15, 25, 5), (6, 16, 26), (27, 7, 17), (18, 28, 8), (9, 19, 29)] {
        enc(c[t.0], c[t.1], c[t.2], 4)
    }
    enc(0, c[31], c[30], 3)
    return "$5$\(sl)$\(out)"
}

func routerPassword() throws -> String {
    let q: [CFString: Any] = [kSecClass: kSecClassGenericPassword, kSecAttrService: "m7-router",
                              kSecAttrAccount: "root", kSecReturnData: true]
    var out: CFTypeRef?
    guard SecItemCopyMatching(q as CFDictionary, &out) == errSecSuccess, let d = out as? Data else {
        throw GLError("The saved router password is missing. Open Settings → Router and run setup again.")
    }
    return String(decoding: d, as: UTF8.self)
}

/// Delete + add, so the item is owned by this app: a legacy item made by the `security` CLI would prompt on every read.
func savePassword(_ pw: String) throws {
    let data = Data(pw.utf8)
    SecItemDelete(passwordID as CFDictionary)
    var st = SecItemAdd(passwordID.merging([kSecValueData: data]) { $1 } as CFDictionary, nil)
    // The delete can fail on a legacy item this app may not remove; updating it in place still works.
    if st == errSecDuplicateItem { st = SecItemUpdate(passwordID as CFDictionary, [kSecValueData: data] as CFDictionary) }
    guard st == errSecSuccess else { throw GLError("Could not save the password to the Keychain") }
}

let passwordID: [CFString: Any] = [kSecClass: kSecClassGenericPassword, kSecAttrService: "m7-router", kSecAttrAccount: "root"]

/// True only for the chain app -> /usr/bin/ssh -> this process. The password is printed on stdout, so any other caller
/// (a same-user process setting M7_ASKPASS=1) must get nothing, and without a Keychain access.
func askpassAllowed() -> Bool {
    func path(_ pid: pid_t) -> String? {
        var b = [CChar](repeating: 0, count: 4096)
        return proc_pidpath(pid, &b, UInt32(b.count)) > 0 ? String(cString: b) : nil
    }
    func parent(_ pid: pid_t) -> pid_t? {
        var info = kinfo_proc(), size = MemoryLayout<kinfo_proc>.stride
        var mib: [Int32] = [CTL_KERN, KERN_PROC, KERN_PROC_PID, pid]
        return sysctl(&mib, 4, &info, &size, nil, 0) == 0 && size > 0 ? info.kp_eproc.e_ppid : nil
    }
    let ssh = getppid()
    guard let me = path(getpid()), path(ssh) == "/usr/bin/ssh", let app = parent(ssh) else { return false }
    return path(app) == me
}

let appDir = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0].appendingPathComponent("M7Manager")
let keyURL = appDir.appendingPathComponent("id_ed25519")
let pubURL = appDir.appendingPathComponent("id_ed25519.pub")
let knownHostsURL = appDir.appendingPathComponent("known_hosts")

/// The host ends up in an ssh argument and a URL: letters, digits, `.`, `-` only (no IPv6: the GL URL path does not support it), never a leading `-` (option injection).
func validHost(_ h: String) -> Bool {
    !h.isEmpty && !h.hasPrefix("-") && h.allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber || ".-".contains($0)) }
}

let heredocEnd = "M7_EOF"
let forcedCommand = #"command="/usr/bin/glbattlimit-ssh",no-port-forwarding,no-agent-forwarding,no-X11-forwarding,no-pty"#

/// The one shell script the setup session runs on the router (fed to `sh -s`). Pure, so the self test can check it.
func setupPayload(glbattlimit: String, wrapper: String, pubkey: String) throws -> String {
    let key = pubkey.trimmingCharacters(in: .whitespacesAndNewlines)
    // Strict shape: the key is embedded in a single-quoted shell string and in an authorized_keys line.
    guard key.range(of: #"^ssh-ed25519 [A-Za-z0-9+/]+=* m7-manager$"#, options: .regularExpression) != nil else {
        throw GLError("Malformed public key")
    }
    func body(_ s: String) throws -> String {
        if s.split(whereSeparator: \.isNewline).contains(Substring(heredocEnd)) { throw GLError("Bundled script contains the setup delimiter") }
        return s.hasSuffix("\n") ? s : s + "\n"
    }
    let main = try body(glbattlimit), ssh = try body(wrapper)
    return #"""
    set -e
    # One function, called last: a truncated transfer is a syntax error and runs nothing. Heredocs stay unindented.
    main() {
    D=/usr/bin
    K=/etc/dropbear/authorized_keys
    trap 'rm -f $D/glbattlimit.new $D/glbattlimit-ssh.new $K.new' EXIT
    cat > $D/glbattlimit.new <<'M7_EOF'
    \#(main)M7_EOF
    cat > $D/glbattlimit-ssh.new <<'M7_EOF'
    \#(ssh)M7_EOF
    sh -n $D/glbattlimit.new
    sh -n $D/glbattlimit-ssh.new
    chmod 755 $D/glbattlimit.new $D/glbattlimit-ssh.new
    a=$(cat /etc/glbattlimit.conf 2>/dev/null || true)
    case "$a" in ''|*[!0-9]*) a= ;; esac
    c=
    if ! cmp -s $D/glbattlimit.new $D/glbattlimit; then mv $D/glbattlimit.new $D/glbattlimit; c=1; fi
    # mv gives the running watcher its old inode; `on` with the saved gauge value then stops it and restarts with the new script.
    # Also re-arm an armed limit with no live watcher (the script's own check, not a recyclable PID), so a retry heals a previous setup whose `on` failed.
    # Never run `off` first: it deletes the conf, and a failed `on` would lose the limit for good.
    if [ -n "$a" ] && { [ -n "$c" ] || $D/glbattlimit status </dev/null 2>/dev/null | grep -q 'watcher not running'; }; then
        $D/glbattlimit on "$a" </dev/null
    fi
    mv $D/glbattlimit-ssh.new $D/glbattlimit-ssh
    touch $K
    chmod 600 $K
    # also drops the key of the app's former name (mudi7-manager)
    r=0; grep -v -e ' m7-manager$' -e ' mudi7-manager$' $K > $K.new || r=$?; [ "$r" -le 1 ]
    echo '\#(forcedCommand) \#(key)' >> $K.new
    chmod 600 $K.new
    mv $K.new $K
    echo M7_SETUP_OK
    }
    main

    """#
}

/// A redirect would carry the login hash to another host; the router never redirects /rpc.
final class NoRedirect: NSObject, URLSessionTaskDelegate {
    func urlSession(_ s: URLSession, task: URLSessionTask, willPerformHTTPRedirection r: HTTPURLResponse, newRequest: URLRequest,
                    completionHandler: @escaping (URLRequest?) -> Void) { completionHandler(nil) }
}
let rpcSession = URLSession(configuration: .ephemeral, delegate: NoRedirect(), delegateQueue: nil)

/// GL.iNet JSON-RPC client; the session id is cached and renewed only when the router reports it expired.
actor GL {
    let host: String
    private var sid: String?
    private var loginFailure: (error: Error, retryAt: Date, delay: TimeInterval)?   // backoff after a failed login
    init(host: String) { self.host = host }

    private func rpc(_ method: String, _ params: Any) async throws -> [String: Any] {
        var uc = URLComponents()
        uc.scheme = "http"
        uc.host = host
        uc.path = "/rpc"
        guard let url = uc.url else { throw GLError("Bad router address") }
        var req = URLRequest(url: url, timeoutInterval: 5)
        req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.httpBody = try JSONSerialization.data(withJSONObject: ["jsonrpc": "2.0", "id": 1, "method": method, "params": params])
        let (data, _) = try await rpcSession.data(for: req)
        guard let o = (try JSONSerialization.jsonObject(with: data)) as? [String: Any] else { throw GLError("Bad reply") }
        if let e = o["error"] as? [String: Any] {
            throw GLError(e["message"] as? String ?? "RPC error", sessionExpired: e["code"] as? Int == -32000)
        }
        let r = o["result"] as? [String: Any] ?? [:]
        if r["err_code"] != nil { throw GLError(r["err_msg"] as? String ?? "RPC error \(r["err_code"]!)") }
        return r
    }

    /// 192.168.8.1 is every GL.iNet router's default, so before the password-derived hash goes out, prove over the
    /// restricted SSH key (host key pinned in our known_hosts) that this host is the router that was set up.
    private func verifyRouter() async throws {
        guard FileManager.default.fileExists(atPath: keyURL.path) else { throw GLError("Router setup is not finished yet.") }
        let r = await ssh(host, ["status"])
        guard r.ok else { throw RouterUnreachable(errorDescription: "Couldn't verify this is your router (SSH check failed). \(r.out)") }
    }

    private func login() async throws -> String {
        let pw = try routerPassword()
        let ch = try await rpc("challenge", ["username": "root"])
        guard ch["alg"] as? Int == 5, let salt = ch["salt"] as? String, let nonce = ch["nonce"] as? String else {
            throw GLError("Unsupported login challenge")
        }
        let msg = Data("root:\(sha256crypt(pw, salt)):\(nonce)".utf8)
        let digest: [UInt8]
        switch ch["hash-method"] as? String ?? "md5" {
        case "sha256": digest = Array(SHA256.hash(data: msg))
        case "md5": digest = Array(Insecure.MD5.hash(data: msg))
        default: throw GLError("Unsupported hash method")
        }
        let r: [String: Any]
        do { r = try await rpc("login", ["username": "root", "hash": digest.map { String(format: "%02x", $0) }.joined()]) }
        catch is GLError { throw GLError("The router rejected the saved password. Open Settings → Router and run setup again.") }
        guard let sid = r["sid"] as? String else { throw GLError("Login failed") }
        return sid
    }

    func call(_ module: String, _ method: String, _ params: [String: Any] = [:]) async throws -> [String: Any] {
        if let s = sid {
            do { return try await rpc("call", [s, module, method, params]) }
            catch let e as GLError where e.sessionExpired { sid = nil }   // other errors (e.g. no SIM) keep the session
        }
        if let f = loginFailure, Date() < f.retryAt { throw f.error }
        // Outside the backoff: an unreachable router (ssh timeout) must be retried on the next poll, not after minutes.
        try await verifyRouter()
        let s: String
        do {
            s = try await login()
            loginFailure = nil
        } catch let error as GLError {   // only when the router answered; URLError and the like retry on the next poll
            let d = min((loginFailure?.delay ?? 2.5) * 2, 300)   // 5 s doubling to 5 min
            loginFailure = (error, Date().addingTimeInterval(d), d)
            throw error
        }
        sid = s   // keep it even if this call fails, so a failing method does not orphan sessions
        return try await rpc("call", [s, module, method, params])
    }

    func resetBackoff() { loginFailure = nil }

    /// The network changed: the next call must prove the router again (verifyRouter) and log in anew.
    func dropSession() { sid = nil }

    func cellInfo() async throws -> Data {
        try JSONSerialization.data(withJSONObject: try await call("modem", "get_cell_info", ["bus": "cpu"]))
    }

    func systemStatus() async throws -> SystemStatus { parseSystemStatus(try await call("system", "get_status")) }
}

struct SystemStatus: Equatable {
    var battery: Int?       // GUI %, as the router's own UI shows it
    var batteryTemp: Int?   // °C
    var cpuTemp: Int?       // °C
    var charger: Bool?      // mcu charging_status == 1: charger connected; stays 1 while our limit holds charging
}

/// `system.get_status` → `system.mcu.charge_percent` / `system.mcu.temperature` / `system.cpu.temperature`; anything missing is nil.
func parseSystemStatus(_ r: [String: Any]) -> SystemStatus {
    let sys = r["system"] as? [String: Any]
    let mcu = sys?["mcu"] as? [String: Any]
    // Temperatures can come as decimals (battery: 32.399999…), which `as? Int` rejects.
    return SystemStatus(battery: jsonInt(mcu?["charge_percent"]), batteryTemp: jsonInt(mcu?["temperature"]),
                        cpuTemp: jsonInt((sys?["cpu"] as? [String: Any])?["temperature"]),
                        charger: jsonInt(mcu?["charging_status"]).map { $0 == 1 })
}

/// Heat grade 0 normal, 1 warm (yellow), 2 hot (orange), 3 critical (red): how many of the three thresholds `t` reached.
func heat(_ t: Int?, _ steps: [Int]) -> Int { t.map { t in steps.filter { t >= $0 }.count } ?? 0 }
/// GL firmware stops charging just above 42 °C (and is rated for 0–40 °C ambient); Li-ion is past its comfort zone from ~50 °C.
func batteryHeat(_ t: Int?) -> Int { heat(t, [38, 42, 50]) }
/// The router's own thermal config (thermal zone cpuss-0) starts throttling the CPU at 110 °C.
func cpuHeat(_ t: Int?) -> Int { heat(t, [75, 95, 110]) }
func heatColor(_ h: Int) -> Color { [.primary, .yellow, .orange, .red][min(h, 3)] }
func heatNSColor(_ h: Int, _ normal: NSColor) -> NSColor { [normal, .systemYellow, .systemOrange, .systemRed][min(h, 3)] }

/// The router sends byte counters as strings and thresholds as either strings or numbers.
func num(_ v: Any?) -> Double? {
    if let s = v as? String { return Double(s) }
    return (v as? NSNumber)?.doubleValue
}

struct DataLine: Equatable, Identifiable {
    var slot: Int
    var used: Double        // bytes this period (the router resets traffic_total each period when a limit is on)
    var limit: Double?      // bytes, only for an enabled limit
    var period: String?     // "day" | "week" | "month" | "season" | "year"
    var day: Int?
    var type = 0            // 0 physical SIM, 1 eSIM
    var id: String { "\(slot)-\(type)" }
    /// 0 = fine, 1 = at least 80 % of the limit, 2 = at least 100 %.
    var warn: Int {
        guard let limit, limit > 0 else { return 0 }
        return warnLevel(percent: used / limit * 100)
    }
}

func warnLevel(percent: Double) -> Int { percent >= 100 ? 2 : percent >= 80 ? 1 : 0 }

/// Parses `modem.get_traffic_config`: one line per SIM with traffic, or slot 1 when all are zero.
func parseTraffic(_ r: [String: Any]) -> [DataLine] {
    let limits = (r["limit"] as? [[String: Any]] ?? []).filter { ($0["enable"] as? Bool) == true }
    let all = (r["traffic"] as? [[String: Any]] ?? []).map { t -> DataLine in
        let l = limits.first { num($0["slot"]) == num(t["slot"]) && num($0["type"]) == num(t["type"]) }
        return DataLine(slot: num(t["slot"]).flatMap(finiteInt) ?? 1, used: num(t["traffic_total"]) ?? 0,
                        limit: num(l?["threshold"]).flatMap { $0 > 0 ? $0 : nil },
                        period: l?["reset_period"] as? String, day: num(l?["day"]).flatMap(finiteInt),
                        type: num(t["type"]).flatMap(finiteInt) ?? 0)
    }
    var seen = Set<String>()   // a repeated or unreadable slot must not give two rows one identity
    let shown = all.filter { $0.used > 0 && seen.insert($0.id).inserted }
    return shown.isEmpty ? Array(all.filter { $0.slot == 1 }.prefix(1)) : shown
}

func ordinal(_ n: Int) -> String {
    "\(n)" + ((11...13).contains(n % 100) ? "th" : [1: "st", 2: "nd", 3: "rd"][n % 10] ?? "th")
}

/// Decimal units like the router UI; hand-rolled because ByteCountFormatter follows the locale (comma) and shows 2 decimals.
func formatBytes(_ b: Double) -> String {
    guard b.isFinite else { return "—" }
    guard let (unit, size) = [("GB", 1e9), ("MB", 1e6), ("KB", 1e3)].first(where: { b >= $0.1 }) else { return "\(finiteInt(b) ?? 0) B" }
    let t = String(format: "%.1f", b / size)
    return (t.hasSuffix(".0") ? String(t.dropLast(2)) : t) + " " + unit
}

func dataText(_ l: DataLine, sim: Bool) -> String {
    let head = sim ? "\(l.type == 1 ? "eSIM" : "SIM") \(l.slot): " : ""
    guard let limit = l.limit else { return head + "\(formatBytes(l.used)) used" }
    var reset = l.period.flatMap { ["day": "daily", "week": "weekly", "month": "monthly", "season": "quarterly", "year": "yearly"][$0] }
    if l.period == "month", let d = l.day { reset? += " on the \(ordinal(d))" }
    return head + "\(formatBytes(l.used)) of \(formatBytes(limit))" + (reset.map { " · resets \($0)" } ?? "")
}

struct Client: Equatable {
    var mac: String
    var name: String
    var rx: Double      // cumulative bytes the device downloaded
    var tx: Double
}

/// Parses `clients.get_list`. The numeric rx/tx fields are not rates, so only the cumulative totals are used.
func parseClients(_ r: [String: Any]) -> [Client] {
    (r["clients"] as? [[String: Any]] ?? []).compactMap { c in
        (c["mac"] as? String).map { Client(mac: $0, name: c["name"] as? String ?? "", rx: num(c["total_rx"]) ?? 0, tx: num(c["total_tx"]) ?? 0) }
    }
}

/// Bytes/s summed over clients present in both samples. Router-own traffic isn't counted (only clients).
func liveSpeed(prev: [Client], cur: [Client], dt: TimeInterval) -> (down: Double, up: Double)? {
    guard dt > 0 else { return nil }
    let old = Dictionary(prev.map { ($0.mac, $0) }) { $1 }
    var d = 0.0, u = 0.0
    for c in cur {
        guard let p = old[c.mac], c.rx >= p.rx, c.tx >= p.tx else { continue }   // new client or counter reset
        d += c.rx - p.rx
        u += c.tx - p.tx
    }
    return (d / dt, u / dt)
}

func topClients(_ c: [Client]) -> [Client] { Array(c.sorted { $0.rx + $0.tx > $1.rx + $1.tx }.prefix(3)) }

func formatBits(_ bps: Double) -> String {
    String(format: "%.1f Mbps", bps / 1e6)
}


struct SpeedResult: Equatable {
    var down: Double?   // bits/s
    var up: Double?
    var rpm: Double?
    var text: String {
        [down.map { "↓ \(formatBits($0))" }, up.map { "↑ \(formatBits($0))" }].compactMap { $0 }.joined(separator: "  ")
            + (rpm.flatMap(finiteInt).map { (down == nil && up == nil ? "" : "  · ") + "\($0) RPM" } ?? "")
    }
}

/// Parses `networkQuality -c` output; nil when it is not JSON or has none of the known fields.
func parseSpeedTest(_ out: String) -> SpeedResult? {
    guard let o = (try? JSONSerialization.jsonObject(with: Data(out.utf8))) as? [String: Any] else { return nil }
    let r = SpeedResult(down: num(o["dl_throughput"]), up: num(o["ul_throughput"]), rpm: num(o["responsiveness"]))
    return r == SpeedResult() ? nil : r
}

/// The keys `host` has in known_hosts text, in ssh's own format ("SHA256:…"), so they can be compared with `ssh-keygen -l`.
/// The hash covers the base64 key blob only, so it is the same for every key type.
func hostKeyFingerprints(_ knownHosts: String, host: String) -> [String] {
    knownHosts.split(whereSeparator: \.isNewline).compactMap { line in
        let f = line.split(separator: " ")
        guard f.count >= 3, f[0] == host, let key = Data(base64Encoded: String(f[2])) else { return nil }
        return "SHA256:" + Data(SHA256.hash(data: key)).base64EncodedString().replacingOccurrences(of: "=", with: "")
    }
}

func hostKeyFingerprint(_ knownHosts: String, host: String) -> String? { hostKeyFingerprints(knownHosts, host: host).first }

/// `existing` known_hosts text plus the `new` lines whose host and key type are not already pinned; other hosts' lines stay.
func mergeKnownHosts(_ existing: String, adding new: [String]) -> String {
    var out = existing.isEmpty || existing.hasSuffix("\n") ? existing : existing + "\n"
    var seen = Set(existing.split(whereSeparator: \.isNewline).compactMap { l -> String? in
        let f = l.split(separator: " "); return f.count >= 2 ? f[0] + " " + f[1] : nil })
    for l in new {
        let f = l.split(separator: " ")
        guard f.count >= 3, seen.insert(f[0] + " " + f[1]).inserted else { continue }
        out += l + "\n"
    }
    return out
}

func selfTest() -> Int32 {
    var failures = 0
    func check(_ ok: Bool, _ name: String) {
        print(ok ? "ok   \(name)" : "FAIL \(name)")
        if !ok { failures += 1 }
    }
    let active = """
    Limit     : active (71 % gauge / ~80 % GUI, PID 26302)
    Capacity  : 65 % gauge / ~71 % GUI (estimated)
    Voltage   : 4145 mV
    Current   : 0 mA  (+charging -discharging 0=blocked)
    Charger   : online=1
    Pump      : charge_en=0  (0=off 1=bypass 2=2:1)
    Buck vreg : 3900000 uV  (factory 4400000)
    """
    // Expected value from `ssh-keygen -l -f` on the same line.
    let pinned = "192.168.8.1 ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIPH7SZB/xgMirKEl2TA8MvxWbIVCHWsd6Ofl5BwcugnN\n"
    check(hostKeyFingerprint(pinned, host: "192.168.8.1") == "SHA256:YdfQk1LAyrN73J0MWlwYwSWzTk43x14LUnpax/3jBZg"
          && hostKeyFingerprint(pinned, host: "10.0.0.1") == nil && hostKeyFingerprint("", host: "192.168.8.1") == nil, "host key fingerprint, looked up by host")

    let withVersion = parseStatus("Version   : 3\n" + active)
    check(withVersion.version == 3 && withVersion.limit == parseStatus(active).limit, "status version parsed")
    check(parseStatus(active).version == nil && parseStatus("Version   : x").version == nil, "status without version -> nil")
    check(scriptVersion("#!/bin/sh\n# x\nGLBL_VERSION=12\nfoo=1\n") == 12 && scriptVersion("#!/bin/sh\nOTHER=1\n") == nil
          && scriptVersion("GLBL_VERSION=\n") == nil, "bundled script version regex")
    let kh = "10.0.0.1 ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIPH7SZB/xgMirKEl2TA8MvxWbIVCHWsd6Ofl5BwcugnN\n"
    let rsa = "192.168.8.1 ssh-rsa AAAAB3NzaC1yc2EAAAADAQABAAAAgQC7\n"
    check(hostKeyFingerprint(rsa, host: "192.168.8.1")?.hasPrefix("SHA256:") == true, "rsa host key fingerprint")
    let merged = mergeKnownHosts(kh, adding: rsa.split(separator: "\n").map(String.init))
    check(merged == kh + rsa && mergeKnownHosts(merged, adding: [rsa.trimmingCharacters(in: .newlines)]) == merged, "known_hosts append keeps other hosts, no duplicate")

    let a = parseStatus(active)
    check(a.limit == "active (71 % gauge / ~80 % GUI, PID 26302)", "active limit")
    check(a.gauge == 65 && a.gui == 71, "active capacity")
    check(a.currentMA == 0 && a.online == true, "active current/charger")

    let full = parseStatus(active.replacingOccurrences(of: "PID 26302)", with: "PID 26302) - full charge until 100 %"))
    check(full.fullCharge && full.limitGUI == 80 && full.gauge == 65 && !a.fullCharge, "full charge mode")

    let off = """
    Limit     : off
    Capacity  : 80 % gauge / ~92 % GUI (estimated)
    Voltage   : 4290 mV
    Current   : -350 mA  (+charging -discharging 0=blocked)
    Charger   : online=0
    Pump      : charge_en=2  (0=off 1=bypass 2=2:1)
    Buck vreg : 4400000 uV  (factory 4400000)
    """
    let o = parseStatus(off)
    check(o.limit == "off", "off limit")
    check(o.currentMA == -350 && o.online == false, "off current/charger")

    check([70, 75, 80, 85].allSatisfy { guiRoundTrip($0) == $0 } && guiRoundTrip(90) == 91, "preset round trip (90 -> 91)")
    let dOff = parseStatus(active.replacingOccurrences(of: "Buck", with: "Drain     : off\nBuck"))
    let dOn = parseStatus(active.replacingOccurrences(of: "Buck", with: "Drain     : on\nBuck"))
    let dDrain = parseStatus(active.replacingOccurrences(of: "Buck", with: "Drain     : on - draining (charger input cut)\nBuck"))
    check(dOff.drainOn == false && !dOff.draining, "drain off")
    check(dOn.drainOn == true && !dOn.draining, "drain on, not draining")
    check(dDrain.drainOn == true && dDrain.draining && dDrain.limitGUI == 80, "drain on, draining")
    check(a.drainOn == nil && !a.draining, "drain line missing -> unknown")
    check(parseStatus("ERROR: /sys/x missing - wrong model or firmware.") == Status(), "garbage -> all nil")
    check(sha256crypt("Hello world!", "saltstringsaltstring", rounds: 10000)
          == "$5$saltstringsaltst$3xv.VbSHBb41AL9AvLeujZkZRBAwqFMz2.opqey6IcA", "sha256crypt test vector")
    let sample = Data("""
    {"ret":0,"bus":"cpu","resp":"Success","slot":1,
     "signal":[{"earfcn":375,"rsrp":-113,"rsrq":-11,"sinr":11,"rssi":-84,"band":1,"ca":0,"network_type":4,"strength":2},
               {"earfcn":1675,"rsrp":-109,"rsrq":-8,"sinr":-32768,"band":3,"ca":1,"network_type":4}],
     "cell_id":"446733","tac":"641","network_type":51}
    """.utf8)
    let sig = parseCellInfo(sample)
    check(sig == Signal(rsrp: -113, rsrq: -11, network: "5G NSA · B1 + B3", strength: 2, type: "5G"), "cell info sample")
    check(parseCellInfo(Data("garbage".utf8)) == Signal() && parseCellInfo(Data("{}".utf8)) == Signal(), "cell info garbage -> all nil")
    check(parseCellInfo(Data(#"{"signal":[{"rsrp":-32768,"rsrq":-9,"ca":0,"band":3,"network_type":4}]}"#.utf8)).rsrp == nil, "cell info no-value rsrp -> nil")
    func q(_ s: Int) -> String? { Signal(strength: s).tier?.name }
    check(q(0) == "None" && q(1) == "Poor" && q(3) == "Good" && q(4) == "Excellent" && q(9) == "Excellent", "quality buckets")
    check(Signal().tier == nil && sig.tier?.level == 0.5, "tier level")
    func bar(_ o: [BarItem], _ m: BatteryMode = .low, b: Int? = 80, type: Bool = true, warn: Int = 0) -> [BarItem] {
        barItems(order: o, mode: m, battery: b, hasType: type, warn: warn)
    }
    check(bar([.battery], b: 20) == [.battery] && bar([.battery], b: 80).isEmpty, "bar: default shows battery only when low")
    check(bar([.battery], .never, b: 20).isEmpty && bar([.battery], .always, b: 80) == [.battery], "bar: battery mode never/always")
    check(bar([.percent, .signal, .badge]) == [.percent, .signal, .badge] && bar([.percent], b: nil).isEmpty, "bar: keeps order, percent needs battery")
    check(bar([.badge, .warn], type: false, warn: 0).isEmpty && bar([.warn, .badge], warn: 2) == [.warn, .badge], "bar: badge needs type, warn needs a warning")
    check(signalSymbol(nil, failed: false) == ("cellularbars", 0) && signalSymbol(Signal(strength: 3), failed: true).name == "wifi.exclamationmark",
          "signal: unknown until checked, warning when unreadable")
    check(signalSymbol(Signal(), failed: false).name == "antenna.radiowaves.left.and.right.slash"
          && signalSymbol(Signal(strength: 0), failed: false).name == "antenna.radiowaves.left.and.right.slash"
          && signalSymbol(Signal(strength: 3), failed: false) == ("cellularbars", 0.75), "signal: no service vs bars")
    check(parseBarOrder("signal,bogus,badge,signal") == [.signal, .badge] && parseBarOrder("").isEmpty, "bar: parse drops unknown and repeats")
    check(parseBarOrder("btemp,ctemp") == [.batteryTemp, .cpuTemp]
          && barItems(order: [.batteryTemp, .cpuTemp], mode: .low, battery: 80, hasType: true, warn: 0).isEmpty
          && barItems(order: [.batteryTemp, .cpuTemp], mode: .low, battery: 80, hasType: true, warn: 0, batteryTemp: 32, cpuTemp: 39) == [.batteryTemp, .cpuTemp],
          "bar: temperature items parse and need a value")
    let real = try! JSONSerialization.jsonObject(with: Data(#"{"system":{"cpu":{"temperature":38},"mcu":{"temperature":32.399999999999999}}}"#.utf8)) as! [String: Any]
    check(parseSystemStatus(real).batteryTemp == 32 && parseSystemStatus(real).cpuTemp == 38, "system status: decimal battery temperature")
    check(parseSystemStatus(["system": ["cpu": ["temperature": 39], "mcu": ["charge_percent": 71, "temperature": 32, "abnormal": false]]])
          == SystemStatus(battery: 71, batteryTemp: 32, cpuTemp: 39)
          && parseSystemStatus(["system": ["mcu": ["charge_percent": "x"]]]) == SystemStatus() && parseSystemStatus([:]) == SystemStatus(), "system status: sample and missing fields")
    check(parseSystemStatus(["system": ["mcu": ["charging_status": 1]]]).charger == true
          && parseSystemStatus(["system": ["mcu": ["charging_status": 0]]]).charger == false
          && barItems(order: [.battery], mode: .low, battery: 80, hasType: false, warn: 0, charging: true) == [.battery]
          && chargingIcon(60, 0) == "battery.50" && chargingIcon(60, 1) == "battery.75" && chargingIcon(95, 1) == "battery.100"
          && barItems(order: [.battery], mode: .never, battery: 80, hasType: false, warn: 0, charging: true).isEmpty, "charging: status flag and battery glyph shown")
    check([37, 38, 42, 50].map(batteryHeat) == [0, 1, 2, 3] && [74, 75, 95, 110].map(cpuHeat) == [0, 1, 2, 3] && batteryHeat(nil) == 0, "heat grades")
    check(migratedBarOrder(badge: true, signal: true, mode: .low, percent: false, warn: true) == [.badge, .signal, .battery, .warn]
          && migratedBarOrder(badge: false, signal: false, mode: .never, percent: true, warn: false) == [.percent], "bar: migration from old keys")
    check(["192.168.8.1", "router.lan"].allSatisfy(validHost), "host: valid addresses")
    check(!["-oProxyCommand=x", "a b", "a;b", "fe80::1", ""].contains(where: validHost), "host: option injection and junk rejected")
    let pub = "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIDummyKey0123456789 m7-manager"
    let payload = try? setupPayload(glbattlimit: "#!/bin/sh\necho a", wrapper: "#!/bin/sh\necho b\n", pubkey: pub + "\n")
    check(payload?.contains(forcedCommand + " " + pub) == true && payload?.hasSuffix("echo M7_SETUP_OK\n}\nmain\n") == true
          && payload?.contains("|| r=$?; [ \"$r\" -le 1 ]") == true
          && payload?.contains("glbattlimit off") == false && payload?.contains(#"glbattlimit on "$a" </dev/null"#) == true, "payload: restricted key line, grep status check, OK marker")
    check((try? setupPayload(glbattlimit: "x\n\(heredocEnd)\ny", wrapper: "y", pubkey: pub)) == nil
          && (try? setupPayload(glbattlimit: "x", wrapper: "\(heredocEnd)", pubkey: pub)) == nil, "payload: delimiter in script rejected")
    check(["ssh-rsa AAAA m7-manager", pub + "'; reboot; '", "ssh-ed25519 AAAA other"].allSatisfy { (try? setupPayload(glbattlimit: "x", wrapper: "y", pubkey: $0)) == nil }, "payload: malformed key rejected")
    func json(_ s: String) -> [String: Any] { (try? JSONSerialization.jsonObject(with: Data(s.utf8))) as? [String: Any] ?? [:] }
    let traffic = #"""
    {"limit":[{"enable":false,"save_to_flash":true,"slot":1,"type":0},{"enable":false,"save_to_flash":true,"slot":2,"type":0},{"enable":false,"save_to_flash":true,"slot":2,"type":1}],
     "traffic":[{"slot":1,"traffic_total":"121360975257","type":0},{"slot":2,"traffic_total":"0","type":0}]}
    """#
    let t0 = parseTraffic(json(traffic))
    check(t0 == [DataLine(slot: 1, used: 121360975257, limit: nil, period: nil, day: nil)] && dataText(t0[0], sim: false) == "121.4 GB used", "traffic: no limit")
    let lim = #"{"enable":true,"threshold":"50000000000","unit":"GB","reset_period":"month","day":"1","slot":1,"type":0}"#
    let lim2 = traffic.replacingOccurrences(of: #""limit":["#, with: #""limit":["# + lim + ",")
        .replacingOccurrences(of: "121360975257", with: "12300000000")
    let t1 = parseTraffic(json(lim2))
    check(t1.count == 1 && dataText(t1[0], sim: false) == "12.3 GB of 50 GB · resets monthly on the 1st", "traffic: enabled limit (string threshold)")
    check(parseTraffic(json(lim2.replacingOccurrences(of: #""threshold":"50000000000""#, with: #""threshold":50000000000"#))) == t1, "traffic: numeric threshold")
    let two = parseTraffic(json(lim2.replacingOccurrences(of: #""traffic_total":"0""#, with: #""traffic_total":"5""#)))
    check(two.count == 2 && dataText(two[1], sim: true) == "SIM 2: 5 B used", "traffic: two SIMs get a prefix")
    check(parseTraffic(json(traffic.replacingOccurrences(of: "121360975257", with: "0"))).map(\.slot) == [1] && parseTraffic([:]).isEmpty, "traffic: all zero -> slot 1; empty reply")
    check(ordinal(1) == "1st" && ordinal(2) == "2nd" && ordinal(11) == "11th" && ordinal(23) == "23rd", "ordinals")
    check([79.0, 80, 99.9, 100, 150].map(warnLevel) == [0, 1, 1, 2, 2], "warning: 79 none, 80 orange, 100 red")
    check(t1[0].warn == 0 && DataLine(slot: 1, used: 40e9, limit: 50e9).warn == 1 && DataLine(slot: 1, used: 1e12, limit: nil).warn == 0, "warning: from data line")
    func c(_ m: String, _ n: String, _ rx: Double, _ tx: Double) -> Client { Client(mac: m, name: n, rx: rx, tx: tx) }
    let before = [c("A", "a", 1000, 100), c("B", "b", 5000, 500), c("C", "c", 100, 100)]
    let after = [c("A", "a", 3000, 300), c("B", "b", 10, 10), c("D", "d", 9e9, 9e9)]   // C left, B counter reset, D is new
    let sp = liveSpeed(prev: before, cur: after, dt: 2)
    check(sp?.down == 1000 && sp?.up == 100 && liveSpeed(prev: before, cur: after, dt: 0) == nil, "live speed: removed, reset and new clients skipped")
    let cl = parseClients(json(#"{"clients":[{"mac":"AA","name":"","total_rx":"9163661155","total_tx":"334888881","rx":5,"tx":6},{"mac":"BB","name":"Phone","total_rx":"10","total_tx":"20"},{"name":"nomac"}]}"#))
    check(cl.count == 2 && cl[0].rx == 9163661155 && cl[0].tx == 334888881, "clients: totals parsed, no-mac skipped")
    let top = topClients([c("1", "w", 1, 1), c("2", "x", 50, 50), c("3", "", 30, 30), c("4", "y", 10, 10), c("5", "z", 20, 20)])
    check(top.map(\.mac) == ["2", "3", "5"] && top[1].name.isEmpty, "top devices: 3 largest")
    check(formatBits(24.1e6) == "24.1 Mbps" && formatBits(245e6) == "245.0 Mbps" && formatBits(870e3) == "0.9 Mbps" && formatBits(0) == "0.0 Mbps", "Mbps formatting")
    check(parseSpeedTest(#"{"dl_throughput":245000000,"ul_throughput":38000000,"responsiveness":820}"#)?.text == "↓ 245.0 Mbps  ↑ 38.0 Mbps  · 820 RPM", "networkQuality parse")
    check(parseSpeedTest(#"{"dl_throughput":245000000}"#)?.text == "↓ 245.0 Mbps" && parseSpeedTest(#"{"responsiveness":820}"#)?.text == "820 RPM", "networkQuality missing fields")
    check(parseSpeedTest("garbage") == nil && parseSpeedTest("{}") == nil, "networkQuality garbage -> nil")
    let armed = parseStatus("Limit     : armed (71 % gauge) but watcher not running - run 'glbattlimit on 71'")
    check(armed.armedNotRunning && armed.limitGUI == nil && !armed.limitOff && o.limitOff && !o.armedNotRunning && !a.limitOff && !a.armedNotRunning
          && !Status().limitOff, "limit status: armed-but-not-running is neither a limit nor 'no limit'")
    let bad = json(#"{"system":{"cpu":{"temperature":1e300},"mcu":{"charge_percent":false,"temperature":"nan"}}}"#)
    check(parseSystemStatus(bad) == SystemStatus() && parseSystemStatus(["system": ["mcu": ["charge_percent": 71.5]]]).battery == 72, "system status: huge, boolean and string values -> nil; 71.5 -> 72")
    check(parseCellInfo(Data(#"{"signal":[{"rsrp":1e300,"ca":0,"strength":true}],"network_type":1e300}"#.utf8)) == Signal(), "cell info: non-finite and boolean values -> nil")
    let nanTraffic = parseTraffic(json(#"{"traffic":[{"slot":"nan","traffic_total":"nan"},{"slot":"1e300","traffic_total":"7"}],"limit":[{"enable":true,"slot":"nan","type":0,"threshold":"inf","day":"1e300"}]}"#))
    check(nanTraffic.map(\.slot) == [1] && nanTraffic[0].day == nil, "traffic: non-finite slot/day fall back, no crash")
    check(formatBytes(.nan) == "—" && formatBytes(.infinity) == "—" && formatBytes(-1e300) == "0 B" && formatBytes(-5) == "-5 B", "formatBytes: non-finite values")
    check(SpeedResult(down: nil, up: nil, rpm: .nan).text.isEmpty && parseSpeedTest(#"{"responsiveness":1e300}"#)?.text == "", "speed test: non-finite RPM")
    check(routerWarnings("WARNING: a\nLimit     : off\nWARNING: b") == "a\nb" && routerWarnings(off) == nil, "router warnings extracted")
    check(errorLine("Charge limit off - normal charging.\nERROR: not uninstalled") == "ERROR: not uninstalled"
          && errorLine("first\nsecond") == "first" && errorLine("") == nil, "error line: ERROR preferred, else the first")
    check(isOutdated(nil, bundled: 2) && isOutdated(1, bundled: 2) && !isOutdated(2, bundled: 2) && !isOutdated(3, bundled: 2), "script outdated only when older")
    let dual = parseTraffic(json(#"{"traffic":[{"slot":1,"type":0,"traffic_total":"5"},{"slot":1,"type":1,"traffic_total":"7"},{"slot":1,"type":1,"traffic_total":"9"}]}"#))
    check(dual.map(\.id) == ["1-0", "1-1"] && dual.map { dataText($0, sim: true) } == ["SIM 1: 5 B used", "eSIM 1: 7 B used"], "traffic: two types on one slot")
    check(dataText(DataLine(slot: 1, used: 1, limit: 2, period: "season"), sim: false) == "1 B of 2 B · resets quarterly", "traffic: seasonal reset text")
    check(statusLabel(battery: 75, charging: true, signal: Signal(strength: 3, type: "5G"), signalFailed: false, offline: false)
          == "M7 Manager, battery 75 %, charging, signal Good 5G"
          && statusLabel(battery: 75, charging: false, signal: Signal(), signalFailed: false, offline: true) == "M7 Manager, router offline", "accessibility label")

    var f = Failures()
    let good = SystemStatus(battery: 70, charger: true)
    let lost: Error = URLError(.timedOut)
    func poll(_ l: Live, _ e: Error?) -> Live {
        nextLive(l, &f, signal: e.map { .failure($0) } ?? .success(sig), system: e.map { .failure($0) } ?? .success(good))
    }
    let l0 = poll(Live(), nil), l1 = poll(l0, lost), l2 = poll(l1, lost), l3 = poll(l2, lost)
    check(l1 == l0 && l2 == l0 && l3.battery == nil && l3.signal == Signal() && l3.signalError != nil && l3.offline && !l2.offline,
          "poll: values kept for two failures, cleared and offline on the third")
    check(poll(l3, nil) == l0 && f == Failures(), "poll: success resets")
    let p3 = poll(poll(poll(Live(), GLError("no")), GLError("no")), GLError("no"))
    check(!p3.offline && p3.signalError == "no", "poll: a rejected password is not offline")
    f = Failures()
    check(poll(Live(), lost).signalError != nil, "poll: error shows at once without a good value")
    check(pollInterval(visible: true, failures: Failures()).seconds == 5 && pollInterval(visible: false, failures: Failures()).seconds == 30
          && pollInterval(visible: false, failures: Failures(system: 2)).seconds == 5 && pollInterval(visible: false, failures: Failures(down: 3)).seconds == 30,
          "poll interval")

    func child(_ path: String, _ args: [String], timeout: TimeInterval) -> ProcessResult? {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: path)
        p.arguments = args
        let done = DispatchSemaphore(value: 0), result = OSAllocatedUnfairLock<ProcessResult?>(initialState: nil)
        launch(p, timeout: timeout) { r in result.withLock { $0 = r }; done.signal() }
        _ = done.wait(timeout: .now() + 10)
        return result.withLock { $0 }
    }
    let big = child("/usr/bin/head", ["-c", "200000", "/dev/zero"], timeout: 8)
    check(big?.status == 0 && big?.out.utf8.count == 200_000 && big?.timedOut == false, "child process: large output")
    check(child("/bin/sleep", ["5"], timeout: 0.5)?.timedOut == true, "child process: timeout")
    check(child("/nonexistent", [], timeout: 1)?.status == -1, "child process: launch failure completes")
    return failures == 0 ? 0 : 1
}

typealias ProcessResult = (status: Int32, out: String, err: String, timedOut: Bool)

/// Launches `p` at once, reading both pipes while it runs (a full pipe blocks the child). `done` is called exactly once,
/// also when the launch fails; returns whether it launched.
@discardableResult
func launch(_ p: Process, input: Data? = nil, timeout: TimeInterval, done: @escaping @Sendable (ProcessResult) -> Void) -> Bool {
    let i = Pipe(), o = Pipe(), e = Pipe()
    p.standardInput = input == nil ? FileHandle.nullDevice : i
    p.standardOutput = o
    p.standardError = e
    let exit = DispatchGroup()
    exit.enter()
    p.terminationHandler = { _ in exit.leave() }
    do { try p.run() } catch { done((-1, "", error.localizedDescription, false)); return false }
    let text = OSAllocatedUnfairLock(initialState: (out: "", err: ""))
    DispatchQueue.global().async(group: exit) {
        let s = String(decoding: o.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        text.withLock { $0.out = s }
    }
    DispatchQueue.global().async(group: exit) {
        let s = String(decoding: e.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        text.withLock { $0.err = s }
    }
    // Hard deadline so a stuck child never leaves the caller busy.
    let timedOut = OSAllocatedUnfairLock(initialState: false)
    DispatchQueue.global().asyncAfter(deadline: .now() + timeout) { if p.isRunning { timedOut.withLock { $0 = true }; p.terminate() } }
    if let input {
        // Off-thread: the write blocks until the child reads. A failed write means it already exited, and its status reports why.
        DispatchQueue.global().async {
            try? i.fileHandleForWriting.write(contentsOf: input)
            try? i.fileHandleForWriting.close()
        }
    }
    exit.notify(queue: .global()) {
        let t = text.withLock { $0 }
        done((p.terminationStatus, t.out, t.err, timedOut.withLock { $0 }))
    }
    return true
}

/// Runs /usr/bin/ssh off the main thread and returns its exit status and output. `input` is piped to stdin.
func runSSH(_ args: [String], input: Data? = nil, env: [String: String] = [:], timeout: TimeInterval = 20) async -> ProcessResult {
    await withCheckedContinuation { cont in
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/ssh")
        p.arguments = args
        if !env.isEmpty { p.environment = ProcessInfo.processInfo.environment.merging(env) { $1 } }
        launch(p, input: input, timeout: timeout) { cont.resume(returning: $0) }
    }
}

/// Runs `ssh root@host <cmd>` with the app's restricted key. On failure `out` is the first line of the error text.
func ssh(_ host: String, _ cmd: [String]) async -> (ok: Bool, out: String) {
    let r = await runSSH(["-F", "/dev/null", "-i", keyURL.path, "-o", "IdentitiesOnly=yes", "-o", "BatchMode=yes", "-o", "LogLevel=ERROR",
                          "-o", "StrictHostKeyChecking=yes", "-o", "UserKnownHostsFile=\"\(knownHostsURL.path)\"",
                          "-o", "ConnectTimeout=5", "-o", "ServerAliveInterval=5", "-o", "ServerAliveCountMax=2",
                          "-o", "ControlMaster=no", "-o", "ControlPath=none", "root@\(host)"] + cmd)
    if r.status == 0 { return (true, r.out) }
    if r.timedOut { return (false, "The router did not answer in time.") }
    // The script reports its own errors on stdout; ssh failures land on stderr.
    let text = r.err.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? r.out : r.err
    if text.contains("Permission denied (") { return (false, "The router rejected this Mac's key. Open Settings, then Router setup, to install it again.") }
    if text.contains("HOST IDENTIFICATION HAS CHANGED") || text.contains("Host key verification failed") {
        return (false, "The router's identity changed. Open Settings, then Router setup.")
    }
    if text.contains("glbattlimit-ssh: not found") || text.contains("glbattlimit: not found") {
        return (false, "The charge limit is missing on the router (firmware update?). Open Settings, then Router setup.")
    }
    // Both streams: the script's ERROR is on stdout even when something else reached stderr.
    return (false, errorLine(r.err + "\n" + r.out) ?? "ssh exited with \(r.status)")
}

/// Everything one API poll shows, published as one value so an unchanged poll redraws nothing.
struct Live: Equatable {
    var signal = Signal()
    var signalError: String?
    var signalChecked = false   // false until the first cell info answer or failure
    var battery: Int?    // GUI %, live from the API
    var batteryTemp: Int?
    var cpuTemp: Int?
    var charger: Bool?
    var offline = false
}

/// Consecutive failed polls, per API call and for the router not answering at all.
struct Failures: Equatable { var signal = 0, system = 0, down = 0 }

/// Folds one poll into the shown values: the last good ones survive two failures, the third clears them.
func nextLive(_ old: Live, _ f: inout Failures, signal: Result<Signal, Error>, system: Result<SystemStatus, Error>) -> Live {
    var l = old
    l.signalChecked = true
    switch signal {
    case .success(let s):
        f.signal = 0
        l.signal = s
        l.signalError = nil
    case .failure(let e):
        f.signal += 1
        // Nothing good to keep (never answered, or already showing an error): the newest error shows at once.
        if f.signal >= 3 || !old.signalChecked || old.signalError != nil { l.signal = Signal(); l.signalError = e.localizedDescription }
    }
    switch system {
    case .success(let s):
        f.system = 0
        (l.battery, l.batteryTemp, l.cpuTemp, l.charger) = (s.battery, s.batteryTemp, s.cpuTemp, s.charger)
    case .failure:
        f.system += 1
        if f.system >= 3 { (l.battery, l.batteryTemp, l.cpuTemp, l.charger) = (nil, nil, nil, nil) }
    }
    // A GLError (rejected password, no SIM) is an answer: only silence counts as offline.
    if case .failure(let a) = signal, case .failure(let b) = system, [a, b].allSatisfy({ $0 is RouterUnreachable || $0 is URLError }) {
        f.down += 1
    } else {
        f.down = 0
    }
    l.offline = f.down >= 3
    return l
}

/// Fast while someone looks, and while a failure is not yet shown (so values clear and offline appears quickly).
func pollInterval(visible: Bool, failures f: Failures) -> (seconds: Double, tolerance: Double) {
    visible || [f.signal, f.system, f.down].contains { (1...2).contains($0) } ? (5, 1) : (30, 5)
}

@MainActor final class Router: ObservableObject {
    @Published var status: Status?
    @Published private(set) var live = Live()
    var signal: Signal { live.signal }
    var signalError: String? { live.signalError }
    var signalChecked: Bool { live.signalChecked }
    var battery: Int? { live.battery }
    var batteryTemp: Int? { live.batteryTemp }
    var cpuTemp: Int? { live.cpuTemp }
    var charger: Bool? { live.charger }
    var offline: Bool { live.offline }
    @Published var error: String?
    @Published var busy = false
    @Published var needsSetup = !FileManager.default.fileExists(atPath: keyURL.path)
    @Published var setupMessage: String?
    @Published var setupError: String?
    @Published var hostKeyChanged = false
    @Published var data: [DataLine] = []
    @Published var dataError: String?
    @Published var speed: (down: Double, up: Double)?   // bytes/s
    @Published var top: [Client] = []
    private(set) var host: String
    private var gl: GL
    private var lastClients: (at: Date, list: [Client])?
    private var lastTraffic = Date.distantPast
    private var refreshing = false
    private var failures = Failures()
    private var pollSleep: Task<Bool, Never>?
    private let pathMonitor = NWPathMonitor()
    /// The popover is open. get_list (live speed, top devices) is polled only then; the first sample after opening has no stale predecessor.
    var panelVisible = false {
        didSet {
            guard panelVisible != oldValue else { return }
            guard panelVisible else { lastClients = nil; speed = nil; return }
            pollSleep?.cancel()   // the 5 s cadence starts now, not after a 30 s sleep
            Task {
                await refreshAPI()
                // Live speed needs two get_list samples; take the second after 2 s instead of waiting for the next poll.
                try? await Task.sleep(nanoseconds: 2_000_000_000)
                if panelVisible && speed == nil { await refreshAPI() }
            }
        }
    }
    /// Charging right now, from the live API: charger connected and, unless a full charge runs, still below the armed limit.
    /// shortcut: just under the limit while the gate still holds reads as charging; the API has no charge current to tell.
    var charging: Bool {
        guard !offline, charger == true else { return false }
        guard let s = status, let lim = s.limitGUI, !s.fullCharge else { return true }
        return (battery ?? lim) < lim
    }
    /// Highest warning level over all data limits (0 none, 1 orange, 2 red).
    var dataWarn: Int { data.map(\.warn).max() ?? 0 }

    init() {
        let saved = UserDefaults.standard.string(forKey: "routerHost") ?? ""
        host = validHost(saved) ? saved : "192.168.8.1"
        gl = GL(host: host)
        pathMonitor.pathUpdateHandler = { [weak self] _ in Task { @MainActor in await self?.gl.dropSession() } }
        pathMonitor.start(queue: .global())
        // SSH `status` runs only at launch, when the popover opens and after on/off; the API covers live data.
        Task { await run(["status"]) }
        // Independent of `busy`: API polling never waits on, or reports into, the SSH path.
        Task {
            while true {
                await refreshAPI()
                var slept = false
                while !slept {   // a cancelled sleep only restarts the interval: whoever cancelled it refreshes itself
                    let i = pollInterval(visible: panelVisible, failures: failures)
                    let sleep = Task { (try? await Task.sleep(for: .seconds(i.seconds), tolerance: .seconds(i.tolerance))) != nil }
                    pollSleep = sleep
                    slept = await sleep.value
                }
            }
        }
    }

    /// Manual refresh: also forgets a login backoff, so a fixed password or a returned router is picked up at once.
    func refresh() async {
        await gl.resetBackoff()
        Task { await refreshAPI() }
        await run(["status"])
    }

    func refreshAPI() async {
        // The poll loop and the popover opening must not log in twice in parallel.
        guard !refreshing else { return }
        refreshing = true
        defer { refreshing = false }
        let g = gl
        let signal: Result<Signal, Error>
        do { signal = .success(parseCellInfo(try await g.cellInfo())) } catch { signal = .failure(error) }
        let system: Result<SystemStatus, Error>
        var unverified = false
        if case .failure(let e) = signal, e is RouterUnreachable {
            // The second call would only repeat the failed SSH check.
            unverified = true
            system = .failure(e)
        } else {
            do { system = .success(try await g.systemStatus()) } catch { system = .failure(error) }
        }
        guard g === gl else { return }   // removed or set up again meanwhile: these answers are stale
        let next = nextLive(live, &failures, signal: signal, system: system)
        let back = live.offline && !next.offline
        if next != live { live = next }
        if back { Task { await run(["status"]) } }   // limit and charging state are stale after being away
        if unverified {
            setSpeed(nil)
            lastClients = nil
            return
        }
        await refreshData()
    }

    /// Publishes only a real change.
    private func set<T: Equatable>(_ key: ReferenceWritableKeyPath<Router, T>, _ v: T) {
        if self[keyPath: key] != v { self[keyPath: key] = v }
    }

    private func setSpeed(_ v: (down: Double, up: Double)?) {
        if speed?.down != v?.down || speed?.up != v?.up { speed = v }
    }

    /// Live speed comes from per-client counter deltas on every poll; the SIM total is slow-moving, so it is fetched every 60 s.
    private func refreshData() async {
        let g = gl
        guard UserDefaults.standard.object(forKey: "showData") as? Bool ?? true else {
            set(\.data, []); set(\.dataError, nil); setSpeed(nil); set(\.top, []); lastClients = nil; lastTraffic = .distantPast
            return
        }
        let defaults = UserDefaults.standard
        if defaults.object(forKey: "showSpeed") as? Bool ?? true || defaults.object(forKey: "showTop") as? Bool ?? true {
            if panelVisible {
                do {
                    let list = parseClients(try await g.call("clients", "get_list"))
                    guard g === gl else { return }
                    let now = Date()
                    setSpeed(lastClients.flatMap { liveSpeed(prev: $0.list, cur: list, dt: now.timeIntervalSince($0.at)) })
                    lastClients = (now, list)
                    set(\.top, topClients(list))
                } catch {
                    setSpeed(nil); lastClients = nil
                }
            }
        } else {
            setSpeed(nil); set(\.top, []); lastClients = nil
        }
        if Date().timeIntervalSince(lastTraffic) >= 60 {
            lastTraffic = Date()   // also after a failure, so a broken call is not retried on every poll
            do {
                let lines = parseTraffic(try await g.call("modem", "get_traffic_config", ["bus": "cpu"]))
                guard g === gl else { return }
                set(\.data, lines)
                set(\.dataError, nil)
            } catch {
                guard g === gl else { return }
                set(\.data, [])
                set(\.dataError, error.localizedDescription)
            }
        }
    }

    /// Version of the router script shipped in this app; Sparkle updates the app but not the router.
    static let bundledVersion: Int? = Bundle.main.url(forResource: "glbattlimit", withExtension: nil)
        .flatMap { try? String(contentsOf: $0, encoding: .utf8) }.flatMap(scriptVersion)

    /// The router answered but runs an older script than the one bundled (or a pre-versioning one).
    var scriptOutdated: Bool {
        guard let s = status, let b = Self.bundledVersion else { return false }
        return isOutdated(s.version, bundled: b)
    }

    func run(_ cmd: [String]) async {
        guard !busy, !needsSetup else { return }
        busy = true
        defer { busy = false }
        // The router-side forced command allows exactly these words and appends `status`, so one SSH session does both.
        let r = await ssh(host, [cmd.joined(separator: " ")])
        // An old wrapper on the router rejects `drain`; the fix is to run setup again.
        let outdated = cmd[0] == "drain" && r.out.contains("command not allowed")
        let outdatedMsg = "The router script is out of date. Run setup again in Settings → Router."
        guard r.ok else {
            error = outdated ? outdatedMsg : r.out
            if cmd[0] == "status" { status = nil }
            return
        }
        let s = parseStatus(r.out)
        if s.limit == nil {
            error = outdated ? outdatedMsg : r.out.split(whereSeparator: \.isNewline).first.map(String.init) ?? "empty reply"
        } else {
            status = s
            // `drain on`'s warning was already in its confirm dialog.
            error = cmd == ["drain", "on"] ? nil : routerWarnings(r.out)
        }
    }

    /// Runs the wrapper's `uninstall`; only its `uninstalled` answer lets the Mac forget the key and the pinned host.
    func removeFromRouter() async {
        guard !busy, !needsSetup else { return }
        busy = true
        defer { busy = false }
        let r = await ssh(host, ["uninstall"])
        guard r.ok, r.out.contains("uninstalled") else {
            error = r.ok ? errorLine(r.out) ?? "The router did not confirm the removal." : r.out
            return
        }
        for u in [keyURL, pubURL, knownHostsURL] { try? FileManager.default.removeItem(at: u) }
        SecItemDelete(passwordID as CFDictionary)
        gl = GL(host: host)   // drops the session; a new login fails at the missing key
        failures = Failures()
        live = Live()
        data = []; dataError = nil; speed = nil; top = []; lastClients = nil; lastTraffic = .distantPast
        status = nil
        error = nil
        setupError = routerWarnings(r.out)
        needsSetup = true
    }

    func beginSetup() {
        setupError = nil
        setupMessage = nil
        needsSetup = true
    }

    /// Forgets only the entry of `host`; the next setup shows the new fingerprint for confirmation.
    func trustNewRouter(host h: String) {
        let k = Process()
        k.executableURL = URL(fileURLWithPath: "/usr/bin/ssh-keygen")
        k.arguments = ["-q", "-R", h.trimmingCharacters(in: .whitespaces), "-f", knownHostsURL.path]
        k.standardError = FileHandle.nullDevice
        try? k.run()
        k.waitUntilExit()
        try? FileManager.default.removeItem(atPath: knownHostsURL.path + ".old")
        hostKeyChanged = false
        setupError = nil
    }

    /// The router's host key lines (ed25519 first, then ecdsa, then rsa), fetched without sending any secret.
    private func scanHostKey(_ h: String) async -> [String] {
        await withCheckedContinuation { cont in
            let k = Process(), o = Pipe()
            k.executableURL = URL(fileURLWithPath: "/usr/bin/ssh-keyscan")
            k.arguments = ["-T", "5", h]
            k.standardOutput = o
            k.standardError = FileHandle.nullDevice
            k.terminationHandler = { _ in
                let text = String(decoding: o.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
                let rank = ["ssh-ed25519": 0, "ecdsa-sha2-nistp256": 1, "ecdsa-sha2-nistp384": 1, "ecdsa-sha2-nistp521": 1, "ssh-rsa": 2]
                let lines = text.split(whereSeparator: \.isNewline).filter { !$0.hasPrefix("#") }.map(String.init)
                cont.resume(returning: lines.sorted { rank[$0.split(separator: " ").dropFirst().first.map(String.init) ?? ""] ?? 9 < rank[$1.split(separator: " ").dropFirst().first.map(String.init) ?? ""] ?? 9 })
            }
            do { try k.run() } catch { cont.resume(returning: []) }
        }
    }

    /// First contact with a host: the user compares the fingerprint with the router's before the password is sent.
    private func pinHostKey(_ h: String) async throws {
        if (try? String(contentsOf: knownHostsURL, encoding: .utf8)).flatMap({ hostKeyFingerprint($0, host: h) }) != nil { return }
        setupMessage = "Reading the router's identity..."
        let lines = await scanHostKey(h)
        let fps = hostKeyFingerprints(lines.joined(separator: "\n"), host: h)
        guard !fps.isEmpty else {
            throw GLError("Could not read the router's host key. Check the address and that the router is reachable.")
        }
        NSApp.activate(ignoringOtherApps: true)   // accessory app: the alert would open behind other windows
        let a = NSAlert()
        a.alertStyle = .warning
        a.messageText = "Trust this router?"
        a.informativeText = "\(h) identifies itself as\n\n\(fps.joined(separator: "\n"))\n\nOnly continue if this is your router. The admin password is sent to it next."
        a.addButton(withTitle: "Trust and Continue")
        a.addButton(withTitle: "Cancel")
        guard a.runModal() == .alertFirstButtonReturn else { throw GLError("Setup cancelled: the router's identity was not confirmed.") }
        try FileManager.default.createDirectory(at: appDir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        // Append, never overwrite: other hosts' pins stay. Every key the user confirmed is pinned, since ssh accepts any matching one.
        let old = (try? String(contentsOf: knownHostsURL, encoding: .utf8)) ?? ""
        try mergeKnownHosts(old, adding: lines).write(to: knownHostsURL, atomically: true, encoding: .utf8)
    }

    /// One password-authenticated ssh session installs glbattlimit and a forced-command key; then a restricted `status` proves it works.
    func setup(host h: String, password: String) async {
        guard !busy else { return }
        let h = h.trimmingCharacters(in: .whitespaces)
        guard validHost(h) else { setupError = "Enter the router address, for example 192.168.8.1."; return }
        busy = true
        defer { busy = false; setupMessage = nil }
        setupError = nil
        hostKeyChanged = false
        let fm = FileManager.default
        var generated = false, savedNew = false, installed = false
        // The askpass helper reads the Keychain, so the new password is stored first and rolled back unless the install succeeded.
        let previous = password.isEmpty ? nil : try? routerPassword()
        do {
            if !password.isEmpty { try savePassword(password); savedNew = true }
            else if (try? routerPassword()) == nil { throw GLError("Enter the router admin password.") }
            if !fm.fileExists(atPath: keyURL.path) || !fm.fileExists(atPath: pubURL.path) {
                setupMessage = "Creating the key..."
                try fm.createDirectory(at: appDir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
                try? fm.removeItem(at: keyURL)
                try? fm.removeItem(at: pubURL)
                let k = Process()
                k.executableURL = URL(fileURLWithPath: "/usr/bin/ssh-keygen")
                k.arguments = ["-q", "-t", "ed25519", "-N", "", "-C", "m7-manager", "-f", keyURL.path]
                try k.run()
                k.waitUntilExit()
                guard k.terminationStatus == 0 else { throw GLError("Could not create the SSH key.") }
                generated = true
            }
            // The key is a credential: keep it out of Time Machine and other backups.
            for var u in [appDir, keyURL] {
                var v = URLResourceValues()
                v.isExcludedFromBackup = true
                try? u.setResourceValues(v)
            }
            guard let a = Bundle.main.url(forResource: "glbattlimit", withExtension: nil),
                  let b = Bundle.main.url(forResource: "glbattlimit-ssh", withExtension: nil) else {
                throw GLError("The app is missing its bundled router scripts. Download the app again.")
            }
            let payload = try setupPayload(glbattlimit: String(contentsOf: a, encoding: .utf8),
                                           wrapper: String(contentsOf: b, encoding: .utf8),
                                           pubkey: String(contentsOf: pubURL, encoding: .utf8))
            try await pinHostKey(h)
            setupMessage = "Installing on the router..."
            let r = await runSSH(["-F", "/dev/null", "-o", "PubkeyAuthentication=no", "-o", "PreferredAuthentications=password,keyboard-interactive",
                                  "-o", "NumberOfPasswordPrompts=1", "-o", "LogLevel=ERROR", "-o", "StrictHostKeyChecking=yes",
                                  "-o", "UserKnownHostsFile=\"\(knownHostsURL.path)\"", "-o", "ConnectTimeout=5",
                                  "-o", "ControlMaster=no", "-o", "ControlPath=none", "root@\(h)", "sh", "-s"],
                                 input: Data(payload.utf8),
                                 // ssh runs this app as its askpass helper (see the top of this file); the password never enters env or args.
                                 env: ["SSH_ASKPASS": Bundle.main.executablePath ?? "", "SSH_ASKPASS_REQUIRE": "force", "M7_ASKPASS": "1"],
                                 timeout: 60)
            guard r.status == 0, r.out.split(whereSeparator: \.isNewline).contains("M7_SETUP_OK") else {
                if r.timedOut { throw GLError("The router did not answer in time.") }
                // ssh's own "Permission denied (methods)." only: a remote "mv: ...: Permission denied" is not a wrong password.
                if r.err.contains("Permission denied (") { throw GLError("Wrong password.") }
                if r.err.contains("HOST IDENTIFICATION HAS CHANGED") || r.err.contains("Host key verification failed") {
                    hostKeyChanged = true
                    throw GLError("The router's identity changed. If you reset or replaced the router, click Trust new router. Otherwise you may be on a fake network: don't continue.")
                }
                let lines = (r.err.isEmpty ? r.out : r.err).split(whereSeparator: \.isNewline)
                throw GLError(lines.last.map(String.init) ?? "Setup did not finish (ssh exit \(r.status)).")
            }
            installed = true
            setupMessage = "Checking the new key..."
            let t = await ssh(h, ["status"])
            guard t.ok, parseStatus(t.out).limit != nil else { throw GLError(t.ok ? "The router did not answer the charge-limit check." : t.out) }
            // The forced command must really be in force; otherwise the key on the router is a full root key.
            let u = await ssh(h, ["true"])
            if u.ok {
                try? fm.removeItem(at: keyURL)   // the line left on the router is useless without the private key
                try? fm.removeItem(at: pubURL)
                throw GLError("The router did not enforce the key restriction; the key was removed from this Mac.")
            }
            if !u.out.contains("command not allowed") { throw GLError(u.out) }   // connection problem: the key is fine, keep it
            UserDefaults.standard.set(h, forKey: "routerHost")
            host = h
            gl = GL(host: h)   // a new actor clears the login backoff left by failed pre-setup polls
            Task { await refreshAPI() }   // the next poll may be 30 s away
            needsSetup = false
            status = parseStatus(t.out)
            error = nil
        } catch {
            if savedNew && !installed {
                if let previous { try? savePassword(previous) } else { SecItemDelete(passwordID as CFDictionary) }
            }
            if generated && !installed { try? fm.removeItem(at: keyURL); try? fm.removeItem(at: pubURL) }   // no half-installed key
            setupError = error.localizedDescription
        }
    }
}

/// Mac-side speed test with macOS's networkQuality; it measures this Mac's Wi-Fi + the router's uplink and uses data.
@MainActor final class SpeedTest: ObservableObject {
    @Published var running = false
    @Published var result: (value: SpeedResult, at: Date)?
    @Published var error: String?
    private var process: Process?
    private var cancelled = false

    func start() {
        guard !running else { return }
        running = true
        error = nil
        cancelled = false
        Task {
            var r = await run(["-c", "-M", "20"])
            // Older macOS may lack -M: retry once without it.
            if r.status != 0, !r.timedOut, parseSpeedTest(r.out) == nil, !cancelled { r = await run(["-c"]) }
            running = false
            process = nil
            if cancelled { return }
            if let v = parseSpeedTest(r.out) {
                result = (v, Date())
            } else {
                error = r.timedOut ? "The speed test did not finish in time."
                    : r.err.split(whereSeparator: \.isNewline).first.map(String.init) ?? "The speed test failed."
            }
        }
    }

    func cancel() {
        cancelled = true
        process?.terminate()
    }

    private func run(_ args: [String]) async -> ProcessResult {
        await withCheckedContinuation { cont in
            let p = Process()
            p.executableURL = URL(fileURLWithPath: "/usr/bin/networkQuality")
            p.arguments = args
            // Only a launched process may be terminated by cancel().
            if launch(p, timeout: 90, done: { cont.resume(returning: $0) }) { process = p }
        }
    }
}

struct MenuBarButtonStyle: ButtonStyle {
    var tint: Color = .secondary
    var bgTint: Color = .secondary
    var destructive: Bool = false
    var hoverTint: Color = .white
    var hoverOpacity: Double = 0.12
    func makeBody(configuration: Configuration) -> some View {
        HoverReader(configuration: configuration, tint: tint, bgTint: bgTint, hoverTint: hoverTint, destructive: destructive, hoverOpacity: hoverOpacity)
    }
}

private struct HoverReader: View {
    let configuration: ButtonStyle.Configuration
    let tint: Color
    let bgTint: Color
    let hoverTint: Color
    let destructive: Bool
    let hoverOpacity: Double
    @State private var hovered = false

    var body: some View {
        let active = hovered || configuration.isPressed
        let bg: Color = destructive ? .red : bgTint.opacity(hoverOpacity)
        let fg: Color = active ? hoverTint : tint
        configuration.label
            .foregroundColor(fg)
            .background(RoundedRectangle(cornerRadius: 4).fill(bg).opacity(active ? 1 : 0))
            .contentShape(RoundedRectangle(cornerRadius: 4))
            .onHover { h in withAnimation(.easeInOut(duration: 0.15)) { hovered = h } }
    }
}

/// Active one-off full charge: a battery that fills up on a loop; FullChargeGlow breathes behind the button.
private struct FullChargeActive: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        HStack(spacing: 6) {
            if reduceMotion {
                Image(systemName: "battery.100.bolt").frame(width: 22, alignment: .leading)
            } else {
                TimelineView(.periodic(from: .now, by: 0.5)) { t in
                    let level = ["battery.25", "battery.50", "battery.75", "battery.100.bolt"]
                    Image(systemName: level[Int(t.date.timeIntervalSinceReferenceDate * 2) % level.count])
                        .frame(width: 22, alignment: .leading)
                }
            }
            Text("Full charge").fontWeight(.bold).lineLimit(1)
        }
        .foregroundColor(.green)
    }
}

private struct FullChargeGlow: View {
    @State private var glow = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        RoundedRectangle(cornerRadius: 4).fill(Color.green.opacity(reduceMotion ? 0.18 : glow ? 0.28 : 0.08))
            .onAppear {
                guard !reduceMotion else { return }
                withAnimation(.easeInOut(duration: 1.2).repeatForever(autoreverses: true)) { glow = true }
            }
    }
}

extension View {
    func panelStyle() -> some View {
        background(RoundedRectangle(cornerRadius: 8).fill(Color(red: 17/255, green: 17/255, blue: 17/255).opacity(0.3)))
            .overlay(RoundedRectangle(cornerRadius: 8).stroke(Color(red: 17/255, green: 17/255, blue: 17/255).opacity(0.2), lineWidth: 0.5))
    }
}

struct VisualEffectView: NSViewRepresentable {
    let material: NSVisualEffectView.Material
    let blendingMode: NSVisualEffectView.BlendingMode

    func makeNSView(context: Context) -> NSVisualEffectView {
        let v = NSVisualEffectView()
        v.material = material
        v.blendingMode = blendingMode
        v.state = .active
        return v
    }

    func updateNSView(_ v: NSVisualEffectView, context: Context) {
        v.material = material
        v.blendingMode = blendingMode
    }
}

/// Modal confirmation; the first button is the destructive-looking default action.
@MainActor func confirm(_ title: String, _ text: String, button: String) -> Bool {
    NSApp.activate(ignoringOtherApps: true)   // accessory app: the alert would open behind other windows
    let a = NSAlert()
    a.alertStyle = .warning
    a.messageText = title
    a.informativeText = text
    a.addButton(withTitle: button)
    a.addButton(withTitle: "Cancel")
    return a.runModal() == .alertFirstButtonReturn
}

/// Router setup form, shared by the first-run popover and Settings -> Router.
struct SetupForm: View {
    @ObservedObject var router: Router
    @State private var hostDraft = ""
    @State private var password = ""

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(router.scriptOutdated ? "Router update needed" : "Router setup").font(.system(size: 13, weight: .semibold))
            Text(router.scriptOutdated
                 ? "This version of the app comes with a newer router script. Press Update to install it; the saved admin password is used unless you enter one."
                 : "Enter your router admin password. The app installs the charge limit on the router and a key that can only change the charge limit.")
                .font(.system(size: 11)).foregroundColor(.secondary).fixedSize(horizontal: false, vertical: true)
            Text("Router address").font(.system(size: 11)).foregroundColor(.secondary)
            TextField("192.168.8.1", text: $hostDraft).textFieldStyle(.roundedBorder).font(.system(size: 12)).onSubmit(submit)
            Text("Admin password").font(.system(size: 11)).foregroundColor(.secondary)
            SecureField("Password", text: $password).textFieldStyle(.roundedBorder).font(.system(size: 12)).onSubmit(submit)
            if let m = router.setupMessage { Text(m).font(.system(size: 11)).foregroundColor(.secondary) }
            if let e = router.setupError {
                Text(e).font(.system(size: 11)).foregroundColor(.orange).fixedSize(horizontal: false, vertical: true)
            }
            HStack(spacing: 4) {
                // An outdated script must be updated: no way back to the controls.
                if FileManager.default.fileExists(atPath: keyURL.path), !router.scriptOutdated {
                    Button { router.needsSetup = false } label: {
                        Text("Cancel").font(.system(size: 12)).padding(.horizontal, 8).padding(.vertical, 4).frame(maxWidth: .infinity, minHeight: 28)
                    }
                    .buttonStyle(MenuBarButtonStyle(tint: .secondary))
                    .disabled(router.busy)
                }
                if router.hostKeyChanged {
                    Button { router.trustNewRouter(host: hostDraft) } label: {
                        Text("Trust new router").font(.system(size: 12)).padding(.horizontal, 8).padding(.vertical, 4).frame(maxWidth: .infinity, minHeight: 28)
                    }
                    .buttonStyle(MenuBarButtonStyle(tint: .orange))
                    .disabled(router.busy)
                }
                Button(action: submit) {
                    Text(router.scriptOutdated ? "Update" : "Set up").font(.system(size: 12, weight: .semibold)).padding(.horizontal, 8).padding(.vertical, 4).frame(maxWidth: .infinity, minHeight: 28)
                }
                .buttonStyle(MenuBarButtonStyle(tint: .white))
                .disabled(router.busy)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .onAppear { hostDraft = router.host }
    }

    private func submit() {
        guard !router.busy else { return }   // Return works while the button is disabled
        Task {
            await router.setup(host: hostDraft, password: password)
            if !router.needsSetup { password = "" }
        }
    }
}

// MARK: - Settings window

private struct SettingsSection<Content: View>: View {
    let title: String
    var footer: String?
    @ViewBuilder let content: () -> Content

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(title).font(.system(size: 12, weight: .semibold))
            content()
            if let footer {
                Text(footer).font(.system(size: 10)).foregroundColor(.secondary).fixedSize(horizontal: false, vertical: true)
            }
        }
        .padding(16).frame(maxWidth: .infinity, alignment: .leading).panelStyle()
    }
}

private struct SettingsToggle: View {
    let title: String
    @Binding var isOn: Bool
    var note: String?

    var body: some View {
        HStack(alignment: .firstTextBaseline) {
            VStack(alignment: .leading, spacing: 2) {
                Text(title).font(.system(size: 12))
                if let note { Text(note).font(.system(size: 10)).foregroundColor(.secondary) }
            }
            Spacer()
            Toggle(title, isOn: $isOn).labelsHidden().toggleStyle(.switch).controlSize(.small)
        }
    }
}

private struct SettingsTab<Content: View>: View {
    @ViewBuilder let content: () -> Content

    var body: some View {
        VStack(spacing: 12, content: content).padding(16)
    }
}

private struct PopoverSettings: View {
    @AppStorage("showStatus") private var showStatus = true
    @AppStorage("detailedInfo") private var detailed = false
    @AppStorage("showLimit") private var showLimit = true
    @AppStorage("showData") private var showData = true
    @AppStorage("showSpeed") private var showSpeed = true
    @AppStorage("showTop") private var showTop = true
    @AppStorage("showTemp") private var showTemp = true

    var body: some View {
        SettingsTab {
            SettingsSection(title: "Sections", footer: "Choose what the popover shows. Turning data usage off also stops the router data requests.") {
                SettingsToggle(title: "Battery & signal status", isOn: $showStatus)
                SettingsToggle(title: "Detailed info", isOn: $detailed, note: "Shows raw values instead of the plain-language summary.")
                    .disabled(!showStatus)
                SettingsToggle(title: "Temperatures", isOn: $showTemp)
                SettingsToggle(title: "Charge limit controls", isOn: $showLimit)
                SettingsToggle(title: "Data usage", isOn: $showData)
                SettingsToggle(title: "Live speed", isOn: $showSpeed).disabled(!showData)
                SettingsToggle(title: "Top devices", isOn: $showTop).disabled(!showData)
            }
        }
    }
}

private struct BarDrop: DropDelegate {
    @Binding var targeted: Bool
    var onHover: (CGFloat) -> Void = { _ in }
    var onExit: () -> Void = {}
    let onDrop: () -> Bool
    func dropEntered(info: DropInfo) { targeted = true; onHover(info.location.x) }
    func dropExited(info: DropInfo) { targeted = false; onExit() }
    func dropUpdated(info: DropInfo) -> DropProposal? { onHover(info.location.x); return DropProposal(operation: .move) }
    func performDrop(info: DropInfo) -> Bool { targeted = false; return onDrop() }
}

private struct MenuBarSettings: View {
    @ObservedObject var router: Router
    @AppStorage("showData") private var showData = true
    @AppStorage("barOrder") private var raw: String?   // nil until first edit: then the order is migrated from the old keys
    @AppStorage("barBattery") private var barBattery = BatteryMode.low
    // The drag payload is a plain string for the system; the item itself travels here so the drop needs no async loading.
    @State private var dragging: BarItem?
    @State private var overBar = false
    @State private var overPalette = false
    @State private var preview: [BarItem]?   // live order while dragging over the bar

    private var order: [BarItem] { raw.map(parseBarOrder) ?? loadBarOrder() }
    private var values: BarValues {
        BarValues(type: router.signal.type ?? "5G",
                  signal: router.signalChecked ? signalSymbol(router.signal, failed: router.signalError != nil) : ("cellularbars", 0.75),
                  battery: router.battery ?? 64, warn: max(router.dataWarn, 1),
                  batteryTemp: router.batteryTemp ?? 32, cpuTemp: router.cpuTemp ?? 39)
    }

    private func set(_ o: [BarItem]) {
        raw = o.map(\.rawValue).joined(separator: ",")
        if o.contains(.battery) && barBattery == .never { barBattery = .low }
    }

    /// Slots the dragged item before every other item whose center is right of the cursor, so the others slide aside live.
    /// Centers come from the current layout, which gives hysteresis: wide and narrow items don't flip back and forth.
    private func hover(_ x: CGFloat, _ mids: [BarItem: CGFloat]) {
        guard let d = dragging else { return }
        let shown = preview ?? order
        var o = shown.filter { $0 != d }
        o.insert(d, at: o.filter { (mids[$0] ?? 0) < x }.count)
        if o != shown { withAnimation(.easeInOut(duration: 0.2)) { preview = o } }
    }

    private func place() -> Bool {
        guard let d = dragging else { return false }
        set(preview ?? (order.contains(d) ? order : order + [d]))
        preview = nil; dragging = nil
        return true
    }

    private func take() -> Bool {
        guard let d = dragging else { return false }
        preview = nil; dragging = nil
        set(order.filter { $0 != d })
        return true
    }

    var body: some View {
        let gap: CGFloat = 8, pad: CGFloat = 10
        let shown = preview ?? order
        let imgs = shown.map { barImage([$0], values, mockup: true) }
        var mids: [BarItem: CGFloat] = [:], x = pad
        for (item, i) in zip(shown, imgs) { mids[item] = x + i.size.width / 2; x += i.size.width + gap }
        let free = BarItem.allCases.filter { !order.contains($0) && ($0 != .warn || showData) }
        return SettingsTab {
            SettingsSection(title: "Menu bar", footer: "With nothing to show, the app logo is used so the icon stays clickable. Right-click an item to remove it.") {
                HStack(spacing: gap) {
                    if shown.isEmpty {
                        Image(nsImage: barImage([], values, mockup: true))
                        Text("Drag items here").font(.system(size: 11)).foregroundColor(.white.opacity(0.5))
                    }
                    ForEach(Array(zip(shown, imgs)), id: \.0) { item, img in
                        Image(nsImage: img)
                            .onDrag { dragging = item; return NSItemProvider(object: item.rawValue as NSString) }
                            .contextMenu { Button("Remove from menu bar") { set(order.filter { $0 != item }) } }
                    }
                    Spacer(minLength: 0)
                }
                .padding(.horizontal, pad).frame(maxWidth: .infinity, minHeight: 30, maxHeight: 30, alignment: .leading)
                .background(RoundedRectangle(cornerRadius: 8).fill(Color(white: 0.1)))
                .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(overBar ? Color.accentColor : Color.white.opacity(0.15), lineWidth: overBar ? 2 : 0.5))
                .onDrop(of: [.plainText], delegate: BarDrop(targeted: $overBar, onHover: { hover($0, mids) },
                                                            onExit: { withAnimation(.easeInOut(duration: 0.2)) { preview = nil } }, onDrop: place))
                if order.contains(.battery) {
                    HStack {
                        Text("Battery icon").font(.system(size: 12))
                        Spacer()
                        Picker("Battery icon", selection: $barBattery) {
                            Text("Below 35 %").tag(BatteryMode.low)
                            Text("Always").tag(BatteryMode.always)
                        }
                        .labelsHidden().pickerStyle(.menu).fixedSize()
                    }
                }
            }
            SettingsSection(title: "Drag items into the menu bar", footer: "The data limit warning is orange from 80 %, red at 100 % of the data limit.") {
                if free.isEmpty {
                    Text("Every item is in the menu bar.").font(.system(size: 11)).foregroundColor(.secondary)
                } else {
                    LazyVGrid(columns: [GridItem(.adaptive(minimum: 150), alignment: .leading)], alignment: .leading, spacing: 8) {
                        ForEach(free, id: \.self) { item in
                            Label(item.title, systemImage: item.symbol)
                                .font(.system(size: 12)).padding(.horizontal, 10).padding(.vertical, 5)
                                .background(Capsule().fill(Color.primary.opacity(0.08)))
                                .onDrag { dragging = item; return NSItemProvider(object: item.rawValue as NSString) }
                                .contextMenu { Button("Add to menu bar") { set(order + [item]) } }
                        }
                    }
                }
            }
            .overlay(RoundedRectangle(cornerRadius: 10).strokeBorder(Color.accentColor, lineWidth: overPalette ? 2 : 0))
            .onDrop(of: [.plainText], delegate: BarDrop(targeted: $overPalette, onDrop: take))
        }
    }
}

private struct SpeedTestSettings: View {
    @ObservedObject var speedTest: SpeedTest

    var body: some View {
        SettingsTab {
            SettingsSection(title: "Speed test", footer: "Runs macOS's networkQuality on this Mac, so it measures the Mac's Wi-Fi plus the 5G link. Uses data – a 5G test can use several hundred MB.") {
                if speedTest.running {
                    HStack {
                        ProgressView().scaleEffect(0.55).frame(width: 16, height: 16)
                        Text("Testing…").font(.system(size: 12)).foregroundColor(.secondary)
                        Spacer()
                        Button { speedTest.cancel() } label: {
                            Text("Cancel").font(.system(size: 12)).padding(.horizontal, 8).padding(.vertical, 4).frame(minHeight: 28)
                        }
                        .buttonStyle(MenuBarButtonStyle(tint: .secondary))
                    }
                } else {
                    Button { speedTest.start() } label: {
                        Label("Speed test", systemImage: "speedometer").font(.system(size: 12))
                            .padding(.horizontal, 8).padding(.vertical, 4).frame(maxWidth: .infinity, minHeight: 28)
                    }
                    .buttonStyle(MenuBarButtonStyle(tint: .white))
                }
                if let r = speedTest.result {
                    let age = Date().timeIntervalSince(r.at)
                    let when = age < 10 ? "just now" : RelativeDateTimeFormatter().localizedString(for: r.at, relativeTo: Date())
                    Text("\(r.value.text) · \(when)").font(.system(size: 12))
                }
                if let e = speedTest.error {
                    Text(e).font(.system(size: 11)).foregroundColor(.orange).lineLimit(3).fixedSize(horizontal: false, vertical: true)
                }
            }
        }
    }
}

private struct RouterSettings: View {
    @ObservedObject var router: Router

    var body: some View {
        SettingsTab {
            if router.needsSetup {
                SettingsSection(title: "Router") { SetupForm(router: router) }
            } else {
                SettingsSection(title: "Router", footer: "Setup installs the charge limit script on the router and a key that can only change the charge limit.") {
                    HStack {
                        Text("Address").font(.system(size: 12)).foregroundColor(.secondary)
                        Spacer()
                        Text(router.host.isEmpty ? "?" : router.host).font(.system(size: 12))
                    }
                    HStack {
                        Text("Fingerprint").font(.system(size: 12)).foregroundColor(.secondary)
                        Spacer()
                        // Public by design (the router sends it on every SSH connection); the "?" means no SSH connection has pinned it yet.
                        Text((try? String(contentsOf: knownHostsURL, encoding: .utf8)).flatMap { hostKeyFingerprint($0, host: router.host) } ?? "?")
                            .font(.system(size: 10, design: .monospaced)).lineLimit(1).truncationMode(.middle).textSelection(.enabled)
                    }
                    Button { router.beginSetup() } label: {
                        Text("Run setup again…").font(.system(size: 12))
                            .padding(.horizontal, 8).padding(.vertical, 4).frame(maxWidth: .infinity, minHeight: 28)
                    }
                    .buttonStyle(MenuBarButtonStyle(tint: .white))
                    Button {
                        guard confirm("Remove from the router?", "Releases any charge limit and deletes the script and this Mac's key from the router. The router charges normally again, and this Mac forgets it.", button: "Remove") else { return }
                        Task { await router.removeFromRouter() }
                    } label: {
                        Text("Remove from router…").font(.system(size: 12))
                            .padding(.horizontal, 8).padding(.vertical, 4).frame(maxWidth: .infinity, minHeight: 28)
                    }
                    .buttonStyle(MenuBarButtonStyle(tint: .orange))
                    .disabled(router.busy)
                }
                SettingsSection(title: "Battery", footer: "Off by default. Needs the router script from this version: run setup again if the switch has no effect.") {
                    SettingsToggle(
                        title: "Drain to the limit when plugged in",
                        isOn: Binding(
                            get: { router.status?.drainOn ?? false },
                            set: { on in
                                guard !on || confirm("Turn drain mode on?", """
                                    While plugged in above the limit, the router is cut off from the charger and runs only from its battery until it drops to the limit. A power bank connected to it may switch off.

                                    The router reconnects the charger by itself at 20 % / 3600 mV, or when it is unplugged.
                                    """, button: "Turn On") else { return }
                                Task { await router.run(["drain", on ? "on" : "off"]) }
                            }),
                        note: "Above the limit, the router runs on its battery until it's down to the limit, instead of holding the higher charge.")
                        .disabled(router.busy || router.status == nil)
                    if let e = router.error {
                        Text(e).font(.system(size: 10)).foregroundColor(.orange).fixedSize(horizontal: false, vertical: true)
                    }
                }
            }
        }
    }
}

private struct GeneralSettings: View {
    let updater: SPUUpdater
    @State private var autoCheck: Bool
    @State private var launchAtLogin = false
    @State private var loginError: String?
    init(updater: SPUUpdater) {
        self.updater = updater
        _autoCheck = State(initialValue: updater.automaticallyChecksForUpdates)
    }

    var body: some View {
        SettingsTab {
            SettingsSection(title: "Startup") {
                // A plain Binding, not onChange: writing back the real status must not register/unregister again.
                SettingsToggle(title: "Launch at login", isOn: Binding(get: { launchAtLogin }, set: setLaunchAtLogin))
                if let loginError {
                    HStack {
                        Text(loginError).font(.system(size: 10)).foregroundColor(.orange).fixedSize(horizontal: false, vertical: true)
                        Spacer()
                        Button("Open Login Items") { SMAppService.openSystemSettingsLoginItems() }.controlSize(.small)
                    }
                }
            }
            SettingsSection(title: "Updates", footer: "New versions come from the app's GitHub releases.") {
                SettingsToggle(title: "Check for updates automatically", isOn: $autoCheck)
                    .onChange(of: autoCheck) { updater.automaticallyChecksForUpdates = $1 }
                Button("Check for Updates…") {
                    NSApp.activate(ignoringOtherApps: true)   // accessory app: Sparkle's window would open behind others
                    updater.checkForUpdates()
                }
                .controlSize(.small)
            }
        }
        // The window is reused and the user may change Login Items in System Settings meanwhile.
        .onAppear { readLoginStatus(error: nil) }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in readLoginStatus(error: nil) }
    }

    private func setLaunchAtLogin(_ on: Bool) {
        let app = SMAppService.mainApp
        do {
            if on { try app.register() } else { try app.unregister() }
            readLoginStatus(error: nil)
        } catch {
            readLoginStatus(error: "Could not change the login item: \(error.localizedDescription)")
        }
    }

    /// Switched off in System Settings, the item needs the user's approval there to run again: shown as on, with a hint.
    private func readLoginStatus(error: String?) {
        let status = SMAppService.mainApp.status
        launchAtLogin = status == .enabled || status == .requiresApproval
        loginError = error ?? (status == .requiresApproval ? "Allow M7 Manager in System Settings → General → Login Items." : nil)
    }
}

private struct AboutSettings: View {
    private var version: String {
        Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "dev"
    }

    var body: some View {
        SettingsTab {
            SettingsSection(title: "About") {
                HStack(spacing: 12) {
                    Image(nsImage: NSApp.applicationIconImage).resizable().frame(width: 56, height: 56)
                    VStack(alignment: .leading, spacing: 2) {
                        Text("M7 Manager").font(.system(size: 14, weight: .semibold))
                        Text("Version \(version)").font(.system(size: 11)).foregroundColor(.secondary)
                        HStack(spacing: 3) {
                            Text("by").foregroundColor(.secondary)
                            Link("artywal.com", destination: URL(string: "https://artywal.com")!)
                        }
                        .font(.system(size: 11))
                    }
                }
                Text("Menu bar app for the GL.iNet Mudi 7: charge limit, signal, data usage, live speed and a speed test.")
                    .font(.system(size: 12)).fixedSize(horizontal: false, vertical: true)
                HStack(spacing: 16) {
                    Link("GitHub", destination: URL(string: "https://github.com/manatactical/m7-manager")!)
                    Link("Ko-fi", destination: URL(string: "https://ko-fi.com/artywal")!)
                }
                .font(.system(size: 12))
            }
        }
    }
}

/// Icon + text with less space than the default label style.
private struct TightLabel: LabelStyle {
    func makeBody(configuration: Configuration) -> some View { HStack(spacing: 3) { configuration.icon; configuration.title } }
}

/// Ring that empties over 3 s; a new `id` restarts it.
private struct PeekCountdown: View {
    @State private var left: CGFloat = 1
    var body: some View {
        ZStack {
            Circle().stroke(Color.secondary.opacity(0.25), lineWidth: 2)
            Circle().trim(from: 0, to: left).stroke(Color.secondary, style: StrokeStyle(lineWidth: 2, lineCap: .round))
                .rotationEffect(.degrees(-90))
        }
        .frame(width: 12, height: 12)
        .onAppear { withAnimation(.linear(duration: 3)) { left = 0 } }
    }
}

struct MenuView: View {
    @ObservedObject var router: Router
    @AppStorage("showData") private var showData = true
    @AppStorage("detailedInfo") private var detailed = false
    @AppStorage("showStatus") private var showStatus = true
    @AppStorage("showLimit") private var showLimit = true
    @AppStorage("showSpeed") private var showSpeed = true
    @AppStorage("showTop") private var showTop = true
    @AppStorage("showTemp") private var showTemp = true
    @State private var peek = 0                    // >0 while a double-click shows the detailed panel; bumped per click so only the last timer ends it
    let openSettings: () -> Void
    let onHeight: (CGFloat) -> Void
    static let width: CGFloat = 340
    static let coffee = Color(red: 196 / 255, green: 152 / 255, blue: 104 / 255)

    private func row(_ label: String, _ value: String?, color: Color = .primary) -> some View {
        HStack {
            Text(label).font(.system(size: 12)).foregroundColor(.secondary)
            Spacer()
            Text(value ?? "?").font(.system(size: 12)).lineLimit(1).foregroundColor(color)
        }
        .padding(.horizontal, 12).padding(.vertical, 4)
    }

    private var header: some View {
        HStack {
            HStack(spacing: 4) {
                Image(nsImage: NSApp.applicationIconImage).resizable().interpolation(.high).frame(width: 22, height: 22)
                Text("M7 Manager").font(.system(size: 13, weight: .semibold))
            }
            let state = router.offline || router.status == nil ? "Not connected" : router.error != nil ? "Problem" : "Connected"
            Circle()
                .fill(state == "Connected" ? Color(red: 0.45, green: 0.9, blue: 0.25) : Color(red: 0.9, green: 0.2, blue: 0.2))
                .frame(width: 8, height: 8).padding(.leading, 6)
                .accessibilityHidden(true)
            Text(state).font(.system(size: 10)).foregroundColor(.secondary).lineLimit(1)
            Spacer()
            if router.busy { ProgressView().scaleEffect(0.55).frame(width: 16, height: 16) }
            if peek > 0 { PeekCountdown().id(peek).help("Details shown for 3 s") }
            if !detailed && showStatus && !router.needsSetup && !router.scriptOutdated {
                Button(action: showPeek) {
                    Image(systemName: "info.circle").font(.system(size: 12))
                        .padding(.horizontal, 8).padding(.vertical, 4).frame(minHeight: 28)
                }
                .buttonStyle(MenuBarButtonStyle())
                .help("Show details for 3 s")
                .accessibilityLabel("Show details")
            }
            Button { Task { await router.refresh() } } label: {
                Image(systemName: "arrow.clockwise").font(.system(size: 12))
                    .padding(.horizontal, 8).padding(.vertical, 4).frame(minHeight: 28)
            }
            .buttonStyle(MenuBarButtonStyle())
            .help("Refresh")
            .accessibilityLabel("Refresh")
        }
        .padding(.horizontal, 14).padding(.vertical, 10)
    }

    /// Simple panel; a double-click shows the detailed one for 3 s, with a countdown ring next to Refresh.
    private var infoPanel: some View {
        Group {
            if detailed { statusPanel }
            else if peek > 0 {
                statusPanel
            } else { simplePanel }
        }
        .contentShape(Rectangle())
        .onTapGesture(count: 2) { showPeek() }
        .help(detailed ? "" : "Double-click for details")
    }

    private func showPeek() {
        guard !detailed else { return }
        peek += 1
        let token = peek
        Task { @MainActor in
            try? await Task.sleep(nanoseconds: 3_000_000_000)
            if peek == token { peek = 0 }
        }
    }

    /// Plain-language summary of the same data the detailed panel shows.
    private var simplePanel: some View {
        let s = router.status
        let g = router.signal
        let state: String? = s.flatMap { s in
            guard let online = s.online else { return nil }
            // Draining cuts the charger input, so the router reports online=0 while the cable is still in.
            if s.draining { return s.limitGUI.map { "Draining to \($0) %" } ?? "Draining" }
            if !online { return "On battery" }
            if s.fullCharge { return "Charging to 100 %" }
            if let c = s.currentMA, c > 0 { return "Charging" }
            return s.limitGUI.map { "Held at \($0) %" } ?? "Plugged in"
        }
        let limit = s?.limitGUI.map { "\($0) %" } ?? (s?.limitOff == true ? "Off" : s?.armedNotRunning == true ? "Not running" : nil)
        let noService = router.signalChecked && router.signalError == nil && (g.tier?.level ?? 0) == 0
        let signal = router.signalError != nil ? "Unavailable" : noService ? "No service"
            : g.tier.map { t in g.type.map { "\(t.name) · \($0)" } ?? t.name }
        return VStack(spacing: 0) {
            row("Battery", router.battery.map { "\($0) %" })
            Divider().padding(.horizontal, 12).opacity(0.4)
            row("Status", state, color: state?.hasPrefix("Charging") == true ? .green : .primary)
            Divider().padding(.horizontal, 12).opacity(0.4)
            row("Charge limit", limit, color: s?.armedNotRunning == true ? .orange : .primary)
            Divider().padding(.horizontal, 12).opacity(0.4)
            row("Signal", signal, color: router.signalError != nil ? .red : noService ? .orange : .primary)
            if showTemp {
                Divider().padding(.horizontal, 12).opacity(0.4)
                HStack(spacing: 10) {
                    Text("Temperature").font(.system(size: 12)).foregroundColor(.secondary)
                    Spacer()
                    if router.batteryTemp == nil && router.cpuTemp == nil { Text("?") }
                    // Symbols instead of names; each value carries its own heat color.
                    if let t = router.batteryTemp {
                        Label("\(t) °C", systemImage: "battery.75percent").foregroundColor(heatColor(batteryHeat(t)))
                            .accessibilityLabel("Battery \(t) °C")
                    }
                    if let t = router.cpuTemp {
                        Label("\(t) °C", systemImage: "cpu").foregroundColor(heatColor(cpuHeat(t)))
                            .accessibilityLabel("CPU \(t) °C")
                    }
                }
                .font(.system(size: 12)).labelStyle(TightLabel()).lineLimit(1)
                .padding(.horizontal, 12).padding(.vertical, 4)
            }
        }
        .padding(.vertical, 6).panelStyle().padding(.horizontal, 12)
    }

    private var statusPanel: some View {
        let s = router.status
        let g = router.signal
        let n = { (v: Int?) in v.map(String.init) ?? "?" }
        return VStack(spacing: 0) {
            row("Limit", s?.limit)
            Divider().padding(.horizontal, 12).opacity(0.4)
            row("Capacity", s.flatMap { s in s.gauge.flatMap { g in s.gui.map { "\(g) % gauge / ~\($0) % GUI" } } })
            Divider().padding(.horizontal, 12).opacity(0.4)
            row("Charger", s?.online.map { $0 ? "online" : "offline" })
            Divider().padding(.horizontal, 12).opacity(0.4)
            row("Current", s?.currentMA.map { "\($0) mA" })
            Divider().padding(.horizontal, 12).opacity(0.4)
            row("Signal", "\(g.tier?.name ?? "?") (RSRP \(n(g.rsrp)) dBm, RSRQ \(n(g.rsrq)) dB)")
            Divider().padding(.horizontal, 12).opacity(0.4)
            row("Network", router.signalError ?? g.network)
            if showTemp {
                Divider().padding(.horizontal, 12).opacity(0.4)
                row("Battery temp", router.batteryTemp.map { "\($0) °C" }, color: heatColor(batteryHeat(router.batteryTemp)))
                Divider().padding(.horizontal, 12).opacity(0.4)
                row("CPU temp", router.cpuTemp.map { "\($0) °C" }, color: heatColor(cpuHeat(router.cpuTemp)))
            }
        }
        .padding(.vertical, 6).panelStyle().padding(.horizontal, 12)
    }

    private var limitPanel: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Charge limit (GUI %)").font(.system(size: 11)).foregroundColor(.secondary)
            HStack(spacing: 4) {
                ForEach(presets, id: \.self) { n in
                    let selected = guiRoundTrip(n) == router.status?.limitGUI
                    Button { Task { await router.run(["on", "\(n)", "gui"]) } } label: {
                        Text("\(n)%").font(.system(size: 12, weight: selected ? .bold : .regular)).frame(maxWidth: .infinity).padding(.vertical, 6)
                    }
                    .buttonStyle(MenuBarButtonStyle(tint: selected ? .white : .secondary))
                    .background(RoundedRectangle(cornerRadius: 4).fill(Color.accentColor.opacity(selected ? 0.2 : 0)))
                }
            }
            Divider().opacity(0.4)
            HStack(spacing: 4) {
                let noLimit = router.status?.limitOff == true
                let full = router.status?.fullCharge == true
                Button { Task { await router.run(["off"]) } } label: {
                    Label(noLimit ? "No limit" : "Release limit", systemImage: noLimit ? "lock.open.fill" : "lock.open")
                        .font(.system(size: 12, weight: noLimit ? .bold : .regular))
                        .padding(.horizontal, 8).padding(.vertical, 4).frame(maxWidth: .infinity, minHeight: 28)
                }
                .buttonStyle(MenuBarButtonStyle(tint: noLimit ? .white : .secondary))
                .background(RoundedRectangle(cornerRadius: 4).fill(Color.accentColor.opacity(noLimit ? 0.2 : 0)))
                Button { Task { await router.run(full ? ["full", "off"] : ["full"]) } } label: {
                    Group {
                        if full { FullChargeActive() } else { Label("Full charge", systemImage: "battery.100.bolt") }
                    }
                    .font(.system(size: 12))
                    .padding(.horizontal, 8).padding(.vertical, 4).frame(maxWidth: .infinity, minHeight: 28)
                    .background { if full { FullChargeGlow() } }
                }
                .buttonStyle(MenuBarButtonStyle(tint: .green))
                .help(full ? "Stop the full charge and keep the limit" : "Charge to 100 % once, then re-arm the limit")
                .disabled(router.status?.limitGUI == nil)
            }
        }
        .padding(12).panelStyle().padding(.horizontal, 12)
        .disabled(router.busy)
    }

    // Data usage and live speed side by side, each half wide (data takes the full width alone).
    private var dataPanel: some View {
        VStack(spacing: 8) {
            HStack(alignment: .top, spacing: 8) {
                VStack(spacing: 0) {
                    if let e = router.dataError {
                        row("Data", e)
                    } else {
                        ForEach(router.data) { l in
                            Label(dataText(l, sim: router.data.count > 1), systemImage: "arrow.up.arrow.down.circle").font(.system(size: 12))
                                .frame(maxWidth: .infinity, alignment: .leading).fixedSize(horizontal: false, vertical: true)
                                .help("Data used")
                                .padding(.horizontal, 12).padding(.vertical, 4)
                        }
                    }
                }
                .padding(.vertical, 6).frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading).panelStyle()
                if showSpeed {
                    HStack(spacing: 8) {
                        if let sp = router.speed {
                            Text("↓ \(formatBits(sp.down * 8))")
                            Text("↑ \(formatBits(sp.up * 8))")
                        } else {
                            Text("—")
                        }
                    }
                    .font(.system(size: 12)).lineLimit(1).minimumScaleFactor(0.8)
                    .help("Live speed: download and upload")
                    .padding(.horizontal, 12).padding(.vertical, 10)
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading).panelStyle()
                }
            }
            .fixedSize(horizontal: false, vertical: true)
            if showTop && !router.top.isEmpty {
                VStack(spacing: 0) {
                    Text("Top devices").font(.system(size: 11)).foregroundColor(.secondary)
                        .frame(maxWidth: .infinity, alignment: .leading).padding(.horizontal, 12).padding(.top, 4)
                    ForEach(router.top, id: \.mac) { c in row(c.name.isEmpty ? c.mac : c.name, formatBytes(c.rx + c.tx)) }
                }
                .padding(.vertical, 6).panelStyle()
            }
        }
        .padding(.horizontal, 12)
    }

    private var settingsButton: some View {
        Button(action: openSettings) {
            Image(systemName: "gearshape").font(.system(size: 12))
                .padding(.horizontal, 8).padding(.vertical, 4).frame(minHeight: 28)
        }
        .buttonStyle(MenuBarButtonStyle())
        .help("Settings")
        .accessibilityLabel("Settings")
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            header
            VStack(spacing: 8) {
                // After an app update the bundled script differs from the router's: setup must run before any control.
                if router.needsSetup || router.scriptOutdated {
                    SetupForm(router: router).padding(12).panelStyle().padding(.horizontal, 12)
                } else {
                    if let e = router.error ?? (router.status?.armedNotRunning == true ? "Limit set but not running — tap a limit to restart" : nil) {
                        HStack(alignment: .top, spacing: 6) {
                            Image(systemName: "exclamationmark.circle.fill").font(.system(size: 12)).foregroundColor(.orange)
                            Text(e).font(.system(size: 11)).foregroundColor(.secondary).lineLimit(3)
                            Spacer(minLength: 0)
                        }
                        .padding(12).panelStyle().padding(.horizontal, 12)
                    }
                    if showStatus { infoPanel }
                    if showLimit { limitPanel }
                    if showData { dataPanel }
                }
            }
            HStack {
                settingsButton
                Button {
                    if let url = URL(string: "https://ko-fi.com/artywal") {
                        NSWorkspace.shared.open(url)
                    }
                } label: {
                    Image(systemName: "cup.and.heat.waves.fill")
                        .font(.system(size: 12))
                        .padding(.horizontal, 8)
                        .padding(.vertical, 4)
                        .frame(minHeight: 28)
                }
                .buttonStyle(MenuBarButtonStyle(tint: .secondary, bgTint: .secondary, hoverTint: Self.coffee))
                .padding(.leading, 8)
                .help("Buy me a coffee")
                Spacer()
                Button { NSApplication.shared.terminate(nil) } label: {
                    Label("Quit", systemImage: "power").font(.system(size: 12))
                        .padding(.horizontal, 8).padding(.vertical, 4).frame(minHeight: 28)
                }
                .buttonStyle(MenuBarButtonStyle(destructive: true))
            }
            .padding(.horizontal, 14).padding(.vertical, 12)
        }
        .frame(width: Self.width)
        .fixedSize(horizontal: false, vertical: true)
        .background(GeometryReader { g in
            Color.clear.onAppear { onHeight(g.size.height) }.onChange(of: g.size.height) { onHeight($1) }
        })
        .background(VisualEffectView(material: .popover, blendingMode: .behindWindow))
        .clipShape(RoundedRectangle(cornerRadius: 10))
        .overlay(RoundedRectangle(cornerRadius: 10).strokeBorder(Color.white.opacity(0.1), lineWidth: 0.5))
    }
}

enum BatteryMode: String { case never, low, always }

enum BarItem: String, CaseIterable {
    case badge, signal, battery, percent, warn, batteryTemp = "btemp", cpuTemp = "ctemp"
    var title: String {
        switch self {
        case .badge: return "Network type badge"
        case .signal: return "Signal bars"
        case .battery: return "Battery icon"
        case .percent: return "Battery percentage"
        case .warn: return "Data limit warning"
        case .batteryTemp: return "Battery temperature"
        case .cpuTemp: return "CPU temperature"
        }
    }
    var symbol: String {
        switch self {
        case .badge: return "network"
        case .signal: return "cellularbars"
        case .battery: return "battery.75"
        case .percent: return "percent"
        case .warn: return "exclamationmark.circle"
        case .batteryTemp: return "battery.75percent"
        case .cpuTemp: return "cpu"
        }
    }
}

/// "badge,signal" -> items; unknown ids and repeats are dropped.
func parseBarOrder(_ s: String) -> [BarItem] {
    var seen: [BarItem] = []
    for i in s.split(separator: ",").compactMap({ BarItem(rawValue: String($0)) }) where !seen.contains(i) { seen.append(i) }
    return seen
}

/// The order for users from before barOrder existed, built from the old on/off keys (same drawing order as before).
func migratedBarOrder(badge: Bool, signal: Bool, mode: BatteryMode, percent: Bool, warn: Bool) -> [BarItem] {
    [(BarItem.badge, badge), (.signal, signal), (.battery, mode != .never), (.warn, warn), (.percent, percent)].filter(\.1).map(\.0)
}

func loadBarOrder(_ ud: UserDefaults = .standard) -> [BarItem] {
    if let s = ud.string(forKey: "barOrder") { return parseBarOrder(s) }
    func flag(_ k: String, _ d: Bool) -> Bool { ud.object(forKey: k) as? Bool ?? d }
    return migratedBarOrder(badge: flag("barBadge", true), signal: flag("barSignal", true),
                            mode: BatteryMode(rawValue: ud.string(forKey: "barBattery") ?? "") ?? .low,
                            percent: flag("barPercent", false), warn: flag("warnData", true))
}

/// Which of the chosen items have something to show right now, in bar order. Empty means: draw the app logo.
func barItems(order: [BarItem], mode: BatteryMode, battery: Int?, hasType: Bool, warn: Int,
              batteryTemp: Int? = nil, cpuTemp: Int? = nil, charging: Bool = false) -> [BarItem] {
    order.filter {
        switch $0 {
        case .badge: return hasType
        case .signal: return true
        case .battery: return mode == .always || (mode != .never && charging) || (mode == .low && (battery.map { $0 < 35 } ?? false))
        case .percent: return battery != nil
        case .warn: return warn > 0
        case .batteryTemp: return batteryTemp != nil
        case .cpuTemp: return cpuTemp != nil
        }
    }
}

struct BarValues: Equatable {
    var type: String?
    var signal: (name: String, value: Double?)   // see signalSymbol
    var battery: Int?
    var warn: Int       // 0 none, 1 orange, 2 red
    var batteryTemp: Int?
    var cpuTemp: Int?
    var chargeFrame: Int?   // while charging: animation step, the battery glyph fills up in a loop

    // Written out because a tuple cannot conform to Equatable.
    static func == (a: BarValues, b: BarValues) -> Bool {
        a.type == b.type && a.signal == b.signal && a.battery == b.battery && a.warn == b.warn
            && a.batteryTemp == b.batteryTemp && a.cpuTemp == b.cpuTemp && a.chargeFrame == b.chargeFrame
    }
}

/// What VoiceOver reads for the menu bar item, whichever items it shows.
func statusLabel(battery: Int?, charging: Bool, signal: Signal, signalFailed: Bool, offline: Bool) -> String {
    if offline { return "M7 Manager, router offline" }
    var parts = ["M7 Manager"]
    if let battery { parts.append("battery \(battery) %") }
    if charging { parts.append("charging") }
    if signalFailed {
        parts.append("signal unavailable")
    } else if let t = signal.tier {
        parts.append(t.level > 0 ? "signal " + [t.name, signal.type].compactMap { $0 }.joined(separator: " ") : "no service")
    }
    return parts.joined(separator: ", ")
}

/// The menu bar draws only one Image per item, so the items are composited into one image. `mockup` draws white, never a template.
@MainActor func barImage(_ items: [BarItem], _ v: BarValues, mockup: Bool = false) -> NSImage {
    let lowBattery = items.contains(.battery) && (v.battery.map { $0 < 35 } ?? false)
    let warn = items.contains(.warn) ? v.warn : 0
    // Colored glyphs can't be a template, so then the rest is drawn in labelColor.
    let bHeat = items.contains(.batteryTemp) ? batteryHeat(v.batteryTemp) : 0
    let cHeat = items.contains(.cpuTemp) ? cpuHeat(v.cpuTemp) : 0
    let colored = lowBattery || warn > 0 || bHeat > 0 || cHeat > 0 || (items.contains(.battery) && v.chargeFrame != nil)
    let fg: NSColor = mockup ? .white : colored ? .labelColor : .black
    func symbol(_ name: String, _ color: NSColor, _ value: Double? = nil) -> NSImage {
        let cfg = NSImage.SymbolConfiguration(pointSize: 14, weight: .regular).applying(.init(paletteColors: [color]))
        let i = value.map { NSImage(systemSymbolName: name, variableValue: $0, accessibilityDescription: nil)! }
            ?? NSImage(systemSymbolName: name, accessibilityDescription: nil)!
        return i.withSymbolConfiguration(cfg)!
    }
    func text(_ t: String, _ color: NSColor? = nil) -> NSAttributedString {
        NSAttributedString(string: t, attributes: [.font: NSFont.systemFont(ofSize: 11, weight: .semibold), .foregroundColor: color ?? fg])
    }
    typealias Part = (w: CGFloat, h: CGFloat, draw: (NSRect) -> Void)
    func part(_ t: NSAttributedString) -> Part { (t.size().width, t.size().height, { t.draw(in: $0) }) }
    func part(_ i: NSImage) -> Part { (i.size.width, i.size.height, { i.draw(in: $0) }) }
    var parts: [Part] = []
    for item in items {
        switch item {
        case .badge: if let t = v.type { parts.append(part(text(t))) }
        case .signal: parts.append(part(symbol(v.signal.name, fg, v.signal.value)))
        case .battery:
            parts.append(part(symbol(v.chargeFrame.map { chargingIcon(v.battery, $0) } ?? batteryIcon(v.battery),
                                     v.chargeFrame != nil ? .systemGreen : lowBattery ? .systemOrange : fg)))
        // The most severe state wins: red at 100 %, orange from 80 %.
        case .warn: if warn > 0 { parts.append(part(symbol("exclamationmark.circle.fill", warn == 2 ? .systemRed : .systemOrange))) }
        case .percent: if let b = v.battery { parts.append(part(text("\(b)%"))) }
        case .batteryTemp, .cpuTemp:
            let battery = item == .batteryTemp, t = battery ? v.batteryTemp : v.cpuTemp, h = battery ? bHeat : cHeat
            if let t {
                let c = heatNSColor(h, fg)
                parts.append(part(symbol(battery ? "battery.75percent" : "cpu", c)))
                parts.append(part(text("\(t)°", c)))
            }
        }
    }
    // Nothing to draw: the app logo (battery outline with a 7), so the item stays visible and clickable.
    if parts.isEmpty {
        parts = [(11, 17, { r in
            fg.setStroke(); fg.setFill()
            let body = NSRect(x: r.minX + 0.75, y: r.minY + 0.75, width: 9.5, height: 14)
            let p = NSBezierPath(roundedRect: body, xRadius: 2.5, yRadius: 2.5)
            p.lineWidth = 1.5; p.stroke()
            NSBezierPath(roundedRect: NSRect(x: r.minX + 3.5, y: r.minY + 14.5, width: 4, height: 2.5), xRadius: 1, yRadius: 1).fill()
            let seven = text("7"), s = seven.size()
            seven.draw(at: NSPoint(x: body.midX - s.width / 2, y: body.midY - s.height / 2))
        })]
    }
    let gap: CGFloat = 4
    let h = parts.map(\.h).max() ?? 0
    let w = parts.map(\.w).reduce(0, +) + gap * CGFloat(max(parts.count - 1, 0))
    let img = NSImage(size: NSSize(width: w, height: h), flipped: false) { _ in
        var x: CGFloat = 0
        for p in parts {
            p.draw(NSRect(x: x, y: (h - p.h) / 2, width: p.w, height: p.h))
            x += p.w + gap
        }
        return true
    }
    img.isTemplate = !colored && !mockup
    return img
}

func batteryIcon(_ gui: Int?) -> String {
    guard let gui else { return "exclamationmark.triangle" }
    switch gui {
    case 88...: return "battery.100"
    case 63...: return "battery.75"
    case 38...: return "battery.50"
    case 13...: return "battery.25"
    default: return "battery.0"
    }
}

/// Charging animation: the glyph blinks between the current level and the next one, so only the segment being charged fills.
func chargingIcon(_ gui: Int?, _ frame: Int) -> String {
    let levels = ["battery.0", "battery.25", "battery.50", "battery.75", "battery.100"]
    let i = levels.firstIndex(of: batteryIcon(gui)) ?? 0
    return levels[frame % 2 == 0 ? i : min(i + 1, 4)]
}

/// Borderless panels can't become key by default; SetupForm needs key status for its text fields.
private final class PopoverPanel: NSPanel {
    override var canBecomeKey: Bool { true }
    override func cancelOperation(_ sender: Any?) { orderOut(nil) }
}

/// Settings tabs whose window height follows the selected tab's content, keeping the title bar in place.
private final class SettingsTabs: NSTabViewController {
    static let width: CGFloat = 520
    private var heights: [String: CGFloat] = [:]   // per tab label, reported by its SwiftUI content

    override func tabView(_ tabView: NSTabView, didSelect item: NSTabViewItem?) {
        super.tabView(tabView, didSelect: item)
        fit()
    }

    func report(_ tab: String, _ h: CGFloat) { heights[tab] = h; fit() }

    func fit() {
        guard let w = view.window, let tab = tabView.selectedTabViewItem?.label, let h = heights[tab] else { return }
        let d = h - view.frame.height   // view = the content area under the toolbar
        guard abs(d) > 0.5 else { return }
        var f = w.frame
        f.size.height += d
        f.origin.y -= d
        w.setFrame(f, display: true, animate: w.isVisible)
    }
}

/// Owns the status item, the popover panel and the Settings window, so the popover can stay up while Settings is open.
@MainActor final class AppController: NSObject, NSApplicationDelegate, NSWindowDelegate {
    let router = Router()
    let speedTest = SpeedTest()
    private let updaterController = SPUStandardUpdaterController(startingUpdater: true, updaterDelegate: nil, userDriverDelegate: nil)
    private let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
    private let panel = PopoverPanel(contentRect: .zero, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: true)
    private var settingsWindow: NSWindow?
    private var contentHeight: CGFloat = 0
    private var cancellables: [AnyCancellable] = []
    private var monitor: Any?
    private var chargeTimer: Timer?
    private var chargeFrame = 0
    private var drawn: Drawn?

    private struct Drawn: Equatable {
        var items: [BarItem]
        var values: BarValues
        var offline: Bool
    }

    /// Shown once, before the user can change anything on the router; Quit leaves it unaccepted for next launch.
    private func acceptDisclaimer() -> Bool {
        let key = "acceptedDisclaimer"
        if UserDefaults.standard.bool(forKey: key) { return true }
        NSApp.activate(ignoringOtherApps: true)   // accessory app: the alert would open behind other windows
        let a = NSAlert()
        a.alertStyle = .warning
        a.messageText = "Use at your own risk"
        a.informativeText = """
            M7 Manager is an unofficial third-party app, not affiliated with GL.iNet. It changes how your Mudi 7 charges its battery.

            The author is not responsible for any damage to the device, its battery or anything else, for data loss, or for a lost warranty. You use it entirely at your own risk.
            """
        a.addButton(withTitle: "I Understand")
        a.addButton(withTitle: "Quit")
        guard a.runModal() == .alertFirstButtonReturn else { return false }
        UserDefaults.standard.set(true, forKey: key)
        return true
    }

    func applicationDidFinishLaunching(_ n: Notification) {
        guard acceptDisclaimer() else { NSApp.terminate(nil); return }
        let host = NSHostingView(rootView: MenuView(
            router: router,
            openSettings: { [weak self] in self?.showSettings() },
            onHeight: { [weak self] h in self?.contentHeight = h; self?.reposition() }))
        contentHeight = host.fittingSize.height
        host.sizingOptions = []   // the panel is sized by reposition(), top-anchored, never by the hosting view
        panel.contentView = host
        panel.level = .statusBar
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = true
        panel.hidesOnDeactivate = false
        panel.collectionBehavior = [.moveToActiveSpace, .fullScreenAuxiliary]

        item.button?.target = self
        item.button?.action = #selector(togglePanel)
        updateLabel()
        // willChange fires before the new value is set, so read it on a later turn.
        router.objectWillChange.sink { [weak self] _ in Task { @MainActor in self?.updateLabel() } }.store(in: &cancellables)
        NotificationCenter.default.publisher(for: UserDefaults.didChangeNotification)
            .sink { [weak self] _ in Task { @MainActor in self?.updateLabel() } }.store(in: &cancellables)

        // KVO covers every way the panel hides (toggle, outside click, Escape, Settings closing).
        panel.publisher(for: \.isVisible).removeDuplicates()
            .sink { [weak self] v in Task { @MainActor in self?.router.panelVisible = v; self?.watchOutsideClicks(v) } }.store(in: &cancellables)
        NSWorkspace.shared.notificationCenter.publisher(for: NSWorkspace.accessibilityDisplayOptionsDidChangeNotification)
            .sink { [weak self] _ in Task { @MainActor in self?.updateLabel() } }.store(in: &cancellables)
    }

    /// Only while the popover is up. Global monitors only see clicks in other apps; the popover stays up while Settings is open.
    private func watchOutsideClicks(_ on: Bool) {
        if let monitor { NSEvent.removeMonitor(monitor) }
        monitor = nil
        guard on else { return }
        monitor = NSEvent.addGlobalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown]) { [weak self] _ in
            Task { @MainActor in
                guard let self, self.settingsWindow?.isVisible != true else { return }
                self.panel.orderOut(nil)
            }
        }
    }

    @objc private func togglePanel() {
        if panel.isVisible { panel.orderOut(nil); return }
        NSApp.activate(ignoringOtherApps: true)
        reposition()
        panel.makeKeyAndOrderFront(nil)
        Task { await router.run(["status"]) }
    }

    /// Frame = content size, top edge just under the status item, centered on it and clamped to the screen.
    private func reposition() {
        guard contentHeight > 0, let b = item.button, let bw = b.window else { return }
        let r = bw.convertToScreen(b.convert(b.bounds, to: nil))
        let size = NSSize(width: MenuView.width, height: contentHeight)
        var x = r.midX - size.width / 2, top = r.minY
        if let v = bw.screen?.visibleFrame {
            x = min(max(x, v.minX + 8), v.maxX - size.width - 8)
            top = min(top, v.maxY)   // the button is shorter than the menu bar (notch Macs): sit on the bar's bottom edge
        }
        panel.setFrame(NSRect(x: x, y: top - size.height, width: size.width, height: size.height), display: true)
        panel.invalidateShadow()
    }

    private func showSettings() {
        if settingsWindow == nil { settingsWindow = makeSettingsWindow() }
        NSApp.activate(ignoringOtherApps: true)
        settingsWindow?.makeKeyAndOrderFront(nil)
    }

    private func makeSettingsWindow() -> NSWindow {
        let tabs = SettingsTabs()
        tabs.tabStyle = .toolbar
        func add<V: View>(_ title: String, _ symbol: String, _ view: V) {
            let root = view.frame(width: SettingsTabs.width).fixedSize(horizontal: false, vertical: true)
                .background(GeometryReader { g in
                    Color.clear
                        .onAppear { [weak tabs] in tabs?.report(title, g.size.height) }
                        .onChange(of: g.size.height) { [weak tabs] in tabs?.report(title, $1) }
                })
            let host = NSHostingController(rootView: root)
            host.sizingOptions = []   // SettingsTabs sizes the window, top-anchored
            let t = NSTabViewItem(viewController: host)
            t.label = title
            t.image = NSImage(systemSymbolName: symbol, accessibilityDescription: title)
            tabs.addTabViewItem(t)
        }
        add("General", "gearshape", GeneralSettings(updater: updaterController.updater))
        add("Popover", "rectangle.stack", PopoverSettings())
        add("Menu Bar", "menubar.rectangle", MenuBarSettings(router: router))
        add("Speed Test", "speedometer", SpeedTestSettings(speedTest: speedTest))
        add("Router", "antenna.radiowaves.left.and.right", RouterSettings(router: router))
        add("About", "info.circle", AboutSettings())
        let w = NSWindow(contentViewController: tabs)
        w.styleMask = [.titled, .closable]
        w.title = "Settings"
        w.isReleasedWhenClosed = false
        w.delegate = self
        w.setContentSize(NSSize(width: SettingsTabs.width, height: 300))
        tabs.fit()
        w.center()
        return w
    }

    func windowWillClose(_ n: Notification) { panel.orderOut(nil) }

    private func updateLabel() {
        let ud = UserDefaults.standard
        let warn = ud.object(forKey: "showData") as? Bool ?? true ? router.dataWarn : 0
        let sig = signalSymbol(router.signalChecked ? router.signal : nil, failed: router.signalError != nil)
        let type = sig.value ?? 0 > 0 ? router.signal.type : nil   // no "5G" badge next to a no-service glyph
        let charging = router.charging
        let items = barItems(order: loadBarOrder(), mode: BatteryMode(rawValue: ud.string(forKey: "barBattery") ?? "") ?? .low,
                             battery: router.battery, hasType: type != nil, warn: warn,
                             batteryTemp: router.batteryTemp, cpuTemp: router.cpuTemp, charging: charging)
        // Animate only a charging glyph that is shown, and not with Reduce Motion (then it stays green and still).
        let animate = !router.offline && charging && items.contains(.battery) && !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        if !animate {
            chargeTimer?.invalidate()
            chargeTimer = nil
            chargeFrame = 0
        } else if chargeTimer == nil {
            chargeTimer = Timer.scheduledTimer(withTimeInterval: 0.6, repeats: true) { [weak self] _ in
                Task { @MainActor in
                    guard let self, self.chargeTimer != nil else { return }
                    self.chargeFrame += 1
                    self.updateLabel()
                }
            }
            chargeTimer?.tolerance = 0.2
        }
        item.button?.setAccessibilityLabel(statusLabel(battery: router.battery, charging: charging, signal: router.signal,
                                                       signalFailed: router.signalError != nil, offline: router.offline))
        let new = Drawn(items: items, values: BarValues(type: type, signal: sig, battery: router.battery, warn: warn,
                                                        batteryTemp: router.batteryTemp, cpuTemp: router.cpuTemp,
                                                        chargeFrame: charging ? chargeFrame : nil), offline: router.offline)
        guard new != drawn else { return }
        drawn = new
        item.button?.image = labelImage(new)
    }

    private func labelImage(_ d: Drawn) -> NSImage {
        if d.offline, let i = NSImage(systemSymbolName: "wifi.slash", accessibilityDescription: nil)?
            .withSymbolConfiguration(.init(pointSize: 14, weight: .regular)) {
            i.isTemplate = true
            return i
        }
        return barImage(d.items, d.values)
    }
}

struct M7App: App {
    @NSApplicationDelegateAdaptor(AppController.self) private var controller

    init() { NSApplication.shared.setActivationPolicy(.accessory) }

    // The UI lives in AppController; an App needs a scene, and this one is never shown (no main menu in an accessory app).
    var body: some Scene { Settings { EmptyView() } }
}

// ssh runs this binary as its SSH_ASKPASS helper during setup: hand it the stored password and exit before any UI starts.
if ProcessInfo.processInfo.environment["M7_ASKPASS"] == "1" {
    guard askpassAllowed(), let pw = try? routerPassword() else { exit(1) }
    print(pw)
    exit(0)
}
if CommandLine.arguments.contains("--selftest") { exit(selfTest()) }
signal(SIGPIPE, SIG_IGN)   // a setup write to an ssh that already exited must fail with EPIPE, not kill the app
M7App.main()
