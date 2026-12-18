// Simulation widget: progress of simulation jobs on a Windows PC, read over ssh: Monte-Carlo runs of the Python
// program and micromagnetic runs of mumax3.
// It expects this layout in the project folder: launcher logs `_remote\run_*.log` with lines such as
// "python <run> started", "mumax <run> done in 12.3 min", "mumax 3/12", "pause until <time>", "resume", "all done";
// finished Python runs in `results\<job>\maps\*.json` (or `results\<job>\python_v5\maps\*.json`), their number
// from `batches\<job>.json`. Python counts the results folder written last. Mumax is read from the newest log that
// has mumax lines: runs done = its "done in" lines since the last "start", runs in all = its "mumax n/N" lines;
// a run is going while a mumax3 process exists.
// Settings (UserDefaults): `sim.root` = the project folder on the PC (required, ASCII path, written with forward slashes: D:/my project),
// `sim.host` = ssh alias (default: the Genshin card's host, else "winpc").

import SwiftUI
import AppKit

struct SimEngine {
    var done = 0
    var total = 0               // runs of this engine's job
    var running = false
    var run: String?            // the run in progress
    var started: Date?          // PC clock
    var perRun: Double?         // seconds one run takes (measured)
    var step: Int?              // step reached, of `steps`, where a run reports it
    var steps: Int?
    var stepTime: Double?       // seconds the run needed to reach `step`
}

struct SimStatus {
    enum State { case unknown, running, paused, done, stopped }
    var state = State.unknown
    var fetched = Date.distantPast
    var pcNow = Date.distantPast       // PC clock at the fetch
    var batch = ""
    var total = 0
    var mumax = SimEngine()
    var python = SimEngine()
    var pausedUntil: Date?
    var gpu: Int?               // load in percent, whole PC
    var cpu: Int?
    var gpuTemp: Int?           // °C: nvidia-smi
    var cpuTemp: Int?           // °C: LibreHardwareMonitor's local web server (CPU Package), its WMI, or a Windows thermal zone

    /// PC clock now, carried forward from the last fetch.
    func pcTime(_ now: Date) -> Date { pcNow.addingTimeInterval(now.timeIntervalSince(fetched)) }

    /// Fraction of the run in progress that is done (0...1), if it can be told.
    func currentFraction(_ e: SimEngine, _ now: Date) -> Double? {
        guard e.running else { return nil }
        if let s = e.step, let n = e.steps, n > 0 { return min(1, Double(s) / Double(n)) }
        if let per = e.perRun, per > 0, let t = e.started { return min(0.97, max(0, pcTime(now).timeIntervalSince(t) / per)) }
        return nil
    }

    func fraction(_ e: SimEngine, _ now: Date) -> Double {
        guard e.total > 0 else { return 0 }
        return min(1, (Double(e.done) + (currentFraction(e, now) ?? 0)) / Double(e.total))
    }

    /// Seconds of computing left for one engine, nil while there is nothing to measure it from.
    func remaining(_ e: SimEngine, _ now: Date) -> Double? {
        let left = max(0, e.total - e.done)
        if left == 0 { return 0 }
        var per = e.perRun
        var current: Double?
        if e.running, let s = e.step, let n = e.steps, let t = e.stepTime, s > 0 {
            let rate = t / Double(s)                      // seconds per step
            per = per ?? rate * Double(n)
            let sinceLine = max(0, pcTime(now).timeIntervalSince(e.started ?? pcNow) - t)
            current = max(0, rate * Double(n - s) - sinceLine)
        } else if e.running, let p = per, let t = e.started {
            current = max(0, p - pcTime(now).timeIntervalSince(t))
        }
        guard let per else { return nil }
        return e.running ? (current ?? per) + Double(left - 1) * per : Double(left) * per
    }

    /// When everything should be finished (Mac clock). Counts a daily pause of the launcher (06:00-08:00) roughly.
    func eta(_ now: Date) -> Date? {
        guard state == .running || state == .paused else { return nil }
        let parts = [remaining(python, now), remaining(mumax, now)].compactMap { $0 }
        guard var rem = parts.max(), rem > 0 else { return nil }
        let cal = Calendar.current
        var t = now
        if state == .paused, let until = pausedUntil { t = max(now, until.addingTimeInterval(fetched.timeIntervalSince(pcNow))) }
        for _ in 0..<30 {
            guard let six = cal.nextDate(after: t, matching: DateComponents(hour: 6, minute: 0), matchingPolicy: .nextTime) else { break }
            let room = six.timeIntervalSince(t)
            if rem <= room { break }
            rem -= room
            t = six.addingTimeInterval(2 * 3600)
        }
        return t.addingTimeInterval(rem)
    }
}

@MainActor
final class SimStore: ObservableObject {
    static let shared = SimStore()
    @Published var status = SimStatus()
    @Published var error: String?
    private var timer: Timer?
    @Published var busy = false           // a fetch is running
    var frames: [String: CGRect] = [:]    // button frames in the widget, for click hit-testing
    private var lastTry = Date.distantPast
    private let d = UserDefaults.standard

    // ASCII only (it travels over ssh stdin). __ROOT__ is replaced by the project folder.
    nonisolated static let script = #"""
    $ErrorActionPreference='SilentlyContinue'
    $r='__ROOT__'
    $o=[ordered]@{now=(Get-Date -Format s); ok=(Test-Path $r)}
    $rd=@(Get-ChildItem "$r\results" -Directory)
    $lf=Get-ChildItem "$r\_remote\run_*.log" | Where-Object {-not (Select-String -Path $_.FullName -Pattern ' mumax | java ' -Quiet)} | Sort-Object LastWriteTime -Descending | Select-Object -First 1
    if($lf){$o.log=@(Get-Content $lf.FullName -Tail 120 | ForEach-Object {"$_"})}
    $mf=Get-ChildItem "$r\_remote\run_*.log" | Where-Object {Select-String -Path $_.FullName -Pattern ' mumax ' -Quiet} | Sort-Object LastWriteTime -Descending | Select-Object -First 1
    if($mf){$o.mlog=@(Get-Content $mf.FullName -Tail 400 | ForEach-Object {"$_"})}
    $pm=@(foreach($x in $rd){foreach($m in "$($x.FullName)\maps","$($x.FullName)\python_v5\maps"){if(Test-Path $m){Get-Item $m}}}) | Sort-Object LastWriteTime -Descending | Select-Object -First 1
    if($pm){
      $pd=$pm.Parent; if($pd.Name -eq 'python_v5'){$pd=$pd.Parent}
      $o.batch=$pd.Name
      $o.pdone=@(Get-ChildItem "$($pm.FullName)\*.json").Count
      $pb="$r\batches\$($pd.Name).json"
      if(Test-Path $pb){$o.ptotal=@((Get-Content $pb -Raw | ConvertFrom-Json).runs).Count}
    }
    $b=Get-ChildItem "$r\batches\*.json" | Sort-Object LastWriteTime -Descending | Select-Object -First 1
    if($b){$o.total=@((Get-Content $b.FullName -Raw | ConvertFrom-Json).runs).Count}
    $pp=Get-CimInstance Win32_Process | Where-Object {$_.CommandLine -match 'run_kmap_batch'} | Sort-Object CreationDate | Select-Object -First 1
    if($pp){$o.pstart=$pp.CreationDate.ToString('s')}
    $o.procs=@(Get-CimInstance Win32_Process | Where-Object {$_.Name -match '^mumax3' -or $_.CommandLine -match 'run_kmap_batch'} | ForEach-Object {($_.Name -replace '\.exe$','')+'|'+$_.CreationDate.ToString('s')})
    $g=& nvidia-smi --query-gpu=utilization.gpu,temperature.gpu --format=csv,noheader,nounits 2>$null | Select-Object -First 1
    if($g){$gp="$g".Split(','); $o.gpu=$gp[0].Trim(); if($gp.Count -gt 1){$o.gput=$gp[1].Trim()}}
    $lj=Invoke-RestMethod -UseBasicParsing 'http://127.0.0.1:8085/data.json' -TimeoutSec 3
    if($lj){$ct=@{}; $q=[Collections.Queue]::new(); $q.Enqueue($lj); while($q.Count){$n=$q.Dequeue(); foreach($c in $n.Children){$q.Enqueue($c); if($c.SensorId -match 'cpu/\d+/temperature' -and "$($c.Value)" -match '^[\d.,]+'){$ct[$c.Text]=[double]($matches[0] -replace ',','.')}}}
      foreach($k in 'CPU Package','Core (Tctl/Tdie)','Core Max'){if($ct.ContainsKey($k)){$o.cput=[int]$ct[$k]; break}}}
    if($o.cput -eq $null){$ct=foreach($ns in 'root/LibreHardwareMonitor','root/OpenHardwareMonitor'){Get-CimInstance -Namespace $ns -ClassName Sensor | Where-Object {$_.SensorType -eq 'Temperature' -and $_.Identifier -match 'cpu'}}
      if($ct){$cp=@($ct | Where-Object {$_.Name -match 'Package|Max|Tctl'}); if(-not $cp){$cp=$ct}; $o.cput=[int](($cp | Measure-Object Value -Maximum).Maximum)}}
    if($o.cput -eq $null){$z=(Get-CimInstance Win32_PerfFormattedData_Counters_ThermalZoneInformation | Measure-Object HighPrecisionTemperature -Maximum).Maximum; if($z -gt 2732){$o.cput=[int]($z/10-273.15)}}
    $c=(Get-CimInstance Win32_PerfFormattedData_PerfOS_Processor -Filter "Name='_Total'").PercentProcessorTime
    if($c -ne $null){$o.cpu=[int]$c}
    'SIM-JSON:'+($o | ConvertTo-Json -Compress)
    """#

    init() {
        if let cached = d.data(forKey: "sim.last"), let at = d.object(forKey: "sim.lastAt") as? Date,
           let s = Self.parse(cached, fetched: at) { status = s }
        timer = Timer.scheduledTimer(withTimeInterval: 15, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.tick() }
        }
        refresh()
    }

    // Every minute while runs are going, every 5 minutes otherwise.
    private func tick() {
        let interval: TimeInterval = status.state == .running ? 60 : 300
        if Date().timeIntervalSince(lastTry) >= interval { refresh() }
    }

    var root: String? { d.string(forKey: "sim.root") }

    func refresh() {
        guard !busy, let root, !root.isEmpty else { return }
        busy = true
        lastTry = Date()
        let host = d.string(forKey: "sim.host") ?? d.string(forKey: "genshin.host") ?? "winpc"
        let script = Self.script.replacingOccurrences(of: "__ROOT__", with: root.replacingOccurrences(of: "'", with: "''"))
        Task.detached {
            let result = Self.query(host: host, script: script)
            await MainActor.run {
                self.busy = false
                switch result {
                case .success(let data):
                    if let s = Self.parse(data, fetched: Date()) {
                        self.status = s
                        self.error = nil
                        self.d.set(data, forKey: "sim.last")
                        self.d.set(Date(), forKey: "sim.lastAt")
                    } else { self.error = "Folder not found on the PC" }
                case .failure(let msg):
                    if self.error != msg { Store.log("sim: \(msg)") }
                    self.error = msg
                }
            }
        }
    }

    nonisolated static func query(host: String, script: String) -> Result<Data, String> {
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
              let line = text.split(whereSeparator: \.isNewline).last(where: { $0.hasPrefix("SIM-JSON:") }) else {
            return .failure(p.terminationStatus == 255 ? "PC unreachable" : "No status from the PC")
        }
        return .success(Data(line.dropFirst("SIM-JSON:".count).utf8))
    }

    nonisolated static func parse(_ data: Data, fetched: Date) -> SimStatus? {
        guard let o = try? JSONSerialization.jsonObject(with: data) as? [String: Any], o["ok"] as? Bool == true else { return nil }
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "yyyy-MM-dd'T'HH:mm:ss"
        var s = SimStatus()
        s.fetched = fetched
        s.pcNow = (o["now"] as? String).flatMap(f.date(from:)) ?? fetched
        s.batch = o["batch"] as? String ?? ""
        s.total = o["total"] as? Int ?? 0
        s.python.done = o["pdone"] as? Int ?? 0
        s.gpu = (o["gpu"] as? String).flatMap { Int($0) }
        s.cpu = o["cpu"] as? Int
        s.gpuTemp = (o["gput"] as? String).flatMap { Int($0) }
        s.cpuTemp = o["cput"] as? Int

        // The launchers' logs: what is running, how long runs took, pauses, the end.
        var finished = false
        var mumaxLogTotal: Int?
        func word(_ msg: String, _ i: Int) -> String? { let w = msg.split(separator: " "); return i < w.count ? String(w[i]) : nil }
        func read(_ lines: [String], _ kind: String, _ key: WritableKeyPath<SimStatus, SimEngine>, count: Bool) {
            for line in lines {
                guard let space = line.firstIndex(of: " "), let at = f.date(from: String(line[..<space])) else { continue }
                let msg = String(line[line.index(after: space)...])
                if msg.hasPrefix(kind + " ") {
                    if msg.hasSuffix(" started") { s[keyPath: key].run = word(msg, 1); s[keyPath: key].started = at }
                    else {
                        s[keyPath: key].run = nil
                        if let r = msg.range(of: " done in "), let m = Double(msg[r.upperBound...].split(separator: " ").first ?? "") {
                            s[keyPath: key].perRun = max(s[keyPath: key].perRun ?? 0, m * 60)
                            if count { s[keyPath: key].done += 1 }
                        }
                    }
                }
                if msg.hasPrefix("pause until "), let w = word(msg, 2) { s.pausedUntil = f.date(from: w); s[keyPath: key].run = nil }
                if msg.hasPrefix("resume") { s.pausedUntil = nil }
                if msg.hasPrefix("stop ") { s[keyPath: key].run = nil }
                if msg.contains("all done") { finished = true }
                else if msg.hasPrefix("start") || msg.hasPrefix("night start") { finished = false; if count { s[keyPath: key].done = 0 } }
                if count, let r = msg.range(of: #"mumax (\d+)/(\d+)"#, options: .regularExpression) {
                    mumaxLogTotal = Int(msg[r].split(separator: "/").last ?? "")
                }
            }
        }
        read(o["log"] as? [String] ?? [], "python", \.python, count: false)
        let pythonFinished = finished
        finished = false
        read(o["mlog"] as? [String] ?? [], "mumax", \.mumax, count: true)
        let mumaxFinished = finished
        let procs = (o["procs"] as? [String] ?? []).map { $0.split(separator: "|").first.map(String.init) ?? "" }
        s.mumax.running = procs.contains { $0.hasPrefix("mumax3") }
        s.python.running = procs.contains { $0.hasPrefix("python") }
        if !s.mumax.running { s.mumax.run = nil }
        if !s.python.running { s.python.run = nil }
        s.mumax.total = mumaxLogTotal ?? 0
        s.python.total = o["ptotal"] as? Int ?? s.total
        // The batch program finishes maps in groups and logs no single run: measure a run from the maps finished since it started.
        if s.python.running, s.python.run == nil, s.python.done > 0, let t0 = (o["pstart"] as? String).flatMap(f.date(from:)) {
            s.python.perRun = max(1, s.pcNow.timeIntervalSince(t0)) / Double(s.python.done)
        }

        let pythonDone = pythonFinished || (s.python.total > 0 && s.python.done >= s.python.total)
        let mumaxDone = s.mumax.total == 0 || mumaxFinished || s.mumax.done >= s.mumax.total
        if s.mumax.running || s.python.running { s.state = .running }
        else if pythonDone && mumaxDone { s.state = .done }
        else if let until = s.pausedUntil, until > s.pcNow { s.state = .paused }
        else { s.state = .stopped }
        return s
    }
}

// MARK: - View

/// One ring of the card, drawn like the usage rings of the Claude card: a value in the middle, a title and a
/// second line under it. `fraction` nil = nothing to show (grey ring, "–").
struct SimRing: View {
    let title: String
    let sub: String
    let fraction: Double?
    let color: Color
    var diameter: CGFloat = 50

    var body: some View {
        VStack(spacing: 3) {
            ZStack {
                Circle().stroke(Color.primary.opacity(0.1), lineWidth: 6)
                if let f = fraction {
                    Circle()
                        .trim(from: 0, to: max(0.005, min(f, 1)))
                        .stroke(color, style: StrokeStyle(lineWidth: 6, lineCap: .round))
                        .rotationEffect(.degrees(-90))
                }
                Text(fraction.map { "\(Int(($0 * 100).rounded(.down)))%" } ?? "–")
                    .font(.system(size: 13, weight: .bold, design: .rounded).monospacedDigit())
                    .foregroundStyle(fraction == nil ? Color.secondary : Color.primary)
            }
            .frame(width: diameter, height: diameter)
            Text(title).font(.system(size: 10, weight: .semibold)).lineLimit(1)
            Text(sub).font(.system(size: 9).monospacedDigit()).foregroundStyle(.secondary).lineLimit(1)
        }
        .frame(maxWidth: .infinity)
    }
}

enum SimText {
    static func span(_ seconds: Double) -> String {
        let m = max(0, Int(seconds / 60))
        return m < 60 ? "\(m) min" : "\(m / 60) h \(m % 60) min"
    }
}

// Two cells wide: 344×164 card, inset 8pt in a 360×180 window.
struct SimulationWidgetView: View {
    @ObservedObject var store: SimStore

    var body: some View {
        TimelineView(.periodic(from: .now, by: 20)) { ctx in
            let s = store.status, now = ctx.date
            VStack(alignment: .leading, spacing: 0) {
                HStack(spacing: 5) {
                    Image(systemName: "atom").foregroundStyle(Color(red: 0.85, green: 0.47, blue: 0.34))
                    Text("Simulation").font(.system(size: 14, weight: .bold))
                    RefreshChip(busy: store.busy).padding(.leading, 3)
                    Spacer()
                    if store.busy {
                    } else if let err = store.error {
                        Text(err).font(.system(size: 9, weight: .semibold)).foregroundStyle(.orange).lineLimit(1)
                    } else if store.root != nil {
                        Circle().fill(color(s.state)).frame(width: 7, height: 7)
                        Text(label(s, now)).font(.system(size: 11, weight: .semibold)).lineLimit(1)
                    }
                }
                if store.root == nil {
                    Spacer()
                    Text("Set the project folder on the PC:\ndefaults write … sim.root 'D:/my project'")
                        .font(.system(size: 10)).foregroundStyle(.secondary)
                    Spacer()
                } else {
                    Spacer(minLength: 4)
                    HStack(alignment: .top, spacing: 2) {
                        SimRing(title: "Python", sub: runs(s.python, s), fraction: s.python.total > 0 ? s.fraction(s.python, now) : nil,
                                color: s.python.running ? .green : .gray)
                        SimRing(title: "Mumax", sub: s.mumax.total > 0 || s.mumax.running ? runs(s.mumax, s) : "no job",
                                fraction: s.mumax.total > 0 ? s.fraction(s.mumax, now) : nil, color: s.mumax.running ? .green : .gray)
                        SimRing(title: "CPU", sub: load(s.cpuTemp), fraction: s.state == .running ? s.cpu.map { Double($0) / 100 } : nil,
                                color: .blue)
                        SimRing(title: "GPU", sub: load(s.gpuTemp), fraction: s.state == .running ? s.gpu.map { Double($0) / 100 } : nil,
                                color: .blue)
                    }
                    Spacer(minLength: 4)
                    Text(footer(s, now)).font(.system(size: 10).monospacedDigit()).foregroundStyle(.secondary).lineLimit(1)
                }
            }
            .padding(.horizontal, 16).padding(.vertical, 13)
            .frame(width: 344, height: 164, alignment: .topLeading)
            .background(CardBackground())
            .clipShape(RoundedRectangle(cornerRadius: 22, style: .continuous))
            .onPreferenceChange(RowFramesKey.self) { frames in
                MainActor.assumeIsolated { store.frames = frames }
            }
            .contextMenu {
                Button("Refresh now") { store.refresh() }
                Divider()
                Button("Hide this widget") { WidgetManager.shared.setVisible(.sim, false) }
                Button("Quit MacBook Desktop Widget") { NSApp.terminate(nil) }
            }
            .padding(8)
        }
    }

    func color(_ state: SimStatus.State) -> Color {
        switch state {
        case .running: return .green
        case .paused: return .orange
        case .done: return .blue
        case .stopped: return .red
        case .unknown: return .gray
        }
    }

    func label(_ s: SimStatus, _ now: Date) -> String {
        switch s.state {
        case .running: return "Running"
        case .paused:
            if let u = s.pausedUntil { return "Paused until " + u.formatted(date: .omitted, time: .shortened) }
            return "Paused"
        case .done: return "All done"
        case .stopped: return "Stopped"
        case .unknown: return "…"
        }
    }

    /// Second line under the CPU / GPU ring: the ring is the load; the temperature follows when the PC reports it.
    func load(_ temp: Int?) -> String { temp.map { "load · \($0) °C" } ?? "load" }

    /// Second line under an engine's ring: runs finished of the job's total.
    func runs(_ e: SimEngine, _ s: SimStatus) -> String {
        if e.total > 0, e.done >= e.total { return "finished" }
        return e.total > 0 ? "\(e.done) / \(e.total) runs" : "\(e.done) runs"
    }

    func footer(_ s: SimStatus, _ now: Date) -> String {
        var parts: [String] = []
        if let eta = s.eta(now) { parts.append("Done ~ " + dayTime(eta, now)) }
        else if s.state == .running { parts.append("Estimating the finish time…") }
        let age = now.timeIntervalSince(s.fetched)
        if s.fetched != .distantPast, age > 600 { parts.append("updated " + SimText.span(age) + " ago") }
        if parts.isEmpty { parts.append(s.batch) }
        return parts.joined(separator: " · ")
    }

    func dayTime(_ d: Date, _ now: Date) -> String {
        let cal = Calendar.current, time = d.formatted(date: .omitted, time: .shortened)
        if cal.isDate(d, inSameDayAs: now) { return "today " + time }
        if let tomorrow = cal.date(byAdding: .day, value: 1, to: now), cal.isDate(d, inSameDayAs: tomorrow) { return "tomorrow " + time }
        return d.formatted(.dateTime.weekday(.abbreviated)) + " " + time
    }
}
