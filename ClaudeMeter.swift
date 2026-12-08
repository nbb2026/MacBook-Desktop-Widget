// ClaudeMeter — macOS menu bar app: Claude Code session status + plan usage limits.
//
// Data sources (all local except one HTTPS call to api.anthropic.com):
//   • Sessions: ~/.claude/sessions/<pid>.json  (status "busy"/"idle", name, cwd) — only live pids are shown
//   • Limits:   GET https://api.anthropic.com/api/oauth/usage, using the OAuth token Claude Code keeps
//               in the login keychain ("Claude Code-credentials"). Read fresh on every poll, never stored.

import SwiftUI
import AppKit

// MARK: - Models

struct Cred { let token: String; let expires: Date? }

struct SessionInfo: Identifiable {
    let id: Int          // pid
    let name: String
    let cwd: String
    let status: String
    let since: Date?
    var busy: Bool { status == "busy" }
}

struct LimitInfo: Identifiable {
    let id: String       // API key, e.g. five_hour, seven_day, seven_day_opus
    let utilization: Double
    let resetsAt: Date?

    var title: String {
        switch id {
        case "five_hour": return "5-hour session"
        case "seven_day": return "Weekly · all models"
        default:
            var s = id
            if s.hasPrefix("seven_day_") { s = String(s.dropFirst(10)); return "Weekly · " + pretty(s) }
            return pretty(s)
        }
    }
    var order: Int {
        if id == "five_hour" { return 0 }
        if id == "seven_day" { return 1 }
        return 2
    }
    private func pretty(_ s: String) -> String {
        s.split(separator: "_").map { $0.prefix(1).uppercased() + $0.dropFirst() }.joined(separator: " ")
    }
}

// MARK: - Store

@MainActor
final class Store: ObservableObject {
    static let shared = Store()
    @Published var sessions: [SessionInfo] = []
    @Published var limits: [LimitInfo] = []
    @Published var limitError: String?
    @Published var lastLimitFetch: Date?

    private var sessionTimer: Timer?
    private var limitTimer: Timer?
    private var lastRenewAttempt = Date.distantPast   // at most one renewal attempt per 30 min

    init() {
        refreshSessions()
        Task { await refreshLimits() }
        sessionTimer = Timer.scheduledTimer(withTimeInterval: 2, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.refreshSessions() }
        }
        limitTimer = Timer.scheduledTimer(withTimeInterval: 120, repeats: true) { [weak self] _ in
            Task { await self?.refreshLimits() }
        }
    }

    var busyCount: Int { sessions.filter(\.busy).count }
    var fiveHour: LimitInfo? { limits.first { $0.id == "five_hour" } }

    func refreshSessions() {
        let dir = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".claude/sessions")
        let files = (try? FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil)) ?? []
        var out: [SessionInfo] = []
        for f in files where f.pathExtension == "json" {
            guard let data = try? Data(contentsOf: f),
                  let d = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let pid = d["pid"] as? Int,
                  kill(pid_t(pid), 0) == 0 || errno == EPERM   // process alive
            else { continue }
            let cwd = d["cwd"] as? String ?? ""
            let name = (d["name"] as? String) ?? (cwd as NSString).lastPathComponent
            let ms = (d["statusUpdatedAt"] as? Double) ?? (d["updatedAt"] as? Double)
            out.append(SessionInfo(id: pid, name: name, cwd: cwd,
                                   status: d["status"] as? String ?? "?",
                                   since: ms.map { Date(timeIntervalSince1970: $0 / 1000) }))
        }
        sessions = out.sorted { ($0.busy ? 0 : 1, $0.name) < ($1.busy ? 0 : 1, $1.name) }
    }

    func refreshLimits() async {
        var cred: Cred
        switch await Task.detached(operation: { Self.readToken() }).value {
        case .success(let c): cred = c
        case .failure(let why): limitError = why; return
        }
        // Renew a few minutes before the access token expires.
        if let exp = cred.expires, exp < Date().addingTimeInterval(300) {
            let old = cred
            if Date().timeIntervalSince(lastRenewAttempt) > 1800,
               { lastRenewAttempt = Date(); return true }(),
               await Task.detached(operation: { Self.renewViaCLI(old: old) }).value,
               case .success(let c) = await Task.detached(operation: { Self.readToken() }).value { cred = c }
        }
        do {
            var (data, code) = try await fetchUsage(cred.token)
            if code == 401 {   // expired or revoked: renew once and retry
                let old = cred
                if Date().timeIntervalSince(lastRenewAttempt) > 1800,
               { lastRenewAttempt = Date(); return true }(),
               await Task.detached(operation: { Self.renewViaCLI(old: old) }).value,
                   case .success(let c) = await Task.detached(operation: { Self.readToken() }).value {
                    cred = c
                    (data, code) = try await fetchUsage(cred.token)
                }
            }
            guard code == 200 else {
                Self.log("usage API HTTP \(code): \(String(data: data.prefix(300), encoding: .utf8) ?? "")")
                limitError = code == 401 ? "Login expired and auto-renew failed — run `claude` in Terminal once"
                                         : "Usage API returned HTTP \(code)"
                return
            }
            guard let obj = try JSONSerialization.jsonObject(with: data) as? [String: Any] else { return }
            var out: [LimitInfo] = []
            for (k, v) in obj {
                guard let d = v as? [String: Any], let u = d["utilization"] as? Double else { continue }
                out.append(LimitInfo(id: k, utilization: u, resetsAt: Self.parseDate(d["resets_at"] as? String)))
            }
            limits = out.sorted { ($0.order, $0.id) < ($1.order, $1.id) }
            limitError = nil
            lastLimitFetch = Date()
        } catch {
            limitError = error.localizedDescription
        }
    }

    func fetchUsage(_ token: String) async throws -> (Data, Int) {
        var req = URLRequest(url: URL(string: "https://api.anthropic.com/api/oauth/usage")!)
        req.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        req.setValue("oauth-2025-04-20", forHTTPHeaderField: "anthropic-beta")
        req.timeoutInterval = 20
        let (data, resp) = try await URLSession.shared.data(for: req)
        return (data, (resp as? HTTPURLResponse)?.statusCode ?? 0)
    }

    // Returns the OAuth access token, or a human-readable reason it could not be read.
    // Diagnostics (exit status, stderr, JSON key names — never the secret) go to ~/Library/Logs/ClaudeMeter.log.
    nonisolated static func readToken() -> Result<Cred, String> {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/security")
        p.arguments = ["find-generic-password", "-s", "Claude Code-credentials", "-w"]
        let out = Pipe(), err = Pipe()
        p.standardOutput = out; p.standardError = err
        do { try p.run() } catch { log("run failed: \(error)"); return .failure("Could not run /usr/bin/security") }
        let data = out.fileHandleForReading.readDataToEndOfFile()
        let errText = String(data: err.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8)?
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        p.waitUntilExit()
        guard p.terminationStatus == 0 else {
            log("security exit \(p.terminationStatus): \(errText)")
            return .failure("Keychain read failed (status \(p.terminationStatus)): \(errText)")
        }
        var raw = String(data: data, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        // `security -w` prints non-UTF8/binary secrets as hex
        if raw.range(of: "^[0-9a-fA-F]+$", options: .regularExpression) != nil, raw.count % 2 == 0,
           let decoded = hexDecode(raw) { raw = decoded }
        if raw.hasPrefix("sk-ant-") { return .success(Cred(token: raw, expires: nil)) }
        guard let obj = try? JSONSerialization.jsonObject(with: Data(raw.utf8)) else {
            log("secret is not JSON (length \(raw.count), prefix \(raw.prefix(6).map { $0.isLetter ? "a" : $0.isNumber ? "9" : $0 }))")
            return .failure("Keychain entry has an unexpected format")
        }
        if let tok = findToken(obj) { return .success(Cred(token: tok, expires: findExpiry(obj))) }
        log("no claudeAiOauth login; top-level keys: \((obj as? [String: Any])?.keys.sorted() ?? [])")
        return .failure("No Claude login in Keychain. Install the Claude Code CLI and run /login once.")
    }

    nonisolated static func findExpiry(_ o: Any) -> Date? {
        guard let d = o as? [String: Any], let oauth = d["claudeAiOauth"] as? [String: Any],
              let ms = oauth["expiresAt"] as? Double else { return nil }
        return Date(timeIntervalSince1970: ms / 1000)
    }

    // Asks the official Claude Code CLI to renew its own login, so ClaudeMeter never handles the refresh token.
    // Step 1: `claude auth status`. Step 2 (only if that did not renew it): a one-word Haiku request, which
    // makes the CLI refresh before calling the API. Returns true if the stored access token changed.
    nonisolated static func renewViaCLI(old: Cred?) -> Bool {
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        guard let cli = [home + "/.local/bin/claude", "/opt/homebrew/bin/claude", "/usr/local/bin/claude"]
            .first(where: { FileManager.default.isExecutableFile(atPath: $0) }) else {
            log("renew: claude CLI not found"); return false
        }
        func renewed() -> Bool {
            guard case .success(let c) = readToken() else { return false }
            return c.token != old?.token || (c.expires ?? .distantPast) > Date().addingTimeInterval(300)
        }
        let attempts: [[String]] = [["auth", "status"],
                                    ["-p", "--model", "haiku", "--max-turns", "1", "Reply with just: OK"]]
        for args in attempts {
            let p = Process()
            p.executableURL = URL(fileURLWithPath: cli)
            p.arguments = args
            p.currentDirectoryURL = FileManager.default.temporaryDirectory
            p.standardOutput = Pipe(); p.standardError = Pipe(); p.standardInput = FileHandle.nullDevice
            do { try p.run() } catch { log("renew: could not run claude: \(error)"); return false }
            let deadline = Date().addingTimeInterval(60)
            while p.isRunning && Date() < deadline { Thread.sleep(forTimeInterval: 0.2) }
            if p.isRunning { p.terminate(); log("renew: `claude \(args[0])` timed out") }
            if renewed() { log("renew: token renewed via `claude \(args[0])`"); return true }
            log("renew: `claude \(args[0])` exit \(p.isRunning ? -1 : p.terminationStatus), token not renewed")
        }
        return false
    }

    // Only the Claude login (claudeAiOauth.accessToken). Never any other token in the entry, e.g. MCP connector tokens.
    nonisolated static func findToken(_ o: Any) -> String? {
        guard let d = o as? [String: Any], let oauth = d["claudeAiOauth"] as? [String: Any],
              let t = oauth["accessToken"] as? String, !t.isEmpty else { return nil }
        return t
    }

    nonisolated static func hexDecode(_ s: String) -> String? {
        var bytes = [UInt8](); var i = s.startIndex
        while i < s.endIndex {
            let j = s.index(i, offsetBy: 2)
            guard let b = UInt8(s[i..<j], radix: 16) else { return nil }
            bytes.append(b); i = j
        }
        return String(bytes: bytes, encoding: .utf8)
    }

    nonisolated static func log(_ msg: String) {
        let url = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Logs/ClaudeMeter.log")
        let line = "\(Date()) \(msg)\n"
        if let h = try? FileHandle(forWritingTo: url) { h.seekToEndOfFile(); h.write(Data(line.utf8)); try? h.close() }
        else { try? line.write(to: url, atomically: true, encoding: .utf8) }
    }

    nonisolated static func parseDate(_ s: String?) -> Date? {
        guard let s else { return nil }
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        if let d = f.date(from: s) { return d }
        f.formatOptions = [.withInternetDateTime]
        return f.date(from: s)
    }
}

// MARK: - Views

func barColor(_ pct: Double) -> Color {
    pct >= 90 ? .red : pct >= 70 ? .orange : .green
}

func resetText(_ date: Date?, now: Date) -> String {
    guard let date else { return "" }
    let s = Int(date.timeIntervalSince(now))
    if s <= 0 { return "resetting…" }
    let d = s / 86400, h = (s % 86400) / 3600, m = (s % 3600) / 60
    let rel = d > 0 ? "\(d)d \(h)h" : h > 0 ? "\(h)h \(m)m" : "\(m)m"
    let f = DateFormatter()
    f.dateFormat = d > 0 ? "EEE HH:mm" : "HH:mm"
    return "resets in \(rel) · \(f.string(from: date))"
}

struct LimitRow: View {
    let limit: LimitInfo
    let now: Date
    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack {
                Text(limit.title).font(.system(size: 12, weight: .medium))
                Spacer()
                Text("\(Int(limit.utilization.rounded()))%")
                    .font(.system(size: 12, weight: .semibold).monospacedDigit())
                    .foregroundStyle(barColor(limit.utilization))
            }
            GeometryReader { g in
                ZStack(alignment: .leading) {
                    Capsule().fill(Color.primary.opacity(0.1))
                    Capsule().fill(barColor(limit.utilization))
                        .frame(width: max(4, g.size.width * min(limit.utilization, 100) / 100))
                }
            }.frame(height: 6)
            Text(resetText(limit.resetsAt, now: now))
                .font(.system(size: 10)).foregroundStyle(.secondary)
        }
    }
}

struct SessionRow: View {
    let s: SessionInfo
    let now: Date
    var body: some View {
        HStack(spacing: 8) {
            Circle()
                .fill(s.busy ? Color.green : Color.secondary.opacity(0.5))
                .frame(width: 8, height: 8)
                .opacity(s.busy && Int(now.timeIntervalSince1970) % 2 == 0 ? 0.35 : 1)
                .animation(.easeInOut(duration: 0.6), value: now)
            VStack(alignment: .leading, spacing: 1) {
                Text(s.name).font(.system(size: 12, weight: s.busy ? .semibold : .regular)).lineLimit(1)
                Text((s.cwd as NSString).abbreviatingWithTildeInPath)
                    .font(.system(size: 10)).foregroundStyle(.secondary).lineLimit(1).truncationMode(.head)
            }
            Spacer()
            VStack(alignment: .trailing, spacing: 1) {
                Text(s.busy ? "working" : "idle")
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(s.busy ? .green : .secondary)
                if let since = s.since {
                    Text(elapsed(now.timeIntervalSince(since)))
                        .font(.system(size: 10).monospacedDigit()).foregroundStyle(.secondary)
                }
            }
        }
    }
    func elapsed(_ t: TimeInterval) -> String {
        let s = max(0, Int(t))
        if s < 60 { return "\(s)s" }
        if s < 3600 { return "\(s / 60)m \(s % 60)s" }
        if s < 86400 { return "\(s / 3600)h \(s % 3600 / 60)m" }
        return "\(s / 86400)d"
    }
}

struct Panel: View {
    @ObservedObject var store: Store

    var body: some View {
        TimelineView(.periodic(from: .now, by: 1)) { ctx in
            VStack(alignment: .leading, spacing: 12) {
                HStack {
                    Text("Claude").font(.system(size: 14, weight: .bold))
                    Spacer()
                    Text("\(store.busyCount) working · \(store.sessions.count) open")
                        .font(.system(size: 11)).foregroundStyle(.secondary)
                }

                GroupBox {
                    VStack(alignment: .leading, spacing: 10) {
                        if let err = store.limitError {
                            Label(err, systemImage: "exclamationmark.triangle")
                                .font(.system(size: 11)).foregroundStyle(.orange)
                        }
                        if store.limits.isEmpty && store.limitError == nil {
                            Text("Loading usage…").font(.system(size: 11)).foregroundStyle(.secondary)
                        }
                        ForEach(store.limits) { LimitRow(limit: $0, now: ctx.date) }
                    }.padding(4)
                } label: { Text("Plan usage").font(.system(size: 11, weight: .semibold)) }

                GroupBox {
                    VStack(alignment: .leading, spacing: 8) {
                        if store.sessions.isEmpty {
                            Text("No Claude Code sessions running").font(.system(size: 11)).foregroundStyle(.secondary)
                        }
                        ForEach(store.sessions) { SessionRow(s: $0, now: ctx.date) }
                    }.padding(4)
                } label: { Text("Sessions").font(.system(size: 11, weight: .semibold)) }

                HStack {
                    if let t = store.lastLimitFetch {
                        Text("Usage updated \(t.formatted(date: .omitted, time: .shortened))")
                            .font(.system(size: 10)).foregroundStyle(.secondary)
                    }
                    Spacer()
                    Button { Task { await store.refreshLimits() } } label: { Image(systemName: "arrow.clockwise") }
                        .buttonStyle(.borderless).help("Refresh usage")
                    Button { NSApp.terminate(nil) } label: { Image(systemName: "power") }
                        .buttonStyle(.borderless).help("Quit")
                }
            }
            .padding(14)
            .frame(width: 340)
        }
    }
}

struct MenuLabel: View {
    @ObservedObject var store: Store
    var body: some View {
        let pct = store.fiveHour.map { "\(Int($0.utilization.rounded()))%" } ?? "–"
        Text(store.busyCount > 0 ? "✳︎ \(store.busyCount) · \(pct)" : "✳︎ \(pct)")
            .monospacedDigit()
    }
}

// MARK: - Desktop widget

struct Ring: View {
    let limit: LimitInfo
    let now: Date
    var diameter: CGFloat = 54
    var shortTitle: String {
        switch limit.id {
        case "five_hour": return "5-hour"
        case "seven_day": return "Weekly"
        default: return limit.title.replacingOccurrences(of: "Weekly · ", with: "")
        }
    }
    var resetShort: String {
        guard let d = limit.resetsAt else { return " " }
        let s = Int(d.timeIntervalSince(now))
        if s <= 0 { return "resetting" }
        let days = s / 86400, h = s % 86400 / 3600, m = s % 3600 / 60
        return days > 0 ? "\(days)d \(h)h" : h > 0 ? "\(h)h \(m)m" : "\(m)m"
    }
    var body: some View {
        let color = barColor(limit.utilization)
        VStack(spacing: 3) {
            ZStack {
                Circle().stroke(Color.primary.opacity(0.1), lineWidth: 6)
                Circle()
                    .trim(from: 0, to: max(0.005, min(limit.utilization, 100) / 100))
                    .stroke(color, style: StrokeStyle(lineWidth: 6, lineCap: .round))
                    .rotationEffect(.degrees(-90))
                Text("\(Int(limit.utilization.rounded()))%")
                    .font(.system(size: diameter > 48 ? 14 : 11, weight: .bold, design: .rounded).monospacedDigit())
                    .foregroundStyle(limit.utilization >= 90 ? Color.red : Color.primary)
            }
            .frame(width: diameter, height: diameter)
            Text(shortTitle).font(.system(size: 10, weight: .semibold)).lineLimit(1)
            Text(resetShort).font(.system(size: 9).monospacedDigit()).foregroundStyle(.secondary)
        }
        .frame(maxWidth: .infinity)
    }
}

// Medium-widget-sized card (344×164, like Weather / Up Next), inset 8pt in a 360×180 grid cell.
struct WidgetView: View {
    @ObservedObject var store: Store

    var body: some View {
        TimelineView(.periodic(from: .now, by: 1)) { ctx in
            HStack(alignment: .top, spacing: 12) {
                // Left: title + usage rings
                VStack(alignment: .leading, spacing: 8) {
                    HStack(spacing: 4) {
                        Text("✳︎").foregroundStyle(Color(red: 0.85, green: 0.47, blue: 0.34))
                        Text("Claude")
                    }
                    .font(.system(size: 14, weight: .bold))
                    Spacer(minLength: 0)
                    if let err = store.limitError {
                        Label(err, systemImage: "exclamationmark.triangle")
                            .font(.system(size: 10)).foregroundStyle(.orange).lineLimit(5)
                    } else if store.limits.isEmpty {
                        Text("Loading usage…").font(.system(size: 10)).foregroundStyle(.secondary)
                    } else {
                        HStack(alignment: .top, spacing: 4) {
                            ForEach(store.limits) {
                                Ring(limit: $0, now: ctx.date, diameter: store.limits.count > 2 ? 40 : 54)
                            }
                        }
                    }
                    Spacer(minLength: 0)
                }
                .frame(width: 150)

                Rectangle().fill(Color.primary.opacity(0.08)).frame(width: 1)

                // Right: sessions
                VStack(alignment: .leading, spacing: 5) {
                    Text(store.busyCount > 0 ? "\(store.busyCount) WORKING" : "ALL IDLE")
                        .font(.system(size: 10, weight: .bold))
                        .foregroundStyle(store.busyCount > 0 ? Color.green : Color.secondary)
                    let rows = rowsToShow()
                    ForEach(rows.shown) { s in
                        HStack(spacing: 6) {
                            Circle()
                                .fill(s.busy ? Color.green : Color.primary.opacity(0.25))
                                .frame(width: 6, height: 6)
                                .opacity(s.busy && Int(ctx.date.timeIntervalSince1970) % 2 == 0 ? 0.35 : 1)
                                .animation(.easeInOut(duration: 0.6), value: ctx.date)
                            Text(s.name)
                                .font(.system(size: 11, weight: s.busy ? .semibold : .regular)).lineLimit(1)
                            Spacer(minLength: 4)
                            Text(s.busy ? "now" : elapsedShort(s.since, ctx.date))
                                .font(.system(size: 10).monospacedDigit())
                                .foregroundStyle(s.busy ? Color.green : Color.secondary)
                        }
                    }
                    if rows.hidden > 0 {
                        Text("+ \(rows.hidden) more").font(.system(size: 9)).foregroundStyle(.secondary)
                    }
                    if store.sessions.isEmpty {
                        Text("No sessions").font(.system(size: 10)).foregroundStyle(.secondary)
                    }
                    Spacer(minLength: 0)
                }
            }
            .padding(14)
            .frame(width: 344, height: 164, alignment: .topLeading)
            .background(CardBackground())
            .clipShape(RoundedRectangle(cornerRadius: 22, style: .continuous))
            .contextMenu {
                Button("Refresh usage") { Task { await store.refreshLimits() } }
                Button("Move under Weather") { (NSApp.delegate as? AppDelegate)?.placeUnderWeather() }
                Button("Quit ClaudeMeter") { NSApp.terminate(nil) }
            }
            .padding(8)
        }
    }

    // Busy sessions first, then most recently active; at most 6 lines including the "+ N more" line.
    func rowsToShow() -> (shown: [SessionInfo], hidden: Int) {
        let busy = store.sessions.filter(\.busy)
        let idle = store.sessions.filter { !$0.busy }
            .sorted { ($0.since ?? .distantPast) > ($1.since ?? .distantPast) }
        let all = busy + idle
        let cap = all.count > 6 ? 5 : 6
        return (Array(all.prefix(cap)), max(0, all.count - cap))
    }

    func elapsedShort(_ since: Date?, _ now: Date) -> String {
        guard let since else { return "idle" }
        let s = max(0, Int(now.timeIntervalSince(since)))
        if s < 60 { return "\(s)s" }
        if s < 3600 { return "\(s / 60)m" }
        if s < 86400 { return "\(s / 3600)h" }
        return "\(s / 86400)d"
    }
}

// White card like Calendar / Reminders; dark grey in Dark Mode.
struct CardBackground: View {
    @Environment(\.colorScheme) var scheme
    var body: some View {
        scheme == .dark ? Color(white: 0.13) : Color.white
    }
}

// Left-drag anywhere on the card moves the window (SwiftUI swallows the click otherwise);
// the app delegate snaps it to the widget grid once the drag ends. Right-click still opens the menu.
final class DragHostingView<V: View>: NSHostingView<V> {
    override var mouseDownCanMoveWindow: Bool { true }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    override func mouseDown(with event: NSEvent) {
        window?.performDrag(with: event)
        (NSApp.delegate as? AppDelegate)?.scheduleSnap()
    }
}

final class WidgetWindow: NSWindow {
    override var canBecomeKey: Bool { true }   // so the right-click menu works
}

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    var window: WidgetWindow!
    let cell: CGFloat = 180                       // macOS desktop widget grid cell (window incl. 8pt inset)
    let size = NSSize(width: 360, height: 180)    // medium widget
    var snapWork: DispatchWorkItem?

    func applicationDidFinishLaunching(_ note: Notification) {
        let host = DragHostingView(rootView: WidgetView(store: Store.shared))
        window = WidgetWindow(contentRect: NSRect(origin: .zero, size: size),
                              styleMask: [.borderless], backing: .buffered, defer: false)
        window.contentView = host
        window.isOpaque = false
        window.backgroundColor = .clear
        window.hasShadow = false
        window.isMovableByWindowBackground = true
        // Same layer as the system desktop widgets: above wallpaper and icons, below app windows, on every Space.
        window.level = NSWindow.Level(rawValue: Int(CGWindowLevelForKey(.desktopIconWindow)) + 1)
        window.collectionBehavior = [.canJoinAllSpaces, .stationary, .ignoresCycle]
        let restored = window.setFrameUsingName("ClaudeMeterWidget.v3")
        window.setFrameAutosaveName("ClaudeMeterWidget.v3")
        window.setContentSize(size)
        if !restored || overlapsSystemWidget() { placeUnderWeather() }
        window.orderFront(nil)
        Store.log("widget window \(window.frame)")

        NotificationCenter.default.addObserver(forName: NSWindow.didMoveNotification, object: window, queue: .main) { [weak self] _ in
            Task { @MainActor in self?.scheduleSnap() }
        }
    }

    /// Frames of the system desktop widgets, in CoreGraphics (top-left origin) coordinates.
    func systemWidgets() -> [(name: String, rect: CGRect)] {
        // .optionAll: widgets count as off-screen while app windows cover the desktop
        let list = CGWindowListCopyWindowInfo([.optionAll], kCGNullWindowID) as? [[String: Any]] ?? []
        return list.compactMap { w in
            guard let owner = w[kCGWindowOwnerName as String] as? String, owner.hasPrefix("Notification Cent"),
                  (w[kCGWindowLayer as String] as? Int ?? 0) < 0,
                  let b = w[kCGWindowBounds as String] as? [String: CGFloat] else { return nil }
            return ((w[kCGWindowName as String] as? String) ?? "",
                    CGRect(x: b["X"] ?? 0, y: b["Y"] ?? 0, width: b["Width"] ?? 0, height: b["Height"] ?? 0))
        }
    }

    func overlapsSystemWidget() -> Bool {
        guard let screenH = NSScreen.screens.first?.frame.height else { return false }
        let f = window.frame
        let mine = CGRect(x: f.minX, y: screenH - f.maxY, width: f.width, height: f.height).insetBy(dx: 10, dy: 10)
        return systemWidgets().contains { $0.rect.intersects(mine) }
    }

    func setTopLeft(cgX: CGFloat, cgY: CGFloat) {
        guard let screenH = NSScreen.screens.first?.frame.height else { return }
        window.setFrame(NSRect(x: cgX, y: screenH - cgY - size.height, width: size.width, height: size.height),
                        display: true)
    }

    func placeUnderWeather() {
        let widgets = systemWidgets()
        if let weather = widgets.first(where: { $0.name.localizedCaseInsensitiveContains("weather") }) {
            setTopLeft(cgX: weather.rect.minX, cgY: weather.rect.maxY)
        } else if let first = widgets.min(by: { ($0.rect.minY, $0.rect.minX) < ($1.rect.minY, $1.rect.minX) }) {
            setTopLeft(cgX: first.rect.minX + cell, cgY: first.rect.minY + cell)
        } else if let v = NSScreen.main?.visibleFrame {
            window.setFrameTopLeftPoint(NSPoint(x: v.minX + 8, y: v.maxY - 8))
        }
    }

    // After a drag, snap onto the same 180pt grid the system widgets use.
    func scheduleSnap() {
        snapWork?.cancel()
        let work = DispatchWorkItem { [weak self] in
            MainActor.assumeIsolated {
                guard let self, NSEvent.pressedMouseButtons == 0,
                      let screenH = NSScreen.screens.first?.frame.height else { return }
                let widgets = self.systemWidgets()
                let ox = widgets.map(\.rect.minX).min() ?? 8
                let oy = widgets.map(\.rect.minY).min() ?? 41
                let cgX = self.window.frame.minX, cgY = screenH - self.window.frame.maxY
                let sx = ox + ((cgX - ox) / self.cell).rounded() * self.cell
                let sy = oy + ((cgY - oy) / self.cell).rounded() * self.cell
                if abs(sx - cgX) > 0.5 || abs(sy - cgY) > 0.5 { self.setTopLeft(cgX: sx, cgY: sy) }
            }
        }
        snapWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.4, execute: work)
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        window?.orderFront(nil); return true
    }
}

@main
struct ClaudeMeterApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) var delegate

    var body: some Scene {
        MenuBarExtra {
            Panel(store: Store.shared)
        } label: {
            MenuLabel(store: Store.shared)
        }
        .menuBarExtraStyle(.window)
    }
}
extension String: @retroactive Error {}
