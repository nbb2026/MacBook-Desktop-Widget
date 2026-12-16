// Claude widget: Claude Code session status + plan usage limits.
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
    var host: String? = nil   // the desktop app's id for the session ("local_…"), if it runs there
    var busy: Bool { status == "busy" }
}

struct LimitInfo: Identifiable {
    let id: String       // API key, e.g. five_hour, seven_day, seven_day_opus
    let utilization: Double
    let resetsAt: Date?
    var label: String? = nil   // set for per-model / per-surface limits, e.g. "Weekly · Fable"

    var title: String {
        if let label { return label }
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
    @Published var needsLogin = false     // the CLI is signed out: the card offers "Sign in"
    @Published var signingIn = false
    var frames: [String: CGRect] = [:]    // button frames in the widget, for click hit-testing
    @Published var lastLimitFetch: Date?

    private var sessionTimer: Timer?
    private var limitTimer: Timer?
    private var backoffUntil = Date.distantPast
    private var retryAfter: TimeInterval?
    private var lastRenewAttempt = Date.distantPast   // at most one renewal attempt per 30 min

    init() {
        if let data = UserDefaults.standard.data(forKey: "usage.last"), let cached = Self.parseLimits(data) {
            limits = cached
            lastLimitFetch = UserDefaults.standard.object(forKey: "usage.lastAt") as? Date
        }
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
    // MARK: Session list on the card: selection, scrolling, opening

    static let sessionRowHeight: CGFloat = 19
    static let sessionRowsShown = 6
    @Published var selectedSession: Int?      // pid
    @Published var sessionScroll: CGFloat = 0

    /// Busy sessions first, then the most recently active.
    var orderedSessions: [SessionInfo] {
        sessions.filter(\.busy) + sessions.filter { !$0.busy }
            .sorted { ($0.since ?? .distantPast) > ($1.since ?? .distantPast) }
    }

    var maxSessionScroll: CGFloat {
        max(0, CGFloat(sessions.count - Self.sessionRowsShown) * Self.sessionRowHeight)
    }

    func scrollSessions(by dy: CGFloat) {
        let now = min(max(0, sessionScroll), maxSessionScroll)
        let new = min(max(0, now - dy), maxSessionScroll)
        if new != now { sessionScroll = new }
    }

    /// A click on the card (window coordinates): select the row under it, open it on a double-click.
    func clickSession(at p: CGPoint, count: Int) {
        guard let list = frames["sessions"], list.contains(p) else { selectedSession = nil; return }
        let all = orderedSessions
        let offset = min(max(0, sessionScroll), maxSessionScroll)
        let i = Int((p.y - list.minY + offset) / Self.sessionRowHeight)
        guard all.indices.contains(i) else { selectedSession = nil; return }
        selectedSession = all[i].id
        if count >= 2 { open(all[i]) }
    }

    /// Up / down arrows: move the selection and keep it in view.
    func moveSessionSelection(down: Bool) {
        let all = orderedSessions
        guard !all.isEmpty else { return }
        var i = all.firstIndex { $0.id == selectedSession } ?? (down ? -1 : all.count)
        i = min(max(0, i + (down ? 1 : -1)), all.count - 1)
        selectedSession = all[i].id
        let h = Self.sessionRowHeight, top = CGFloat(i) * h
        var offset = min(max(0, sessionScroll), maxSessionScroll)
        if top < offset { offset = top }
        if top + h > offset + CGFloat(Self.sessionRowsShown) * h { offset = top + h - CGFloat(Self.sessionRowsShown) * h }
        if offset != sessionScroll { sessionScroll = offset }
    }

    func openSelectedSession() {
        if let s = sessions.first(where: { $0.id == selectedSession }) { open(s) }
    }

    /// Show the session in the Claude desktop app; a session running elsewhere (a terminal) opens its folder.
    func open(_ s: SessionInfo) {
        if let host = s.host, host.range(of: "^local_[A-Za-z0-9-]+$", options: .regularExpression) != nil,
           let url = URL(string: "claude://code/continue?session=\(host)") {
            NSWorkspace.shared.open(url)
        } else if !s.cwd.isEmpty {
            NSWorkspace.shared.open(URL(fileURLWithPath: s.cwd))
        }
    }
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
                                   since: ms.map { Date(timeIntervalSince1970: $0 / 1000) },
                                   host: d["hostSessionId"] as? String))
        }
        sessions = out.sorted { ($0.busy ? 0 : 1, $0.name) < ($1.busy ? 0 : 1, $1.name) }
    }

    /// Start the Claude Code CLI's own sign-in (`claude auth login`). It opens the sign-in page in the
    /// browser; the user approves there, the CLI stores the login, and the card reloads.
    func signIn() {
        guard !signingIn else { return }
        signingIn = true
        Task.detached {
            let ok = Self.runCLILogin()
            await MainActor.run {
                self.signingIn = false
                if !ok { self.limitError = "Sign-in did not finish. Click to try again, or run `claude` in Terminal and type /login." }
            }
            await self.refreshLimits(force: true)
        }
    }

    nonisolated static func runCLILogin() -> Bool {
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        guard let cli = [home + "/.local/bin/claude", "/opt/homebrew/bin/claude", "/usr/local/bin/claude"]
            .first(where: { FileManager.default.isExecutableFile(atPath: $0) }) else {
            log("login: claude CLI not found"); return false
        }
        let p = Process()
        p.executableURL = URL(fileURLWithPath: cli)
        p.arguments = ["auth", "login", "--claudeai"]
        p.currentDirectoryURL = FileManager.default.temporaryDirectory
        p.standardOutput = FileHandle.nullDevice; p.standardError = FileHandle.nullDevice
        p.standardInput = FileHandle.nullDevice
        do { try p.run() } catch { log("login: could not run claude: \(error)"); return false }
        let deadline = Date().addingTimeInterval(300)   // time to approve in the browser
        while p.isRunning && Date() < deadline { Thread.sleep(forTimeInterval: 0.5) }
        if p.isRunning { p.terminate(); log("login: timed out waiting for the browser sign-in"); return false }
        log("login: `claude auth login` exit \(p.terminationStatus)")
        if case .success = readToken() { return true }
        return false
    }

    func refreshLimits(force: Bool = false) async {
        if !force, Date() < backoffUntil { return }
        var cred: Cred
        switch await Task.detached(operation: { Self.readToken() }).value {
        case .success(let c): cred = c
        case .failure(let why): limitError = why; needsLogin = true; return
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
                if code == 429 {   // rate limited: wait before asking again
                    let wait = max(retryAfter ?? 0, 300)
                    backoffUntil = Date().addingTimeInterval(wait)
                    if limits.isEmpty { limitError = "Usage service is busy (429). Retrying in \(Int(wait / 60)) min." }
                } else if code == 401 {
                    limitError = "Login expired and could not be renewed."
                    needsLogin = true
                } else if limits.isEmpty {
                    limitError = "Usage API returned HTTP \(code)"
                }
                return   // otherwise keep showing the last good numbers
            }
            guard let out = Self.parseLimits(data) else { return }
            limits = out
            limitError = nil
            needsLogin = false
            lastLimitFetch = Date()
            // Remembered so the card has numbers right after launch and while the service is refusing requests.
            UserDefaults.standard.set(data, forKey: "usage.last")
            UserDefaults.standard.set(Date(), forKey: "usage.lastAt")
        } catch {
            if limits.isEmpty { limitError = error.localizedDescription }
        }
    }

    /// Limits from a usage response. Prefers the `limits` list (it carries per-model limits such as Fable).
    nonisolated static func parseLimits(_ data: Data) -> [LimitInfo]? {
        guard let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return nil }
        var out: [LimitInfo] = []
        for item in obj["limits"] as? [[String: Any]] ?? [] {
            guard let kind = item["kind"] as? String,
                  let pct = (item["percent"] as? NSNumber)?.doubleValue else { continue }
            let resets = Self.parseDate(item["resets_at"] as? String)
            switch kind {
            case "session":    out.append(LimitInfo(id: "five_hour", utilization: pct, resetsAt: resets))
            case "weekly_all": out.append(LimitInfo(id: "seven_day", utilization: pct, resetsAt: resets))
            default:
                let scope = item["scope"] as? [String: Any]
                let name = ((scope?["model"] as? [String: Any])?["display_name"] as? String)
                    ?? ((scope?["surface"] as? [String: Any])?["display_name"] as? String)
                    ?? (scope?["surface"] as? String)
                    ?? kind.replacingOccurrences(of: "_", with: " ").capitalized
                let prefix = (item["group"] as? String) == "weekly" ? "Weekly · " : ""
                out.append(LimitInfo(id: "\(kind):\(name)", utilization: pct, resetsAt: resets, label: prefix + name))
            }
        }
        if out.isEmpty {   // older response shape: one top-level object per limit
            for (k, v) in obj {
                guard let d = v as? [String: Any], let u = d["utilization"] as? Double else { continue }
                out.append(LimitInfo(id: k, utilization: u, resetsAt: Self.parseDate(d["resets_at"] as? String)))
            }
            out.sort { ($0.order, $0.id) < ($1.order, $1.id) }
        }
        return out
    }

    func fetchUsage(_ token: String) async throws -> (Data, Int) {
        var req = URLRequest(url: URL(string: "https://api.anthropic.com/api/oauth/usage")!)
        req.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        req.setValue("oauth-2025-04-20", forHTTPHeaderField: "anthropic-beta")
        req.timeoutInterval = 20
        let (data, resp) = try await URLSession.shared.data(for: req)
        let http = resp as? HTTPURLResponse
        retryAfter = http?.value(forHTTPHeaderField: "Retry-After").flatMap(TimeInterval.init)
        return (data, http?.statusCode ?? 0)
    }

    // Returns the OAuth access token, or a human-readable reason it could not be read.
    // Diagnostics (exit status, stderr, JSON key names — never the secret) go to ~/Library/Logs/MacBookDesktopWidget.log.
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
        return .failure("Claude Code is signed out on this Mac.")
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
        let url = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Logs/MacBookDesktopWidget.log")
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
                    Button { Task { await store.refreshLimits(force: true) } } label: { Image(systemName: "arrow.clockwise") }
                        .buttonStyle(.borderless).help("Refresh usage")
                    Menu {
                        WidgetToggles()
                    } label: { Image(systemName: "rectangle.3.group") }
                        .menuStyle(.borderlessButton).fixedSize().help("Desktop widgets")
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

/// The Mac's memory in use, as Activity Monitor counts "Memory Used": app memory + wired + compressed.
enum MemoryUsage {
    static func read() -> (used: Double, total: Double)? {
        var stats = vm_statistics64()
        var count = mach_msg_type_number_t(MemoryLayout<vm_statistics64>.size / MemoryLayout<integer_t>.size)
        let ok = withUnsafeMutablePointer(to: &stats) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                host_statistics64(mach_host_self(), HOST_VM_INFO64, $0, &count)
            }
        }
        guard ok == KERN_SUCCESS else { return nil }
        let page = Double(vm_kernel_page_size)
        let app = Double(stats.internal_page_count) - Double(stats.purgeable_count)
        let used = (app + Double(stats.wire_count) + Double(stats.compressor_page_count)) * page
        return (used, Double(ProcessInfo.processInfo.physicalMemory))
    }
}

/// The RAM ring, in the same style as the usage rings.
struct MemoryRing: View {
    let now: Date
    let diameter: CGFloat
    var body: some View {
        let m = MemoryUsage.read()
        let pct = m.map { $0.used / $0.total * 100 } ?? 0
        let color = barColor(pct)
        VStack(spacing: 3) {
            ZStack {
                Circle().stroke(Color.primary.opacity(0.1), lineWidth: 6)
                Circle()
                    .trim(from: 0, to: max(0.005, min(pct, 100) / 100))
                    .stroke(color, style: StrokeStyle(lineWidth: 6, lineCap: .round))
                    .rotationEffect(.degrees(-90))
                Text("\(Int(pct.rounded()))%")
                    .font(.system(size: diameter > 48 ? 14 : 11, weight: .bold, design: .rounded).monospacedDigit())
                    .foregroundStyle(pct >= 90 ? Color.red : Color.primary)
            }
            .frame(width: diameter, height: diameter)
            Text("RAM").font(.system(size: 10, weight: .semibold)).lineLimit(1)
            Text(m.map { String(format: "%.1f / %.0f GB", $0.used / 1_073_741_824, $0.total / 1_073_741_824) } ?? " ")
                .font(.system(size: 9).monospacedDigit()).foregroundStyle(.secondary).lineLimit(1)
        }
        .frame(maxWidth: .infinity)
        .help("Memory used on this Mac (app memory + wired + compressed), as in Activity Monitor")
    }
}

// Three grid cells wide (524×164 card, inset 8pt in a 540×180 window): the Mac's RAM and the usage rings
// on the left, the sessions on the right.
struct ClaudeWidgetView: View {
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
                        Label(store.signingIn ? "Finish signing in in your browser…" : err,
                              systemImage: "exclamationmark.triangle")
                            .font(.system(size: 10)).foregroundStyle(.orange).lineLimit(4)
                        if store.needsLogin && !store.signingIn {
                            CardButton(id: "signin", title: "Sign in", symbol: "person.crop.circle.badge.checkmark",
                                       prominent: true)
                        }
                    } else if store.limits.isEmpty {
                        Text("Loading usage…").font(.system(size: 10)).foregroundStyle(.secondary)
                    } else {
                        HStack(alignment: .top, spacing: 4) {
                            MemoryRing(now: ctx.date, diameter: store.limits.count > 3 ? 42 : 54)
                            ForEach(store.limits) {
                                Ring(limit: $0, now: ctx.date, diameter: store.limits.count > 3 ? 42 : 54)
                            }
                        }
                    }
                    Spacer(minLength: 0)
                }
                .frame(width: 290, alignment: .leading)

                Rectangle().fill(Color.primary.opacity(0.08)).frame(width: 1)

                // Right: sessions
                VStack(alignment: .leading, spacing: 5) {
                    Text(store.busyCount > 0 ? "\(store.busyCount) WORKING" : "ALL IDLE")
                        .font(.system(size: 10, weight: .bold))
                        .foregroundStyle(store.busyCount > 0 ? Color.green : Color.secondary)
                    let all = store.orderedSessions
                    let rowH = Store.sessionRowHeight, shown = CGFloat(Store.sessionRowsShown) * rowH
                    let maxOffset = store.maxSessionScroll
                    let offset = min(max(0, store.sessionScroll), maxOffset)
                    ZStack(alignment: .topTrailing) {
                        VStack(spacing: 0) {
                            ForEach(all) { s in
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
                                .padding(.horizontal, 5)
                                .frame(height: rowH)
                                .background(RoundedRectangle(cornerRadius: 5, style: .continuous)
                                    .fill(store.selectedSession == s.id ? Color.accentColor.opacity(0.22) : Color.clear))
                            }
                        }
                        .padding(.trailing, maxOffset > 0 ? 8 : 0)
                        .offset(y: -offset)
                        .frame(height: shown, alignment: .top)
                        if maxOffset > 0 {   // scrollbar: a track with a thumb sized to the part in view
                            let thumb = max(16, shown * shown / (CGFloat(all.count) * rowH))
                            Capsule().fill(Color.primary.opacity(0.07)).frame(width: 3, height: shown)
                            Capsule().fill(Color.primary.opacity(0.35)).frame(width: 3, height: thumb)
                                .offset(y: (shown - thumb) * offset / maxOffset)
                        }
                    }
                    .frame(height: shown, alignment: .top)
                    .clipped()
                    .padding(.leading, -5)
                    .background(GeometryReader { g in
                        Color.clear.preference(key: RowFramesKey.self, value: ["sessions": g.frame(in: .global)])
                    })
                    if store.sessions.isEmpty {
                        Text("No sessions").font(.system(size: 10)).foregroundStyle(.secondary)
                    }
                    Spacer(minLength: 0)
                }
            }
            .padding(14)
            .frame(width: 524, height: 164, alignment: .topLeading)
            .background(CardBackground())
            .clipShape(RoundedRectangle(cornerRadius: 22, style: .continuous))
            .onPreferenceChange(RowFramesKey.self) { frames in
                MainActor.assumeIsolated { Store.shared.frames = frames }
            }
            .contextMenu {
                Button("Refresh usage") { Task { await store.refreshLimits(force: true) } }
                if store.needsLogin { Button("Sign in to Claude") { store.signIn() } }
                Button("Move under Weather") { WidgetManager.shared.placeDefault(.claude) }
                Button("Hide this widget") { WidgetManager.shared.setVisible(.claude, false) }
                Button("Quit MacBook Desktop Widget") { NSApp.terminate(nil) }
            }
            .padding(8)
        }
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
