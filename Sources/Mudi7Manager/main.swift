import SwiftUI
import CryptoKit
import Security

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
    /// One-off full charge in progress: the router appends "full charge" to the Limit line.
    var fullCharge: Bool { limit?.contains("full charge") ?? false }
    /// Armed limit on the GUI scale: "active (71 % gauge / ~80 % GUI, PID 1)" -> 80.
    var limitGUI: Int? {
        guard let l = limit, l.hasPrefix("active") else { return nil }
        let n = l.split { !$0.isNumber }.compactMap { Int($0) }
        return n.count >= 2 ? n[1] : nil
    }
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
        online: f["Charger"].flatMap { $0.hasPrefix("online=") ? $0.dropFirst(7).first.map { $0 == "1" } : nil }
    )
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

/// Parses a `modem.get_cell_info` result; anything unexpected stays nil. -32768 means "no value".
func parseCellInfo(_ data: Data) -> Signal {
    guard let o = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
          let cells = o["signal"] as? [[String: Any]] else { return Signal() }
    func v(_ c: [String: Any]?, _ k: String) -> Int? { (c?[k] as? Int).flatMap { $0 == -32768 ? nil : $0 } }
    let primary = cells.first { $0["ca"] as? Int == 0 }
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
    let q: [CFString: Any] = [kSecClass: kSecClassGenericPassword, kSecAttrService: "mudi-router",
                              kSecAttrAccount: "root", kSecReturnData: true]
    var out: CFTypeRef?
    guard SecItemCopyMatching(q as CFDictionary, &out) == errSecSuccess, let d = out as? Data else {
        throw GLError("No Keychain item mudi-router/root")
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

let passwordID: [CFString: Any] = [kSecClass: kSecClassGenericPassword, kSecAttrService: "mudi-router", kSecAttrAccount: "root"]

/// True only for the chain app -> /usr/bin/ssh -> this process. The password is printed on stdout, so any other caller
/// (a same-user process setting MUDI_ASKPASS=1) must get nothing, and without a Keychain access.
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

let appDir = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0].appendingPathComponent("Mudi7Manager")
let keyURL = appDir.appendingPathComponent("id_ed25519")
let pubURL = appDir.appendingPathComponent("id_ed25519.pub")
let knownHostsURL = appDir.appendingPathComponent("known_hosts")

/// The host ends up in an ssh argument and a URL: letters, digits, `.`, `-` only (no IPv6: the GL URL path does not support it), never a leading `-` (option injection).
func validHost(_ h: String) -> Bool {
    !h.isEmpty && !h.hasPrefix("-") && h.allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber || ".-".contains($0)) }
}

let heredocEnd = "MUDI7_EOF"
let forcedCommand = #"command="/usr/bin/glbattlimit-ssh",no-port-forwarding,no-agent-forwarding,no-X11-forwarding,no-pty"#

/// The one shell script the setup session runs on the router (fed to `sh -s`). Pure, so the self test can check it.
func setupPayload(glbattlimit: String, wrapper: String, pubkey: String) throws -> String {
    let key = pubkey.trimmingCharacters(in: .whitespacesAndNewlines)
    // Strict shape: the key is embedded in a single-quoted shell string and in an authorized_keys line.
    guard key.range(of: #"^ssh-ed25519 [A-Za-z0-9+/]+=* mudi7-manager$"#, options: .regularExpression) != nil else {
        throw GLError("Malformed public key")
    }
    func body(_ s: String) throws -> String {
        if s.split(whereSeparator: \.isNewline).contains(Substring(heredocEnd)) { throw GLError("Bundled script contains the setup delimiter") }
        return s.hasSuffix("\n") ? s : s + "\n"
    }
    let main = try body(glbattlimit), ssh = try body(wrapper)
    return #"""
    set -e
    D=/usr/bin
    K=/etc/dropbear/authorized_keys
    trap 'rm -f $D/glbattlimit.new $D/glbattlimit-ssh.new $K.new' EXIT
    cat > $D/glbattlimit.new <<'MUDI7_EOF'
    \#(main)MUDI7_EOF
    cat > $D/glbattlimit-ssh.new <<'MUDI7_EOF'
    \#(ssh)MUDI7_EOF
    sh -n $D/glbattlimit.new
    sh -n $D/glbattlimit-ssh.new
    chmod 755 $D/glbattlimit.new $D/glbattlimit-ssh.new
    a=$(cat /etc/glbattlimit.conf 2>/dev/null || true)
    case "$a" in ''|*[!0-9]*) a= ;; esac
    c=
    if ! cmp -s $D/glbattlimit.new $D/glbattlimit; then mv $D/glbattlimit.new $D/glbattlimit; c=1; fi
    # mv gives the running watcher its old inode; `on` with the saved gauge value then stops it and restarts with the new script.
    # Also re-arm an armed limit with no live watcher, so a retry heals a previous setup whose `on` failed.
    # Never run `off` first: it deletes the conf, and a failed `on` would lose the limit for good.
    if [ -n "$a" ] && { [ -n "$c" ] || ! kill -0 "$(cat /tmp/glbattlimit.pid 2>/dev/null)" 2>/dev/null; }; then
        $D/glbattlimit on "$a" </dev/null
    fi
    mv $D/glbattlimit-ssh.new $D/glbattlimit-ssh
    touch $K
    chmod 600 $K
    r=0; grep -v ' mudi7-manager$' $K > $K.new || r=$?; [ "$r" -le 1 ]
    echo '\#(forcedCommand) \#(key)' >> $K.new
    chmod 600 $K.new
    mv $K.new $K
    echo MUDI7_SETUP_OK

    """#
}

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
        let (data, _) = try await URLSession.shared.data(for: req)
        guard let o = (try JSONSerialization.jsonObject(with: data)) as? [String: Any] else { throw GLError("Bad reply") }
        if let e = o["error"] as? [String: Any] {
            throw GLError(e["message"] as? String ?? "RPC error", sessionExpired: e["code"] as? Int == -32000)
        }
        let r = o["result"] as? [String: Any] ?? [:]
        if r["err_code"] != nil { throw GLError(r["err_msg"] as? String ?? "RPC error \(r["err_code"]!)") }
        return r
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
        let r = try await rpc("login", ["username": "root", "hash": digest.map { String(format: "%02x", $0) }.joined()])
        guard let sid = r["sid"] as? String else { throw GLError("Login failed") }
        return sid
    }

    func call(_ module: String, _ method: String, _ params: [String: Any] = [:]) async throws -> [String: Any] {
        if let s = sid {
            do { return try await rpc("call", [s, module, method, params]) }
            catch let e as GLError where e.sessionExpired { sid = nil }   // other errors (e.g. no SIM) keep the session
        }
        if let f = loginFailure, Date() < f.retryAt { throw f.error }
        let s: String
        do {
            s = try await login()
            loginFailure = nil
        } catch {
            let d = min((loginFailure?.delay ?? 2.5) * 2, 300)   // 5 s doubling to 5 min
            loginFailure = (error, Date().addingTimeInterval(d), d)
            throw error
        }
        sid = s   // keep it even if this call fails, so a failing method does not orphan sessions
        return try await rpc("call", [s, module, method, params])
    }

    func cellInfo() async throws -> Data {
        try JSONSerialization.data(withJSONObject: try await call("modem", "get_cell_info", ["bus": "cpu"]))
    }

    /// Battery level as the router's own UI shows it (`system.get_status` → `system.mcu.charge_percent`).
    func batteryPercent() async throws -> Int {
        let sys = try await call("system", "get_status")["system"] as? [String: Any]
        guard let p = (sys?["mcu"] as? [String: Any])?["charge_percent"] as? Int else {
            throw GLError("No battery info")
        }
        return p
    }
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
    func bar(_ m: BatteryMode, b: Int?, badge: Bool = true, sig: Bool = true, pct: Bool = false) -> (badge: Bool, bars: Bool, battery: Bool, percent: Bool) {
        barItems(badge: badge, signal: sig, mode: m, percent: pct, battery: b, hasType: true)
    }
    check(bar(.low, b: 20).battery && !bar(.low, b: 80).battery, "bar: default shows battery only when low")
    check(!bar(.never, b: 20).battery && bar(.always, b: 80).battery, "bar: battery mode never/always")
    check(bar(.never, b: 80, badge: false, sig: false).bars, "bar: all off falls back to bars")
    check(bar(.never, b: 80, pct: true).percent && !bar(.never, b: nil, pct: true).percent, "bar: percent needs battery")
    check(["192.168.8.1", "mudi.lan"].allSatisfy(validHost), "host: valid addresses")
    check(!["-oProxyCommand=x", "a b", "a;b", "fe80::1", ""].contains(where: validHost), "host: option injection and junk rejected")
    let pub = "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIDummyKey0123456789 mudi7-manager"
    let payload = try? setupPayload(glbattlimit: "#!/bin/sh\necho a", wrapper: "#!/bin/sh\necho b\n", pubkey: pub + "\n")
    check(payload?.contains(forcedCommand + " " + pub) == true && payload?.hasSuffix("echo MUDI7_SETUP_OK\n") == true
          && payload?.contains("|| r=$?; [ \"$r\" -le 1 ]") == true
          && payload?.contains("glbattlimit off") == false && payload?.contains(#"glbattlimit on "$a" </dev/null"#) == true, "payload: restricted key line, grep status check, OK marker")
    check((try? setupPayload(glbattlimit: "x\n\(heredocEnd)\ny", wrapper: "y", pubkey: pub)) == nil
          && (try? setupPayload(glbattlimit: "x", wrapper: "\(heredocEnd)", pubkey: pub)) == nil, "payload: delimiter in script rejected")
    check(["ssh-rsa AAAA mudi7-manager", pub + "'; reboot; '", "ssh-ed25519 AAAA other"].allSatisfy { (try? setupPayload(glbattlimit: "x", wrapper: "y", pubkey: $0)) == nil }, "payload: malformed key rejected")
    return failures == 0 ? 0 : 1
}

/// Runs /usr/bin/ssh off the main thread and returns its exit status and output. `input` is piped to stdin.
func runSSH(_ args: [String], input: Data? = nil, env: [String: String] = [:], timeout: TimeInterval = 20) async -> (status: Int32, out: String, err: String) {
    await withCheckedContinuation { cont in
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/ssh")
        p.arguments = args
        if !env.isEmpty { p.environment = ProcessInfo.processInfo.environment.merging(env) { $1 } }
        let i = Pipe(), o = Pipe(), e = Pipe()
        p.standardInput = input == nil ? FileHandle.nullDevice : i
        p.standardOutput = o
        p.standardError = e
        // Hard deadline so `busy` always clears; termination then reaches the handler, which resumes exactly once.
        DispatchQueue.global().asyncAfter(deadline: .now() + timeout) { if p.isRunning { p.terminate() } }
        p.terminationHandler = { p in
            let out = String(decoding: o.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
            let err = String(decoding: e.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
            cont.resume(returning: (p.terminationStatus, out, err))
        }
        do { try p.run() } catch { return cont.resume(returning: (-1, "", error.localizedDescription)) }
        if let input {
            // Off-thread: the write blocks until ssh reads. A failed write means ssh already exited, and its status reports why.
            DispatchQueue.global().async {
                try? i.fileHandleForWriting.write(contentsOf: input)
                try? i.fileHandleForWriting.close()
            }
        }
    }
}

/// Runs `ssh root@host <cmd>` with the app's restricted key. On failure `out` is the first line of the error text.
func ssh(_ host: String, _ cmd: [String]) async -> (ok: Bool, out: String) {
    let r = await runSSH(["-F", "/dev/null", "-i", keyURL.path, "-o", "IdentitiesOnly=yes", "-o", "BatchMode=yes", "-o", "LogLevel=ERROR",
                          "-o", "StrictHostKeyChecking=accept-new", "-o", "UserKnownHostsFile=\"\(knownHostsURL.path)\"",
                          "-o", "ConnectTimeout=5", "-o", "ServerAliveInterval=5", "-o", "ServerAliveCountMax=2",
                          "-o", "ControlMaster=no", "-o", "ControlPath=none", "root@\(host)"] + cmd)
    if r.status == 0 { return (true, r.out) }
    // The script reports its own errors on stdout; ssh failures land on stderr.
    let text = r.err.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? r.out : r.err
    if text.contains("Permission denied (") { return (false, "The router rejected this Mac's key. Open Settings, then Router setup, to install it again.") }
    if text.contains("HOST IDENTIFICATION HAS CHANGED") || text.contains("Host key verification failed") {
        return (false, "The router's identity changed. Open Settings, then Router setup.")
    }
    if text.contains("glbattlimit-ssh: not found") || text.contains("glbattlimit: not found") {
        return (false, "The charge limit is missing on the router (firmware update?). Open Settings, then Router setup.")
    }
    return (false, text.split(whereSeparator: \.isNewline).first.map(String.init) ?? "ssh exited with \(r.status)")
}

@MainActor final class Router: ObservableObject {
    @Published var status: Status?
    @Published var signal = Signal()
    @Published var signalError: String?
    @Published var battery: Int?    // GUI %, live from the API
    @Published var error: String?
    @Published var busy = false
    @Published var needsSetup = !FileManager.default.fileExists(atPath: keyURL.path)
    @Published var setupMessage: String?
    @Published var setupError: String?
    @Published var hostKeyChanged = false
    private(set) var host: String
    private var gl: GL

    init() {
        let saved = UserDefaults.standard.string(forKey: "routerHost") ?? ""
        host = validHost(saved) ? saved : "192.168.8.1"
        gl = GL(host: host)
        // SSH `status` runs only at launch, when the popover opens and after on/off; the API covers live data.
        Task { await run(["status"]) }
        // Independent of `busy`: API polling never waits on, or reports into, the SSH path.
        Task {
            while true {
                await refreshAPI()
                try? await Task.sleep(nanoseconds: 5_000_000_000)
            }
        }
    }

    func refreshAPI() async {
        do {
            signal = parseCellInfo(try await gl.cellInfo())
            signalError = nil
        } catch {
            signal = Signal()
            signalError = error.localizedDescription
        }
        battery = try? await gl.batteryPercent()
    }

    func run(_ cmd: [String]) async {
        guard !busy, !needsSetup else { return }
        busy = true
        defer { busy = false }
        // The router-side forced command allows exactly these words and appends `status`, so one SSH session does both.
        let r = await ssh(host, [cmd.joined(separator: " ")])
        guard r.ok else {
            error = r.out
            if cmd[0] == "status" { status = nil }
            return
        }
        let s = parseStatus(r.out)
        if s.limit == nil {
            error = r.out.split(whereSeparator: \.isNewline).first.map(String.init) ?? "empty reply"
        } else {
            status = s
            error = nil
        }
    }

    func beginSetup() {
        setupError = nil
        setupMessage = nil
        needsSetup = true
    }

    func trustNewRouter() {
        try? FileManager.default.removeItem(at: knownHostsURL)
        hostKeyChanged = false
        setupError = nil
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
                k.arguments = ["-q", "-t", "ed25519", "-N", "", "-C", "mudi7-manager", "-f", keyURL.path]
                try k.run()
                k.waitUntilExit()
                guard k.terminationStatus == 0 else { throw GLError("Could not create the SSH key.") }
                generated = true
            }
            guard let a = Bundle.main.url(forResource: "glbattlimit", withExtension: nil),
                  let b = Bundle.main.url(forResource: "glbattlimit-ssh", withExtension: nil) else {
                throw GLError("The app is missing its bundled router scripts. Download the app again.")
            }
            let payload = try setupPayload(glbattlimit: String(contentsOf: a, encoding: .utf8),
                                           wrapper: String(contentsOf: b, encoding: .utf8),
                                           pubkey: String(contentsOf: pubURL, encoding: .utf8))
            setupMessage = "Installing on the router..."
            let r = await runSSH(["-F", "/dev/null", "-o", "PubkeyAuthentication=no", "-o", "PreferredAuthentications=password,keyboard-interactive",
                                  "-o", "NumberOfPasswordPrompts=1", "-o", "LogLevel=ERROR", "-o", "StrictHostKeyChecking=accept-new",
                                  "-o", "UserKnownHostsFile=\"\(knownHostsURL.path)\"", "-o", "ConnectTimeout=5",
                                  "-o", "ControlMaster=no", "-o", "ControlPath=none", "root@\(h)", "sh", "-s"],
                                 input: Data(payload.utf8),
                                 // ssh runs this app as its askpass helper (see the top of this file); the password never enters env or args.
                                 env: ["SSH_ASKPASS": Bundle.main.executablePath ?? "", "SSH_ASKPASS_REQUIRE": "force", "MUDI_ASKPASS": "1"],
                                 timeout: 60)
            guard r.status == 0, r.out.split(whereSeparator: \.isNewline).contains("MUDI7_SETUP_OK") else {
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
            if !u.out.contains("command not allowed") { generated = false; throw GLError(u.out) }   // connection problem: the key is fine, keep it
            UserDefaults.standard.set(h, forKey: "routerHost")
            host = h
            gl = GL(host: h)   // a new actor clears the login backoff left by failed pre-setup polls
            Task { await refreshAPI() }
            needsSetup = false
            status = parseStatus(t.out)
            error = nil
        } catch {
            if savedNew && !installed {
                if let previous { try? savePassword(previous) } else { SecItemDelete(passwordID as CFDictionary) }
            }
            if generated { try? fm.removeItem(at: keyURL); try? fm.removeItem(at: pubURL) }   // no half-installed key
            setupError = error.localizedDescription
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

struct MenuView: View {
    @ObservedObject var router: Router
    @AppStorage("detailedInfo") private var detailed = false
    @AppStorage("barBadge") private var barBadge = true
    @AppStorage("barSignal") private var barSignal = true
    @AppStorage("barBattery") private var barBattery = BatteryMode.low
    @AppStorage("barPercent") private var barPercent = false
    @State private var showSettings = false
    @State private var hostDraft = ""
    @State private var password = ""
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
            Image(systemName: batteryIcon(router.battery)).font(.system(size: 14, weight: .semibold)).foregroundColor(.white)
            Text("Mudi 7 Manager").font(.system(size: 13, weight: .semibold)).padding(.leading, 6)
            Circle()
                .fill(router.error == nil && router.status != nil ? Color(red: 0.45, green: 0.9, blue: 0.25) : Color(red: 0.9, green: 0.2, blue: 0.2))
                .frame(width: 8, height: 8).padding(.leading, 6)
            Spacer()
            if router.busy { ProgressView().scaleEffect(0.55).frame(width: 16, height: 16) }
            Button { Task { await router.run(["status"]) } } label: {
                Image(systemName: "arrow.clockwise").font(.system(size: 12))
                    .padding(.horizontal, 8).padding(.vertical, 4).frame(minHeight: 28)
            }
            .buttonStyle(MenuBarButtonStyle())
            .help("Refresh")
        }
        .padding(.horizontal, 14).padding(.vertical, 10)
    }

    /// Plain-language summary of the same data the detailed panel shows.
    private var simplePanel: some View {
        let s = router.status
        let g = router.signal
        let state: String? = s.flatMap { s in
            guard let online = s.online else { return nil }
            if !online { return "On battery" }
            if s.fullCharge { return "Charging to 100 %" }
            if let c = s.currentMA, c > 0 { return "Charging" }
            return s.limitGUI.map { "Held at \($0) %" } ?? "Plugged in"
        }
        let limit = s?.limitGUI.map { "\($0) %" } ?? (s?.limit == "off" ? "Off" : nil)
        let signal = router.signalError != nil ? "Unavailable"
            : g.tier.map { t in g.type.map { "\(t.name) · \($0)" } ?? t.name }
        return VStack(spacing: 0) {
            row("Battery", router.battery.map { "\($0) %" })
            Divider().padding(.horizontal, 12).opacity(0.4)
            row("Status", state, color: state?.hasPrefix("Charging") == true ? .green : .primary)
            Divider().padding(.horizontal, 12).opacity(0.4)
            row("Charge limit", limit)
            Divider().padding(.horizontal, 12).opacity(0.4)
            row("Signal", signal)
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
                Button { Task { await router.run(["off"]) } } label: {
                    Label("Release limit", systemImage: "lock.open").font(.system(size: 12))
                        .padding(.horizontal, 8).padding(.vertical, 4).frame(maxWidth: .infinity, minHeight: 28)
                }
                .buttonStyle(MenuBarButtonStyle(tint: .white))
                Button { Task { await router.run(["full"]) } } label: {
                    Label("Full charge", systemImage: "battery.100.bolt").font(.system(size: 12))
                        .padding(.horizontal, 8).padding(.vertical, 4).frame(maxWidth: .infinity, minHeight: 28)
                }
                .buttonStyle(MenuBarButtonStyle(tint: .green))
                .disabled(router.status?.limitGUI == nil || router.status?.fullCharge == true)
            }
        }
        .padding(12).panelStyle().padding(.horizontal, 12)
        .disabled(router.busy)
    }

    private func toggle(_ title: String, _ on: Binding<Bool>) -> some View {
        Toggle(title, isOn: on).toggleStyle(.switch).controlSize(.mini).font(.system(size: 12))
    }

    private var settingsPanel: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Popover").font(.system(size: 11)).foregroundColor(.secondary)
            toggle("Detailed info", $detailed)
            Divider().opacity(0.4)
            Text("Menu bar").font(.system(size: 11)).foregroundColor(.secondary)
            toggle("Network type badge", $barBadge)
            toggle("Signal bars", $barSignal)
            Picker("Battery icon", selection: $barBattery) {
                Text("Never").tag(BatteryMode.never)
                Text("Below 35 %").tag(BatteryMode.low)
                Text("Always").tag(BatteryMode.always)
            }
            // Segmented, not a popup menu: closing a menu re-keys the popover and would fire the open-refresh SSH call.
            .pickerStyle(.segmented).font(.system(size: 12))
            toggle("Battery percentage", $barPercent)
            Divider().opacity(0.4)
            Button { showSettings = false; router.beginSetup() } label: {
                Label("Router setup…", systemImage: "wrench.and.screwdriver").font(.system(size: 12))
                    .padding(.horizontal, 8).padding(.vertical, 4).frame(maxWidth: .infinity, minHeight: 28)
            }
            .buttonStyle(MenuBarButtonStyle(tint: .white))
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(12).panelStyle().padding(.horizontal, 12)
    }

    private var setupPanel: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Router setup").font(.system(size: 13, weight: .semibold))
            Text("Enter your router admin password. The app installs the charge limit on the router and a key that can only change the charge limit.")
                .font(.system(size: 11)).foregroundColor(.secondary).fixedSize(horizontal: false, vertical: true)
            Text("Router address").font(.system(size: 11)).foregroundColor(.secondary)
            TextField("192.168.8.1", text: $hostDraft).textFieldStyle(.roundedBorder).font(.system(size: 12))
            Text("Admin password").font(.system(size: 11)).foregroundColor(.secondary)
            SecureField("Password", text: $password).textFieldStyle(.roundedBorder).font(.system(size: 12))
            if let m = router.setupMessage { Text(m).font(.system(size: 11)).foregroundColor(.secondary) }
            if let e = router.setupError {
                Text(e).font(.system(size: 11)).foregroundColor(.orange).fixedSize(horizontal: false, vertical: true)
            }
            HStack(spacing: 4) {
                if FileManager.default.fileExists(atPath: keyURL.path) {
                    Button { router.needsSetup = false } label: {
                        Text("Cancel").font(.system(size: 12)).padding(.horizontal, 8).padding(.vertical, 4).frame(maxWidth: .infinity, minHeight: 28)
                    }
                    .buttonStyle(MenuBarButtonStyle(tint: .secondary))
                    .disabled(router.busy)
                }
                if router.hostKeyChanged {
                    Button { router.trustNewRouter() } label: {
                        Text("Trust new router").font(.system(size: 12)).padding(.horizontal, 8).padding(.vertical, 4).frame(maxWidth: .infinity, minHeight: 28)
                    }
                    .buttonStyle(MenuBarButtonStyle(tint: .orange))
                    .disabled(router.busy)
                }
                Button {
                    Task {
                        await router.setup(host: hostDraft, password: password)
                        if !router.needsSetup { password = "" }
                    }
                } label: {
                    Text("Set up").font(.system(size: 12, weight: .semibold)).padding(.horizontal, 8).padding(.vertical, 4).frame(maxWidth: .infinity, minHeight: 28)
                }
                .buttonStyle(MenuBarButtonStyle(tint: .white))
                .disabled(router.busy)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(12).panelStyle().padding(.horizontal, 12)
        .onAppear { hostDraft = router.host }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            header
            VStack(spacing: 8) {
                if router.needsSetup { setupPanel } else if showSettings { settingsPanel } else {
                    if let e = router.error {
                        HStack(alignment: .top, spacing: 6) {
                            Image(systemName: "exclamationmark.circle.fill").font(.system(size: 12)).foregroundColor(.orange)
                            Text(e).font(.system(size: 11)).foregroundColor(.secondary).lineLimit(3)
                            Spacer(minLength: 0)
                        }
                        .padding(12).panelStyle().padding(.horizontal, 12)
                    }
                    if detailed { statusPanel } else { simplePanel }
                    limitPanel
                }
            }
            HStack {
                Button { showSettings.toggle() } label: {
                    Image(systemName: showSettings ? "chevron.left" : "gearshape").font(.system(size: 12))
                        .padding(.horizontal, 8).padding(.vertical, 4).frame(minHeight: 28)
                }
                .buttonStyle(MenuBarButtonStyle())
                .disabled(router.needsSetup)
                .help(showSettings ? "Back" : "Settings")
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
        .frame(width: 340)
        .background(VisualEffectView(material: .popover, blendingMode: .behindWindow))
        // The popover is the app's only window: it becoming key means the user just opened it.
        .onReceive(NotificationCenter.default.publisher(for: NSWindow.didBecomeKeyNotification)) { _ in
            Task { await router.run(["status"]) }
        }
    }
}

enum BatteryMode: String { case never, low, always }

/// Which menu bar items to draw. Never empty: with everything off, signal bars stay so the status item remains clickable.
func barItems(badge: Bool, signal: Bool, mode: BatteryMode, percent: Bool, battery: Int?, hasType: Bool) -> (badge: Bool, bars: Bool, battery: Bool, percent: Bool) {
    var r = (badge: badge && hasType, bars: signal,
             battery: mode == .always || (mode == .low && (battery.map { $0 < 35 } ?? false)),
             percent: percent && battery != nil)
    if !(r.badge || r.bars || r.battery || r.percent) { r.bars = true }
    return r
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

struct MudiApp: App {
    @StateObject private var router = Router()
    @AppStorage("barBadge") private var barBadge = true
    @AppStorage("barSignal") private var barSignal = true
    @AppStorage("barBattery") private var barBattery = BatteryMode.low
    @AppStorage("barPercent") private var barPercent = false

    init() { NSApplication.shared.setActivationPolicy(.accessory) }

    var body: some Scene {
        MenuBarExtra {
            MenuView(router: router)
        } label: {
            // The menu bar draws only one Image per label, so badge, bars and battery are composited into one image.
            Image(nsImage: labelImage)
        }
        .menuBarExtraStyle(.window)
    }

    private var labelImage: NSImage {
        let show = barItems(badge: barBadge, signal: barSignal, mode: barBattery, percent: barPercent,
                            battery: router.battery, hasType: router.signal.type != nil)
        // The orange glyph can't be a template, so then the rest is drawn in labelColor.
        let orange = show.battery && (router.battery.map { $0 < 35 } ?? false)
        let fg: NSColor = orange ? .labelColor : .black
        func symbol(_ name: String, _ color: NSColor, _ value: Double? = nil) -> NSImage {
            let cfg = NSImage.SymbolConfiguration(pointSize: 14, weight: .regular).applying(.init(paletteColors: [color]))
            let i = value.map { NSImage(systemSymbolName: name, variableValue: $0, accessibilityDescription: nil)! }
                ?? NSImage(systemSymbolName: name, accessibilityDescription: nil)!
            return i.withSymbolConfiguration(cfg)!
        }
        func text(_ t: String) -> NSAttributedString {
            NSAttributedString(string: t, attributes: [.font: NSFont.systemFont(ofSize: 11, weight: .semibold), .foregroundColor: fg])
        }
        typealias Part = (w: CGFloat, h: CGFloat, draw: (NSRect) -> Void)
        func part(_ t: NSAttributedString) -> Part { (t.size().width, t.size().height, { t.draw(in: $0) }) }
        func part(_ i: NSImage) -> Part { (i.size.width, i.size.height, { i.draw(in: $0) }) }
        let gap: CGFloat = 4
        var parts: [Part] = []
        if show.badge, let t = router.signal.type { parts.append(part(text(t))) }
        if show.bars { parts.append(part(symbol("cellularbars", fg, router.signal.tier?.level ?? 0))) }
        if show.battery { parts.append(part(symbol(batteryIcon(router.battery), orange ? .systemOrange : fg))) }
        if show.percent, let b = router.battery { parts.append(part(text("\(b)%"))) }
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
        img.isTemplate = !orange
        return img
    }
}

// ssh runs this binary as its SSH_ASKPASS helper during setup: hand it the stored password and exit before any UI starts.
if ProcessInfo.processInfo.environment["MUDI_ASKPASS"] == "1" {
    guard askpassAllowed(), let pw = try? routerPassword() else { exit(1) }
    print(pw)
    exit(0)
}
if CommandLine.arguments.contains("--selftest") { exit(selfTest()) }
signal(SIGPIPE, SIG_IGN)   // a setup write to an ssh that already exited must fail with EPIPE, not kill the app
MudiApp.main()
