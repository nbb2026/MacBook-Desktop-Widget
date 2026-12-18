// Recent Files widget: recently opened PowerPoint files (left column) and PDFs (right column).
// Click selects, double-click opens, a click on the selected file or Return renames it in place (Return twice
// opens); after a click ↑/↓ move within a column, ←/→ switch column.
// Data comes from Spotlight's "last opened" date (kMDItemLastUsedDate).

import SwiftUI
import AppKit

// MARK: - Model

struct RecentFile: Identifiable, Equatable {
    let id: String          // full path
    let name: String
    let folder: String
    let lastUsed: Date
    var url: URL { URL(fileURLWithPath: id) }
}

@MainActor
final class FileStore: ObservableObject {
    static let shared = FileStore()
    nonisolated static let maxRows = 20      // files kept per column
    static let rowHeight: CGFloat = 39
    static let rowsShown = 7                 // rows in view; the rest scroll
    nonisolated static let pptExtensions: Set<String> = ["ppt", "pptx", "pptm", "pps", "ppsx", "ppsm", "pot", "potx", "potm"]

    @Published var decks: [RecentFile] = []
    @Published var pdfs: [RecentFile] = []
    @Published var selected: String?
    var rowFrames: [String: CGRect] = [:]     // row frames in the hosting view, for click handling;
                                              // "col.0" / "col.1" are the visible parts of the two lists
    @Published var scroll: [CGFloat] = [0, 0] // per column, in points from the top

    /// Columns left to right, for keyboard navigation.
    var columns: [[String]] { [decks.map(\.id), pdfs.map(\.id)] }

    private var timer: Timer?
    private var running = false

    init() {
        refresh()
        timer = Timer.scheduledTimer(withTimeInterval: 20, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.refresh() }
        }
    }

    // Spotlight via `mdfind` (the in-process NSMetadataQuery returned nothing here), off the main thread.
    func refresh() {
        guard !running else { return }
        running = true
        Task.detached {
            // Off the main thread: the first access waits on a macOS permission prompt.
            if !Self.askedForAccess { Self.askedForAccess = true; Self.requestFolderAccess() }
            let decks = Self.search(type: "public.presentation", extensions: Self.pptExtensions)
            let pdfs = Self.search(type: "com.adobe.pdf", extensions: ["pdf"])
            await MainActor.run {
                self.running = false
                if decks != self.decks { self.decks = decks }
                if pdfs != self.pdfs { self.pdfs = pdfs }
            }
        }
    }

    // Desktop, Documents and Downloads are privacy-protected: until this app is allowed in, Spotlight hides
    // files there from it and no prompt appears. Listing each folder once makes macOS ask for permission.
    nonisolated(unsafe) static var askedForAccess = false

    nonisolated static func requestFolderAccess() {
        let fm = FileManager.default
        for dir in [FileManager.SearchPathDirectory.desktopDirectory, .documentDirectory, .downloadsDirectory] {
            if let url = fm.urls(for: dir, in: .userDomainMask).first {
                let ok = (try? fm.contentsOfDirectory(atPath: url.path)) != nil
                if !ok { Store.log("[Recent Files] no access to \(url.lastPathComponent)") }
            }
        }
    }

    nonisolated static func search(type: String, extensions: Set<String>) -> [RecentFile] {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/mdfind")
        p.arguments = ["-0", "kMDItemContentTypeTree == \"\(type)\" && kMDItemLastUsedDate >= $time.today(-365)"]
        let pipe = Pipe(); p.standardOutput = pipe; p.standardError = Pipe()
        do { try p.run() } catch { return [] }
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        p.waitUntilExit()
        let paths = String(decoding: data, as: UTF8.self).split(separator: "\0").map(String.init)

        let home = FileManager.default.homeDirectoryForCurrentUser.path
        var out: [RecentFile] = []
        for path in Set(paths) {
            guard extensions.contains((path as NSString).pathExtension.lowercased()),
                  !path.contains("/.Trash/"), !path.contains("/Library/"),
                  !(path as NSString).lastPathComponent.hasPrefix("~$"),   // Office lock files
                  FileManager.default.fileExists(atPath: path),
                  let item = MDItemCreate(nil, path as CFString),
                  let used = MDItemCopyAttribute(item, kMDItemLastUsedDate) as? Date else { continue }
            var dir = (path as NSString).deletingLastPathComponent
            if dir.hasPrefix(home + "/") { dir = String(dir.dropFirst(home.count + 1)) }
            out.append(RecentFile(id: path,
                                  name: ((path as NSString).lastPathComponent as NSString).deletingPathExtension,
                                  folder: dir.split(separator: "/").joined(separator: " › "),
                                  lastUsed: used))
        }
        return Array(out.sorted { $0.lastUsed > $1.lastUsed }.prefix(maxRows))
    }

    /// ⌥⌘C: put the selected file's path on the clipboard, as in Finder.
    func copyPath(_ given: String? = nil) {
        guard let p = given ?? selected else { return }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(p, forType: .string)
    }

    func open(_ path: String) {
        NSWorkspace.shared.open(URL(fileURLWithPath: path))
    }

    /// Rename a file, keeping its extension (`raw` is the name without it). False = the name was refused.
    func rename(_ path: String, to raw: String) -> Bool {
        let old = URL(fileURLWithPath: path)
        let stem = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if stem == old.deletingPathExtension().lastPathComponent { return true }
        guard !stem.isEmpty, !stem.hasPrefix("."), !stem.contains("/"), !stem.contains(":") else { return false }
        let ext = old.pathExtension
        let target = old.deletingLastPathComponent().appendingPathComponent(ext.isEmpty ? stem : stem + "." + ext)
        // A change of letter case only is fine; any other existing name is not.
        if FileManager.default.fileExists(atPath: target.path),
           target.lastPathComponent.lowercased() != old.lastPathComponent.lowercased() { return false }
        do { try FileManager.default.moveItem(at: old, to: target) } catch {
            Store.log("[Recent Files] rename failed: \(error.localizedDescription)")
            return false
        }
        // Show the new name at once; Spotlight catches up on a later refresh.
        func renamed(_ list: [RecentFile]) -> [RecentFile] {
            list.map { $0.id == path ? RecentFile(id: target.path, name: stem, folder: $0.folder, lastUsed: $0.lastUsed) : $0 }
        }
        decks = renamed(decks); pdfs = renamed(pdfs)
        selected = target.path
        return true
    }

    // MARK: Scrolling

    func maxScroll(_ col: Int) -> CGFloat {
        max(0, CGFloat(columns[col].count - Self.rowsShown) * Self.rowHeight)
    }

    func offset(_ col: Int) -> CGFloat { min(max(0, scroll[col]), maxScroll(col)) }

    /// Scroll wheel / trackpad over a column (`p` in card-window coordinates, top-left origin).
    func scrollBy(_ dy: CGFloat, at p: CGPoint) {
        guard let col = (0..<2).first(where: { rowFrames["col.\($0)"]?.contains(p) == true }) else { return }
        let new = min(max(0, offset(col) - dy), maxScroll(col))
        if new != scroll[col] { scroll[col] = new }
    }

    /// The file under a click, if its row is in view.
    func hit(_ p: CGPoint) -> String? {
        guard (0..<2).contains(where: { rowFrames["col.\($0)"]?.contains(p) == true }) else { return nil }
        return rowFrames.first { !$0.key.hasPrefix("col.") && $0.value.contains(p) }?.key
    }

    /// Scroll so the file's row is fully in view. True if it already was.
    @discardableResult
    func reveal(_ id: String) -> Bool {
        guard let col = columns.firstIndex(where: { $0.contains(id) }), let i = columns[col].firstIndex(of: id) else { return true }
        let h = Self.rowHeight, top = CGFloat(i) * h, shown = CGFloat(Self.rowsShown) * h
        var o = offset(col)
        if top < o { o = top }
        if top + h > o + shown { o = top + h - shown }
        guard o != scroll[col] else { return true }
        scroll[col] = o
        return false
    }

    // MARK: Keyboard

    enum Move { case up, down, left, right }

    func moveSelection(_ move: Move) {
        let cols = columns
        guard cols.contains(where: { !$0.isEmpty }) else { return }
        // Current position, or start at the top of the first non-empty column.
        var col = 0, row = -1
        if let sel = selected, let c = cols.firstIndex(where: { $0.contains(sel) }) {
            col = c; row = cols[c].firstIndex(of: sel) ?? 0
        } else {
            col = cols.firstIndex(where: { !$0.isEmpty }) ?? 0
            selected = move == .up ? cols[col].last : cols[col].first
            if let s = selected { reveal(s) }
            return
        }
        switch move {
        case .down: row = min(row + 1, cols[col].count - 1)
        case .up: row = max(row - 1, 0)
        case .left, .right:
            let other = move == .left ? col - 1 : col + 1
            guard cols.indices.contains(other), !cols[other].isEmpty else { return }
            col = other; row = min(row, cols[col].count - 1)
        }
        selected = cols[col][row]
        reveal(cols[col][row])
    }
}

// MARK: - Views

struct RowFramesKey: PreferenceKey {
    static let defaultValue: [String: CGRect] = [:]
    static func reduce(value: inout [String: CGRect], nextValue: () -> [String: CGRect]) {
        value.merge(nextValue()) { $1 }
    }
}

struct FileRow: View {
    let file: RecentFile
    var selected = false
    let now: Date          // passed in so the time label refreshes (e.g. when the day changes)

    var body: some View {
        // The time sits at the start of the second line, so a narrow column keeps room for the name.
        HStack(spacing: 6) {
            Image(nsImage: NSWorkspace.shared.icon(forFile: file.id))
                .resizable().frame(width: 22, height: 22)
            VStack(alignment: .leading, spacing: 1) {
                Text(file.name).font(.system(size: 12, weight: .medium)).lineLimit(1).truncationMode(.middle)
                HStack(spacing: 4) {
                    Text(when(file.lastUsed)).monospacedDigit().fixedSize()
                    Text(file.folder).lineLimit(1).truncationMode(.head)
                }
                .font(.system(size: 10)).foregroundStyle(.secondary)
            }
            Spacer(minLength: 0)
        }
        .padding(.vertical, 3)
        .padding(.horizontal, 6)
        .background(RoundedRectangle(cornerRadius: 8, style: .continuous)
            .fill(selected ? Color.accentColor.opacity(0.15) : Color.clear))
        .padding(.horizontal, -6)
        .contentShape(Rectangle())
        .background(GeometryReader { g in
            Color.clear.preference(key: RowFramesKey.self, value: [file.id: g.frame(in: .global)])
        })
        .contextMenu {
            Button("Open") { FileStore.shared.open(file.id) }
            Button("Show in Finder") { NSWorkspace.shared.activateFileViewerSelecting([file.url]) }
            Button("Copy path") { FileStore.shared.copyPath(file.id) }
        }
    }

    // Time if opened today, otherwise the date.
    func when(_ d: Date) -> String {
        let cal = Calendar.current
        let f = DateFormatter()
        if cal.isDate(d, inSameDayAs: now) { f.dateFormat = "HH:mm" }
        else { f.dateFormat = cal.isDate(d, equalTo: now, toGranularity: .year) ? "d MMM" : "d MMM yy" }
        return f.string(from: d)
    }
}

struct FileColumn: View {
    let index: Int          // 0 PowerPoint, 1 PDF
    let title: String
    let symbol: String
    let tint: Color
    let files: [RecentFile]
    let selected: String?
    let now: Date
    let empty: String
    let offset: CGFloat
    let maxOffset: CGFloat

    var body: some View {
        let rowH = FileStore.rowHeight, shown = CGFloat(FileStore.rowsShown) * rowH
        VStack(alignment: .leading, spacing: 5) {
            HStack(spacing: 5) {
                Image(systemName: symbol).foregroundStyle(tint)
                Text(title.uppercased()).foregroundStyle(.secondary)
            }
            .font(.system(size: 10, weight: .bold))
            if files.isEmpty {
                Text(empty).font(.system(size: 11)).foregroundStyle(.secondary).padding(.top, 2)
            }
            ZStack(alignment: .topTrailing) {
                VStack(alignment: .leading, spacing: 0) {
                    ForEach(files) { FileRow(file: $0, selected: selected == $0.id, now: now).frame(height: rowH) }
                }
                .padding(.trailing, maxOffset > 0 ? 7 : 0)
                .offset(y: -offset)
                .frame(height: shown, alignment: .top)
                if maxOffset > 0 {   // scrollbar: a track with a thumb sized to the part in view
                    let thumb = max(18, shown * shown / (CGFloat(files.count) * rowH))
                    Capsule().fill(Color.primary.opacity(0.07)).frame(width: 3, height: shown)
                    Capsule().fill(Color.primary.opacity(0.35)).frame(width: 3, height: thumb)
                        .offset(y: (shown - thumb) * offset / maxOffset)
                }
            }
            .frame(height: shown, alignment: .top)
            .padding(.horizontal, 6)   // room for the selection highlight, which reaches 6pt past the row
            .clipped()
            .padding(.horizontal, -6)
            .background(GeometryReader { g in
                Color.clear.preference(key: RowFramesKey.self, value: ["col.\(index)": g.frame(in: .global)])
            })
        }
        .frame(maxWidth: .infinity, alignment: .topLeading)
    }
}

// Two grid cells each way: 344×344, inset 8pt in a 360×360 window (as wide as the Genshin card).
// Each column keeps 20 files, shows 7 and scrolls with the wheel / trackpad.
struct RecentFilesWidgetView: View {
    @ObservedObject var store: FileStore

    var body: some View {
        TimelineView(.periodic(from: .now, by: 60)) { ctx in
            VStack(alignment: .leading, spacing: 8) {
                HStack(spacing: 6) {
                    Image(systemName: "clock.arrow.circlepath")
                        .foregroundStyle(Color(red: 0.85, green: 0.47, blue: 0.34))
                    Text("Recent Files")
                    Spacer()
                }
                .font(.system(size: 14, weight: .bold))

                HStack(alignment: .top, spacing: 9) {
                    FileColumn(index: 0, title: "PowerPoint", symbol: "rectangle.on.rectangle.angled.fill",
                               tint: Color(red: 0.77, green: 0.24, blue: 0.13),
                               files: store.decks, selected: store.selected, now: ctx.date,
                               empty: "No recent presentations",
                               offset: store.offset(0), maxOffset: store.maxScroll(0))
                    Rectangle().fill(Color.primary.opacity(0.08)).frame(width: 1)
                    FileColumn(index: 1, title: "PDF", symbol: "doc.richtext.fill",
                               tint: Color(red: 0.86, green: 0.20, blue: 0.18),
                               files: store.pdfs, selected: store.selected, now: ctx.date,
                               empty: "No recent PDFs",
                               offset: store.offset(1), maxOffset: store.maxScroll(1))
                }
            }
            .padding(14)
            .frame(width: 344, height: 344, alignment: .topLeading)
            .background(CardBackground())
            .clipShape(RoundedRectangle(cornerRadius: 22, style: .continuous))
            .onPreferenceChange(RowFramesKey.self) { frames in
                MainActor.assumeIsolated { FileStore.shared.rowFrames = frames }
            }
            .contextMenu {
                Button("Refresh") { store.refresh() }
                Button("Move under Claude") { WidgetManager.shared.placeDefault(.powerpoint) }
                Button("Hide this widget") { WidgetManager.shared.setVisible(.powerpoint, false) }
                Button("Quit MacBook Desktop Widget") { NSApp.terminate(nil) }
            }
            .padding(8)
        }
    }
}
