// Genshin widget: status of the daily BetterGI "one-dragon" run on a Windows PC, read over ssh.
// Every few minutes the app runs one read-only PowerShell query on the PC (host alias from ~/.ssh/config,
// default "winpc"; change with `defaults write io.github.nbb2026.macbookdesktopwidget genshin.host <alias>`).
// It reads the scheduler's log, the scheduled task's next run time and today's BetterGI log (resin, domain
// runs, current step). Primogems are shown when a BetterGI script has logged a line "PRIMOGEMS=<number>".
// Two buttons act on the PC: "Run now" starts the daily scheduled task at once, and "Schedule" registers a
// one-time task "BetterGI OneDragon Manual" (same script and account as the daily task) at a chosen time.
// When the launcher offers a newer game version than the PC has, "Update to x.y" starts the PC task
// "BetterGI Game Update" (update-game.ps1 in the AI4game repo), which updates through the miHoYo Launcher.

import SwiftUI
import AppKit

struct GenshinStatus {
    enum State { case done, running, waiting, skipped, problem, notToday, unknown }
    var state: State = .unknown
    var headline = "No data yet"
    var detail = ""
    var step: String?
    var resin: Int?
    var condensed: Int?
    var runs: Int?
    var next: Date?
    var manual: Date?        // a one-time run scheduled from the widget (or by hand), if any
    var gameVersion: String? // installed on the PC
    var latestVersion: String? // what the launcher's API offers
    var canUpdate = false    // the PC has the "BetterGI Game Update" task (update-game.ps1)
    var updating = false
    var updateFailed: String? // today's last update attempt failed: why
    var updateDetail = ""     // "7.2.0 -> 7.3.0 · since 12:05" while updating
    var updatePercent: Double? // from update-progress.txt (the launcher's panel, read by OCR on the PC)
    var updateAvailable: Bool {
        guard let g = gameVersion, let l = latestVersion, !updating else { return false }
        return g.compare(l, options: .numeric) == .orderedAscending
    }
    var primogems: Int?
    var fates: Int?          // Intertwined Fate
    var primoDate: Date?
    var fetched: Date?
}

@MainActor
final class GenshinStore: ObservableObject {
    static let shared = GenshinStore()
    @Published var status = GenshinStatus()
    @Published var error: String?
    private var timer: Timer?
    @Published var busy = false           // a fetch is running
    @Published var acting = false         // Run now / Schedule is talking to the PC
    @Published var note: String?          // short result of the last action, shown for a few seconds
    var frames: [String: CGRect] = [:]    // button frames in the widget, for click hit-testing
    private var lastTry = Date.distantPast
    private let d = UserDefaults.standard

    // Read-only status query. ASCII only (Chinese log text is matched with \u escapes) because it is piped
    // to PowerShell over ssh, where the console code page would mangle anything else.
    nonisolated static let script = #"""
    [Console]::OutputEncoding=[Text.Encoding]::UTF8
    $ProgressPreference='SilentlyContinue'
    $o=@{}
    $o.now=(Get-Date).ToString('yyyy-MM-ddTHH:mm:sszzz')
    $o.game=[bool](Get-Process YuanShen,GenshinImpact -ErrorAction SilentlyContinue)
    $o.bgi=[bool](Get-Process BetterGI -ErrorAction SilentlyContinue)
    $s=Join-Path $env:USERPROFILE 'BetterGI-Schedule\schedule.log'
    $o.sched=@(); if(Test-Path $s){$o.sched=@(Get-Content $s -Tail 12 -Encoding UTF8 | ForEach-Object { "$_" })}
    $t=Get-ScheduledTaskInfo -TaskName 'BetterGI Daily OneDragon' -ErrorAction SilentlyContinue
    if($t){$o.next=$t.NextRunTime.ToString('yyyy-MM-ddTHH:mm:sszzz')}
    $mt=@(Get-ScheduledTask -TaskName 'BetterGI OneDragon *' -ErrorAction SilentlyContinue | Get-ScheduledTaskInfo | Where-Object { $_.NextRunTime -and $_.NextRunTime -gt (Get-Date) } | Sort-Object NextRunTime)
    if($mt.Count -gt 0){$o.manual=$mt[0].NextRunTime.ToString('yyyy-MM-ddTHH:mm:sszzz')}
    $cf='D:\Program Files (x86)\Genshin\Genshin Impact\Genshin Impact Game\config.ini'
    $gv=@(Get-Content $cf -ErrorAction SilentlyContinue | Where-Object { $_ -like 'game_version=*' }); if($gv.Count -gt 0){$o.gv=$gv[0].Substring(13).Trim()}
    $lc=Join-Path $env:USERPROFILE 'BetterGI-Schedule\latest-version.txt'
    if(-not (Test-Path $lc) -or ((Get-Date)-(Get-Item $lc).LastWriteTime).TotalMinutes -gt 30){ try{ [Net.ServicePointManager]::SecurityProtocol=[Net.SecurityProtocolType]::Tls12
    $r=Invoke-RestMethod 'https://hyp-api.mihoyo.com/hyp/hyp-connect/api/getGameBranches?launcher_id=jGHBHlcOq1' -TimeoutSec 15
    $v=($r.data.game_branches | Where-Object { $_.game.biz -eq 'hk4e_cn' }).main.tag; if($v){Set-Content $lc $v} }catch{} }
    if(Test-Path $lc){$o.latest=(Get-Content $lc | Select-Object -First 1).Trim()}
    $u=Get-ScheduledTask -TaskName 'BetterGI Game Update' -ErrorAction SilentlyContinue
    $o.updTask=[bool]$u; if($u){$o.updRunning=($u.State -eq 'Running')}
    $pf=Join-Path $env:USERPROFILE 'BetterGI-Schedule\update-progress.txt'
    if((Test-Path $pf) -and ((Get-Date)-(Get-Item $pf).LastWriteTime).TotalMinutes -lt 3){$o.updProg="$(@(Get-Content $pf)[0])"}
    $logs=@(Get-ChildItem 'E:\BetterGI\log\better-genshin-impact*.log' -ErrorAction SilentlyContinue | Sort-Object Name -Descending | Select-Object -First 10)
    if($logs.Count -gt 0){
    $f=$logs[0]; $o.logDate=$f.BaseName.Substring($f.BaseName.Length-8)
    $m=@(Select-String -Path $f.FullName -Encoding UTF8 -Pattern '\u539f\u7cb9\u6811\u8102\uff1a(\d+)\uff0c\u6d53\u7f29\u6811\u8102\uff1a(\d+)')
    if($m.Count -gt 0){$l=$m[$m.Count-1]; $o.resin=[int]$l.Matches[0].Groups[1].Value; $o.condensed=[int]$l.Matches[0].Groups[2].Value}
    $o.runs=@(Select-String -Path $f.FullName -Encoding UTF8 -Pattern '\u4f7f\u7528.*\u6570\u91cf').Count
    $st=@(Select-String -Path $f.FullName -Encoding UTF8 -Pattern '^\u2192\s*(.+)$')
    if($st.Count -gt 0){$o.step=$st[$st.Count-1].Matches[0].Groups[1].Value}
    foreach($g in $logs){$p=@(Select-String -Path $g.FullName -Encoding UTF8 -Pattern 'PRIMOGEMS=(\d+)'); if($p.Count -gt 0){$o.primogems=[int]$p[$p.Count-1].Matches[0].Groups[1].Value; $o.primoDate=$g.BaseName.Substring($g.BaseName.Length-8)
    $q=@(Select-String -Path $g.FullName -Encoding UTF8 -Pattern 'INTERTWINED_FATE=(\d+)'); if($q.Count -eq 0){$q=@(Select-String -Path $g.FullName -Encoding UTF8 -Pattern 'PRIMOGEM_OCR .*\d+:\d+ \| \d+:(\d+)\s*$')}
    if($q.Count -gt 0){$o.fates=[int]$q[$q.Count-1].Matches[0].Groups[1].Value}
    break}}
    }
    'BGI-JSON:'+($o | ConvertTo-Json -Compress)
    """#

    init() {
        if let cached = d.data(forKey: "genshin.last"), let at = d.object(forKey: "genshin.lastAt") as? Date,
           let s = Self.parse(cached, fetched: at) { status = s }
        timer = Timer.scheduledTimer(withTimeInterval: 15, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.tick() }
        }
        refresh()
    }

    // Every 5 minutes; every 30 s while a run is in progress or about to start.
    private func tick() {
        let now = Date()
        var interval: TimeInterval = 300
        if status.state == .running || status.state == .waiting { interval = 30 }
        if let n = status.next, n.timeIntervalSince(now) < 60, now.timeIntervalSince(n) < 600 { interval = 30 }
        if now.timeIntervalSince(lastTry) >= interval { refresh() }
    }

    func refresh() {
        guard !busy else { return }
        busy = true
        lastTry = Date()
        let host = d.string(forKey: "genshin.host") ?? "winpc"
        Task.detached {
            let result = Self.query(host: host)
            await MainActor.run {
                self.busy = false
                switch result {
                case .success(let data):
                    if let s = Self.parse(data, fetched: Date()) {
                        self.status = s
                        self.error = nil
                        self.d.set(data, forKey: "genshin.last")
                        self.d.set(Date(), forKey: "genshin.lastAt")
                    } else { self.error = "Unexpected reply from the PC" }
                case .failure(let msg):
                    if self.error != msg { Store.log("genshin: \(msg)") }
                    self.error = msg
                }
            }
        }
    }

    // MARK: Run now / Schedule

    private static let daily = "'BetterGI Daily OneDragon'"
    private static let manualName = "'BetterGI OneDragon Manual'"

    func confirmRunNow() {
        guard !acting else { return }
        NSApp.activate(ignoringOtherApps: true)
        let a = NSAlert()
        a.messageText = "Run the one-dragon routine on the PC now?"
        a.informativeText = "This starts the daily task straight away; its schedule stays as it is. Genshin opens on the PC with the sound muted until the run ends. The usual checks apply: it waits for w3bot and is skipped if Genshin is already open."
        a.addButton(withTitle: "Run now")
        a.addButton(withTitle: "Cancel")
        guard a.runModal() == .alertFirstButtonReturn else { return }
        act("""
        $n=\(Self.daily)
        if((Get-ScheduledTask -TaskName $n -ErrorAction Stop).State -eq 'Running'){'BGI-OK:Already running'}
        else{Start-ScheduledTask -TaskName $n -ErrorAction Stop; 'BGI-OK:Started'}
        """)
    }

    func showSchedule() {
        guard !acting else { return }
        NSApp.activate(ignoringOtherApps: true)
        let pending = status.manual.flatMap { $0 > Date() ? $0 : nil }
        let picker = NSDatePicker(frame: NSRect(x: 0, y: 0, width: 220, height: 28))
        picker.datePickerStyle = .textFieldAndStepper
        picker.datePickerElements = [.yearMonthDay, .hourMinute]
        picker.minDate = Date()
        let cal = Calendar.current
        let inAnHour = Date().addingTimeInterval(3600)
        let m = cal.component(.minute, from: inAnHour)
        picker.dateValue = pending ?? cal.date(byAdding: .minute, value: (5 - m % 5) % 5, to: inAnHour) ?? inAnHour
        let f = DateFormatter(); f.dateFormat = "EEE d MMM HH:mm"
        let a = NSAlert()
        a.messageText = "Schedule a one-off run"
        a.informativeText = (pending.map { "A run is already set for \(f.string(from: $0)). Scheduling again replaces it.\n\n" } ?? "")
            + "Pick a time in this Mac's time zone. It runs the same script as the daily routine, whose schedule is not changed. If the PC is asleep then, it runs when it wakes (up to 6 hours late)."
        a.accessoryView = picker
        a.addButton(withTitle: "Schedule")
        a.addButton(withTitle: "Cancel")
        if pending != nil { a.addButton(withTitle: "Remove scheduled run") }
        let r = a.runModal()
        if r == .alertThirdButtonReturn {
            act("""
            Get-ScheduledTask -TaskName 'BetterGI OneDragon *' -ErrorAction SilentlyContinue | Unregister-ScheduledTask -Confirm:$false
            'BGI-OK:Scheduled run removed'
            """)
            return
        }
        guard r == .alertFirstButtonReturn else { return }
        let at = picker.dateValue
        guard at > Date().addingTimeInterval(30) else { note = "Pick a time in the future"; clearNote(); return }
        let utc = ISO8601DateFormatter().string(from: at)   // converted to the PC's local time there
        act("""
        $ErrorActionPreference='Stop'
        $d=Get-ScheduledTask -TaskName \(Self.daily)
        $at=[DateTime]::Parse('\(utc)',[Globalization.CultureInfo]::InvariantCulture,[Globalization.DateTimeStyles]::RoundtripKind).ToLocalTime()
        $tr=New-ScheduledTaskTrigger -Once -At $at
        $tr.EndBoundary=$at.AddHours(6).ToString('s')
        $set=New-ScheduledTaskSettingsSet -StartWhenAvailable -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries -ExecutionTimeLimit (New-TimeSpan -Hours 5) -DeleteExpiredTaskAfter (New-TimeSpan -Days 1)
        Register-ScheduledTask -TaskName \(Self.manualName) -Action $d.Actions -Principal $d.Principal -Trigger $tr -Settings $set -Force | Out-Null
        'BGI-OK:Scheduled '+$at.ToString('d MMM HH:mm',[Globalization.CultureInfo]::InvariantCulture)
        """)
    }

    /// Starts "BetterGI Game Update" on the PC (update-game.ps1): it opens the miHoYo Launcher, clicks Update
    /// and closes the launcher when the new version is installed. The daily run does the same check itself.
    func confirmUpdate() {
        guard !acting, let latest = status.latestVersion else { return }
        NSApp.activate(ignoringOtherApps: true)
        let a = NSAlert()
        a.messageText = "Update Genshin to \(latest) on the PC?"
        a.informativeText = "The PC has \(status.gameVersion ?? "an older version"). This opens the miHoYo Launcher on the PC and clicks Update; the download is usually several GB. The launcher closes once the update is installed. Nothing happens if Genshin or the daily run is running.\n\nThe daily run also updates the game by itself before it starts."
        a.addButton(withTitle: "Update")
        a.addButton(withTitle: "Cancel")
        guard a.runModal() == .alertFirstButtonReturn else { return }
        act("""
        $n='BetterGI Game Update'
        if((Get-ScheduledTask -TaskName $n -ErrorAction Stop).State -eq 'Running'){'BGI-OK:Already updating'}
        else{Start-ScheduledTask -TaskName $n -ErrorAction Stop; 'BGI-OK:Update started'}
        """)
    }

    private func act(_ script: String) {
        acting = true
        note = nil
        let host = d.string(forKey: "genshin.host") ?? "winpc"
        Task.detached {
            let result = Self.run(host: host, script: script, marker: "BGI-OK:")
            await MainActor.run {
                self.acting = false
                switch result {
                case .success(let text): self.note = text
                case .failure(let msg): self.note = msg; Store.log("genshin action: \(msg)")
                }
                self.clearNote()
                self.lastTry = .distantPast
                DispatchQueue.main.asyncAfter(deadline: .now() + 4) { MainActor.assumeIsolated { self.refresh() } }
            }
        }
    }

    private func clearNote() {
        let shown = note
        DispatchQueue.main.asyncAfter(deadline: .now() + 8) {
            MainActor.assumeIsolated { if self.note == shown { self.note = nil } }
        }
    }

    /// Pipes an ASCII PowerShell script to the PC; returns the text after `marker` on the last line that has it.
    nonisolated static func run(host: String, script: String, marker: String) -> Result<String, String> {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/ssh")
        p.arguments = ["-o", "BatchMode=yes", "-o", "ConnectTimeout=8", host,
                       "powershell -NoProfile -Command \"iex ([Console]::In.ReadToEnd())\""]
        let stdin = Pipe(), stdout = Pipe()
        p.standardInput = stdin
        p.standardOutput = stdout
        p.standardError = FileHandle.nullDevice
        do { try p.run() } catch { return .failure("Could not start ssh") }
        stdin.fileHandleForWriting.write(Data(script.utf8))
        try? stdin.fileHandleForWriting.close()
        let killer = DispatchWorkItem { if p.isRunning { p.terminate() } }
        DispatchQueue.global().asyncAfter(deadline: .now() + 40, execute: killer)
        let out = stdout.fileHandleForReading.readDataToEndOfFile()
        p.waitUntilExit()
        killer.cancel()
        guard let text = String(data: out, encoding: .utf8),
              let line = text.split(whereSeparator: \.isNewline).last(where: { $0.hasPrefix(marker) }) else {
            return .failure(p.terminationStatus == 255 ? "PC unreachable" : "The PC did not confirm")
        }
        return .success(String(line.dropFirst(marker.count)))
    }

    nonisolated static func query(host: String) -> Result<Data, String> {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/ssh")
        p.arguments = ["-o", "BatchMode=yes", "-o", "ConnectTimeout=8", host,
                       "powershell -NoProfile -Command \"iex ([Console]::In.ReadToEnd())\""]
        let stdin = Pipe(), stdout = Pipe()
        p.standardInput = stdin
        p.standardOutput = stdout
        p.standardError = FileHandle.nullDevice
        do { try p.run() } catch { return .failure("Could not start ssh") }
        stdin.fileHandleForWriting.write(Data(script.utf8))
        try? stdin.fileHandleForWriting.close()
        let killer = DispatchWorkItem { if p.isRunning { p.terminate() } }
        DispatchQueue.global().asyncAfter(deadline: .now() + 40, execute: killer)
        let out = stdout.fileHandleForReading.readDataToEndOfFile()
        p.waitUntilExit()
        killer.cancel()
        guard let text = String(data: out, encoding: .utf8),
              let line = text.split(whereSeparator: \.isNewline).last(where: { $0.hasPrefix("BGI-JSON:") }) else {
            return .failure(p.terminationStatus == 255 ? "PC unreachable" : "No status from the PC")
        }
        return .success(Data(line.dropFirst("BGI-JSON:".count).utf8))
    }

    nonisolated static func parse(_ data: Data, fetched: Date) -> GenshinStatus? {
        guard let j = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let nowText = j["now"] as? String else { return nil }
        let iso = ISO8601DateFormatter()
        guard let pcNow = iso.date(from: nowText) else { return nil }
        let zone = String(nowText.suffix(6))               // "+08:00": the PC's own time zone
        let pcDay = String(nowText.prefix(10))             // "2026-12-12"
        var s = GenshinStatus()
        s.fetched = fetched
        s.next = (j["next"] as? String).flatMap { iso.date(from: $0) }
        s.manual = (j["manual"] as? String).flatMap { iso.date(from: $0) }
        s.gameVersion = j["gv"] as? String
        s.latestVersion = j["latest"] as? String
        s.canUpdate = j["updTask"] as? Bool ?? false
        s.primogems = j["primogems"] as? Int
        s.fates = j["fates"] as? Int
        if let pd = j["primoDate"] as? String, pd.count == 8 {
            s.primoDate = iso.date(from: "\(pd.prefix(4))-\(pd.dropFirst(4).prefix(2))-\(pd.suffix(2))T12:00:00\(zone)")
        }
        let logIsToday = (j["logDate"] as? String) == pcDay.replacingOccurrences(of: "-", with: "")
        if logIsToday {
            s.resin = j["resin"] as? Int
            s.condensed = j["condensed"] as? Int
            s.runs = j["runs"] as? Int
        }
        let step = (j["step"] as? String)?.trimmingCharacters(in: CharacterSet(charactersIn: "\" ,，"))
        let active = (j["game"] as? Bool ?? false)

        // Scheduler log lines: "yyyy-MM-dd HH:mm:ss  message"
        struct Event { let day: String; let date: Date; let msg: String }
        let events: [Event] = (j["sched"] as? [String] ?? []).compactMap { line in
            guard line.count > 21, let date = iso.date(from: "\(line.prefix(10))T\(line.dropFirst(11).prefix(8))\(zone)") else { return nil }
            return Event(day: String(line.prefix(10)), date: date, msg: line.dropFirst(19).trimmingCharacters(in: .whitespaces))
        }
        let time = DateFormatter(); time.dateFormat = "HH:mm"
        let day = DateFormatter(); day.dateFormat = "d MMM HH:mm"
        let startIdx = events.lastIndex { $0.msg.hasPrefix("Started BetterGI") }
        let over = startIdx.flatMap { i in events[i...].first { $0.msg.hasPrefix("Run over:") } }
        let skip = events.last { $0.msg.contains("skipped") }
        let last = events.last

        // Game update (update-game.ps1): "Game update A -> B: opening the launcher." starts one; it ends with
        // "Game updated to ...", "Game update failed: ...", or the launcher being gone.
        let updIdx = events.lastIndex { $0.msg.hasPrefix("Game update ") && $0.msg.contains("opening the launcher") }
        if let u = updIdx {
            let end = events[u...].first { $0.msg.hasPrefix("Game updated") || $0.msg.hasPrefix("Game update failed") }
            let runStarted = events[u...].contains { $0.msg.hasPrefix("Started BetterGI") }
            let recent = events[u].day == pcDay && pcNow.timeIntervalSince(events[u].date) < 3 * 3600
            if end == nil, !runStarted, (j["updRunning"] as? Bool ?? false) || recent {
                s.updating = true
                let from = events[u].msg.dropFirst("Game update ".count).split(separator: ":").first.map(String.init) ?? ""
                s.updateDetail = "\(from) · since \(time.string(from: events[u].date))"
            } else if let e = end, e.day == pcDay, e.msg.hasPrefix("Game update failed") {
                s.updateFailed = String(e.msg.dropFirst("Game update failed: ".count)).trimmingCharacters(in: CharacterSet(charactersIn: "."))
            }
        }

        if let i = startIdx, over == nil {
            let start = events[i]
            if active || pcNow.timeIntervalSince(start.date) < 300 {
                s.state = .running
                s.headline = "Running"
                s.detail = "since \(time.string(from: start.date))"
                s.step = step
            } else {
                s.state = .problem
                s.headline = "Run interrupted"
                s.detail = "started \(day.string(from: start.date)), no result logged"
            }
        } else if let l = last, l.day == pcDay, l.msg.contains("waiting for it") {
            s.state = .waiting
            s.headline = "Waiting"
            s.detail = "w3bot is in a game"
        } else if let k = skip, k.day == pcDay, k.date > (over?.date ?? .distantPast) {
            s.state = .skipped
            s.headline = "Skipped today"
            s.detail = k.msg.contains("already running") ? "Genshin was already open" : "w3bot was busy"
        } else if let o = over, let i = startIdx {
            let result = o.msg.dropFirst("Run over:".count).trimmingCharacters(in: CharacterSet(charactersIn: " ."))
            let mins = max(1, Int((o.date.timeIntervalSince(events[i].date) / 60).rounded()))
            // "game closed" within a few minutes means the game quit at login (e.g. server maintenance),
            // not that the routine finished.
            let quick = result == "game closed" && o.date.timeIntervalSince(events[i].date) < 180
            let ok = !quick && (result == "one-dragon finished" || result == "game closed")
            if o.day == pcDay {
                s.state = ok ? .done : .problem
                s.headline = ok ? "Done \(time.string(from: o.date))" : "Ended early"
                s.detail = ok ? "took \(mins) min" : (quick ? "game closed after \(mins) min" : result)
            } else {
                s.state = .notToday
                s.headline = "Not run yet today"
                s.detail = "last \(day.string(from: o.date))" + (ok ? "" : " · \(result)")
            }
        } else {
            s.state = .unknown
            s.headline = "No run logged"
        }
        // "stage|percent|seconds left|time", written every minute by update-game.ps1 while it updates.
        if let prog = j["updProg"] as? String {
            let f = prog.split(separator: "|", omittingEmptySubsequences: false).map(String.init)
            if f.count >= 3 {
                s.updating = true
                s.updatePercent = Double(f[1])
                let stage = ["download": "Downloading", "install": "Installing", "verify": "Verifying"][f[0]] ?? "Updating"
                var parts = [stage + (s.updatePercent.map { " \(Int($0))%" } ?? "")]
                if let left = Int(f[2]) { parts.append(left < 90 ? "about 1 min left" : "\(Int((Double(left) / 60).rounded())) min left") }
                s.updateDetail = parts.joined(separator: " · ")
            }
        }
        if s.updating {
            s.state = .running
            s.headline = "Updating game"
            s.detail = s.updateDetail
            s.step = nil
        }
        return s
    }
}

/// Game icons are not shipped with the app (they are HoYoverse's artwork). If you put your own copies at
/// ~/Library/Application Support/MacBook Desktop Widget/icons/<name>.png they are used; otherwise a symbol is.
enum GameIcon {
    nonisolated(unsafe) static var cache: [String: NSImage?] = [:]
    static func image(_ name: String) -> NSImage? {
        if let hit = cache[name] { return hit }
        let url = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("MacBook Desktop Widget/icons/\(name).png")
        let img = NSImage(contentsOf: url)
        cache[name] = img
        return img
    }
}

struct CurrencyRow: View {
    let icon: String
    let fallback: String
    let tint: Color
    let value: Int?

    var body: some View {
        HStack(spacing: 5) {
            if let img = GameIcon.image(icon) {
                Image(nsImage: img).resizable().interpolation(.high).frame(width: 22, height: 22)
            } else {
                Image(systemName: fallback).font(.system(size: 12)).foregroundStyle(tint).frame(width: 22, height: 22)
            }
            Text(value.map { $0.formatted(.number.grouping(.automatic)) } ?? "—")
                .font(.system(size: 19, weight: .bold).monospacedDigit())
                .lineLimit(1).minimumScaleFactor(0.6)
        }
    }
}

// Two grid cells wide: 344×164 card, inset 8pt in a 360×180 window.
struct GenshinWidgetView: View {
    @ObservedObject var store: GenshinStore

    var body: some View {
        TimelineView(.periodic(from: .now, by: 1)) { ctx in
            let s = store.status
            VStack(alignment: .leading, spacing: 0) {
                HStack(spacing: 5) {
                    Image(systemName: "sparkles").foregroundStyle(Color(red: 0.85, green: 0.47, blue: 0.34))
                    Text("Genshin").font(.system(size: 14, weight: .bold)).fixedSize()
                    RefreshChip(showsLabel: false, busy: store.busy).padding(.leading, 3)
                    if store.acting {
                        Text("Sending…").font(.system(size: 9, weight: .semibold)).foregroundStyle(.secondary).lineLimit(1).layoutPriority(-1)
                    } else if let note = store.note {
                        Text(note).font(.system(size: 9, weight: .semibold)).foregroundStyle(.secondary).lineLimit(1).layoutPriority(-1)
                    } else if !store.busy, let err = store.error {
                        Text(err).font(.system(size: 9, weight: .semibold)).foregroundStyle(.orange).lineLimit(1).layoutPriority(-1)
                    }
                    Spacer(minLength: 4)
                    MiniButton(id: "run", title: "Run now", symbol: "play.fill", dimmed: store.acting || s.state == .running)
                    MiniButton(id: "schedule", title: "Schedule", symbol: "clock", dimmed: store.acting,
                               highlighted: s.manual.map { $0 > ctx.date } ?? false)
                }
                Spacer(minLength: 6)
                HStack(alignment: .top, spacing: 10) {
                    // Primogems
                    VStack(alignment: .leading, spacing: 3) {
                        Text("WISHES").font(.system(size: 10, weight: .bold)).foregroundStyle(.secondary)
                        CurrencyRow(icon: "primogem", fallback: "diamond.fill",
                                    tint: Color(red: 0.36, green: 0.62, blue: 0.95), value: s.primogems)
                        CurrencyRow(icon: "intertwined-fate", fallback: "sparkle",
                                    tint: Color(red: 0.85, green: 0.42, blue: 0.62), value: s.fates)
                        Text(s.primoDate.map { "as of \(short($0, ctx.date))" } ?? "not read yet")
                            .font(.system(size: 10)).foregroundStyle(.secondary)
                    }
                    .frame(width: 118, alignment: .leading)

                    Rectangle().fill(Color.primary.opacity(0.08)).frame(width: 1)

                    // Daily run
                    VStack(alignment: .leading, spacing: 3) {
                        Text("DAILY RUN").font(.system(size: 10, weight: .bold)).foregroundStyle(.secondary)
                        HStack(spacing: 6) {
                            Circle().fill(color(s.state)).frame(width: 8, height: 8)
                                .opacity(s.state == .running && Int(ctx.date.timeIntervalSince1970) % 2 == 0 ? 0.35 : 1)
                                .animation(.easeInOut(duration: 0.6), value: ctx.date)
                            Text(s.headline).font(.system(size: 14, weight: .bold)).lineLimit(1).minimumScaleFactor(0.7)
                        }
                        Text(s.state == .running ? (s.step.map { "\(s.detail) · \($0)" } ?? s.detail) : s.detail)
                            .font(.system(size: 10)).foregroundStyle(.secondary).lineLimit(1)
                        if s.updating, let pct = s.updatePercent {
                            ProgressBar(fraction: pct / 100).padding(.top, 3).padding(.trailing, 4)
                        }
                        if !s.updating, let line = resinLine(s) {
                            Text(line).font(.system(size: 10)).foregroundStyle(.secondary).lineLimit(1)
                        }
                        if let n = nextRun(s, ctx.date), s.state != .running {
                            Text("Next \(dayTime(n.date, ctx.date))" + (n.manual ? " · one-off" : ""))
                                .font(.system(size: 10)).foregroundStyle(n.manual ? Color.accentColor : .secondary)
                        }
                        if s.updateAvailable, let l = s.latestVersion {
                            HStack(spacing: 5) {
                                if s.canUpdate {
                                    MiniButton(id: "update", title: "Update to \(l)", symbol: "arrow.down", dimmed: store.acting)
                                } else {
                                    Text("Game \(l) is out").font(.system(size: 10, weight: .semibold)).foregroundStyle(.orange)
                                }
                                if let f = s.updateFailed {
                                    Text(f).font(.system(size: 9)).foregroundStyle(.orange).lineLimit(1)
                                }
                            }
                            .padding(.top, 2)
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
                Spacer(minLength: 0)
            }
            .padding(14)
            .frame(width: 344, height: 164, alignment: .topLeading)
            .background(CardBackground())
            .clipShape(RoundedRectangle(cornerRadius: 22, style: .continuous))
            .onPreferenceChange(RowFramesKey.self) { frames in
                MainActor.assumeIsolated { store.frames = frames }
            }
            .contextMenu {
                Button("Refresh") { store.refresh() }
                Button("Run now on the PC…") { store.confirmRunNow() }
                Button("Schedule a run…") { store.showSchedule() }
                if store.status.updateAvailable && store.status.canUpdate {
                    Button("Update the game on the PC…") { store.confirmUpdate() }
                }
                Button("Move under Claude") { WidgetManager.shared.placeDefault(.genshin) }
                Button("Hide this widget") { WidgetManager.shared.setVisible(.genshin, false) }
                Button("Quit MacBook Desktop Widget") { NSApp.terminate(nil) }
            }
            .padding(8)
        }
    }

    func color(_ state: GenshinStatus.State) -> Color {
        switch state {
        case .done, .running: return .green
        case .waiting, .skipped: return .orange
        case .problem: return .red
        case .notToday, .unknown: return Color.primary.opacity(0.25)
        }
    }

    /// The sooner of the daily run and a one-off run.
    func nextRun(_ s: GenshinStatus, _ now: Date) -> (date: Date, manual: Bool)? {
        let manual = s.manual.flatMap { $0 > now ? $0 : nil }
        switch (s.next, manual) {
        case let (n?, m?): return m < n ? (m, true) : (n, false)
        case let (n?, nil): return (n, false)
        case let (nil, m?): return (m, true)
        default: return nil
        }
    }

    func resinLine(_ s: GenshinStatus) -> String? {
        var parts: [String] = []
        if let runs = s.runs, runs > 0 { parts.append("\(runs) domain run\(runs == 1 ? "" : "s")") }
        if let r = s.resin { parts.append("resin \(r)" + ((s.condensed ?? 0) > 0 ? " + \(s.condensed!) condensed" : "")) }
        return parts.isEmpty ? nil : parts.joined(separator: " · ")
    }

    func short(_ d: Date, _ now: Date) -> String {
        if Calendar.current.isDate(d, inSameDayAs: now) { return "today" }
        let f = DateFormatter(); f.dateFormat = "d MMM"
        return f.string(from: d)
    }

    func dayTime(_ d: Date, _ now: Date) -> String {
        let cal = Calendar.current
        let f = DateFormatter(); f.dateFormat = "HH:mm"
        let time = f.string(from: d)
        if cal.isDate(d, inSameDayAs: now) { return "today \(time)" }
        if let t = cal.date(byAdding: .day, value: 1, to: now), cal.isDate(d, inSameDayAs: t) { return "tomorrow \(time)" }
        f.dateFormat = "d MMM HH:mm"
        return f.string(from: d)
    }
}

/// Small labelled button for the Genshin header. Like CardButton it only reports its frame; the hosting view
/// hit-tests the click.
struct MiniButton: View {
    let id: String
    let title: String
    let symbol: String
    var dimmed = false
    var highlighted = false

    var body: some View {
        HStack(spacing: 3) {
            Image(systemName: symbol).font(.system(size: 8, weight: .bold))
            Text(title).font(.system(size: 10, weight: .semibold))
        }
        .foregroundStyle(highlighted ? Color.accentColor : Color.primary.opacity(dimmed ? 0.35 : 0.75))
        .padding(.horizontal, 7).frame(height: 20)
        .background(Capsule().fill(highlighted ? Color.accentColor.opacity(0.14) : Color.primary.opacity(0.08)))
        .fixedSize()
        .background(GeometryReader { g in
            Color.clear.preference(key: RowFramesKey.self, value: [id: g.frame(in: .global)])
        })
    }
}

/// Thin rounded progress bar (0…1), used while the game updates.
struct ProgressBar: View {
    let fraction: Double

    var body: some View {
        GeometryReader { g in
            ZStack(alignment: .leading) {
                Capsule().fill(Color.primary.opacity(0.1))
                Capsule().fill(Color.green)
                    .frame(width: max(6, g.size.width * min(1, max(0, fraction))))
                    .animation(.easeInOut(duration: 0.5), value: fraction)
            }
        }
        .frame(height: 6)
    }
}
