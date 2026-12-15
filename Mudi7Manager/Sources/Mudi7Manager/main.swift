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
        guard let url = uc.url else { throw GLError("Bad MUDI_HOST") }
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
    return failures == 0 ? 0 : 1
}

/// Runs `ssh root@host <cmd>` off the main thread. On failure `out` is the first line of the error text.
func ssh(_ host: String, _ cmd: [String]) async -> (ok: Bool, out: String) {
    await withCheckedContinuation { cont in
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/ssh")
        // A dedicated router key is used only if present; otherwise ssh falls back to agent/default keys.
        let keyPath = NSString(string: ProcessInfo.processInfo.environment["MUDI_KEY"] ?? "~/.ssh/mudi").expandingTildeInPath
        let keyArgs = FileManager.default.fileExists(atPath: keyPath) ? ["-i", keyPath] : []
        p.arguments = keyArgs + ["-o", "BatchMode=yes", "-o", "ConnectTimeout=5",
                                  "-o", "ServerAliveInterval=5", "-o", "ServerAliveCountMax=2",
                                  "-o", "ControlMaster=no", "-o", "ControlPath=none", "root@\(host)"] + cmd
        let o = Pipe(), e = Pipe()
        p.standardInput = FileHandle.nullDevice
        p.standardOutput = o
        p.standardError = e
        // Hard deadline so `busy` always clears; termination then reaches the handler, which resumes exactly once.
        DispatchQueue.global().asyncAfter(deadline: .now() + 20) { if p.isRunning { p.terminate() } }
        p.terminationHandler = { p in
            let out = String(decoding: o.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
            let err = String(decoding: e.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
            if p.terminationStatus == 0 { return cont.resume(returning: (true, out)) }
            // The script reports its own errors on stdout; ssh failures land on stderr.
            let text = err.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? out : err
            let first = text.split(whereSeparator: \.isNewline).first.map(String.init) ?? "ssh exited with \(p.terminationStatus)"
            cont.resume(returning: (false, first))
        }
        do { try p.run() } catch { cont.resume(returning: (false, error.localizedDescription)) }
    }
}

@MainActor final class Router: ObservableObject {
    @Published var status: Status?
    @Published var signal = Signal()
    @Published var signalError: String?
    @Published var battery: Int?    // GUI %, live from the API
    @Published var error: String?
    @Published var busy = false
    let host = ProcessInfo.processInfo.environment["MUDI_HOST"] ?? "192.168.8.1"
    private lazy var gl = GL(host: host)

    init() {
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
        guard !busy else { return }
        busy = true
        defer { busy = false }
        // on/off and the follow-up status share one SSH session: each handshake costs about a second.
        let r = cmd[0] == "status" ? await ssh(host, ["glbattlimit", "status"])
            : await ssh(host, ["o=$(glbattlimit \(cmd.joined(separator: " ")))", "||", "{ echo \"$o\"; exit 1; };", "glbattlimit", "status"])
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
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(12).panelStyle().padding(.horizontal, 12)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            header
            VStack(spacing: 8) {
                if showSettings { settingsPanel } else {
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

if CommandLine.arguments.contains("--selftest") { exit(selfTest()) }
MudiApp.main()
