// Recent PowerPoint widget: recently opened presentations; double-click (or ↑/↓ + Return) to open.
// Data comes from Spotlight's "last opened" date (kMDItemLastUsedDate).

import SwiftUI
import AppKit

// MARK: - Model

struct Deck: Identifiable, Equatable {
    let id: String          // full path
    let name: String
    let folder: String
    let lastUsed: Date
    var url: URL { URL(fileURLWithPath: id) }
}

@MainActor
final class DeckStore: ObservableObject {
    static let shared = DeckStore()
    nonisolated static let maxRows = 7
    nonisolated static let extensions: Set<String> = ["ppt", "pptx", "pptm", "pps", "ppsx", "ppsm", "pot", "potx", "potm"]

    @Published var decks: [Deck] = []
    @Published var selected: String?
    var rowFrames: [String: CGRect] = [:]     // row frames in the hosting view, for click handling

    private var timer: Timer?
    private var running = false

    init() {
        refresh()
        timer = Timer.scheduledTimer(withTimeInterval: 20, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.refresh() }
        }
    }

    func rebuild() { refresh() }

    // Spotlight via `mdfind` (the in-process NSMetadataQuery returned nothing here), off the main thread.
    func refresh() {
        guard !running else { objectWillChange.send(); return }
        running = true
        Task.detached {
            // Off the main thread: the first access waits on a macOS permission prompt.
            if !Self.askedForAccess { Self.askedForAccess = true; Self.requestFolderAccess() }
            let found = Self.search()
            await MainActor.run {
                self.running = false
                if found != self.decks { self.decks = found } else { self.objectWillChange.send() }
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
                log("folder \(url.lastPathComponent): \(ok ? "accessible" : "no access")")
            }
        }
    }

    nonisolated static func log(_ msg: String) { Store.log("[PowerPoint] " + msg) }

    nonisolated static func search() -> [Deck] {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/mdfind")
        p.arguments = ["-0", "kMDItemContentTypeTree == \"public.presentation\" && kMDItemLastUsedDate >= $time.today(-365)"]
        let pipe = Pipe(); p.standardOutput = pipe; p.standardError = Pipe()
        do { try p.run() } catch { return [] }
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        p.waitUntilExit()
        let paths = String(decoding: data, as: UTF8.self).split(separator: "\0").map(String.init)

        let home = FileManager.default.homeDirectoryForCurrentUser.path
        var out: [Deck] = []
        for path in Set(paths) {
            guard extensions.contains((path as NSString).pathExtension.lowercased()),
                  !path.contains("/.Trash/"),
                  !(path as NSString).lastPathComponent.hasPrefix("~$"),
                  FileManager.default.fileExists(atPath: path),
                  let item = MDItemCreate(nil, path as CFString),
                  let used = MDItemCopyAttribute(item, kMDItemLastUsedDate) as? Date else { continue }
            var dir = (path as NSString).deletingLastPathComponent
            if dir.hasPrefix(home + "/") { dir = String(dir.dropFirst(home.count + 1)) }
            out.append(Deck(id: path,
                            name: ((path as NSString).lastPathComponent as NSString).deletingPathExtension,
                            folder: dir.split(separator: "/").joined(separator: " › "),
                            lastUsed: used))
        }
        if out.isEmpty { log("search: mdfind returned \(paths.count) paths, 0 usable") }
        return Array(out.sorted { $0.lastUsed > $1.lastUsed }.prefix(maxRows))
    }

    func open(_ path: String) {
        NSWorkspace.shared.open(URL(fileURLWithPath: path))
    }
}

// MARK: - Views

struct RowFramesKey: PreferenceKey {
    static let defaultValue: [String: CGRect] = [:]
    static func reduce(value: inout [String: CGRect], nextValue: () -> [String: CGRect]) {
        value.merge(nextValue()) { $1 }
    }
}

struct DeckRow: View {
    let deck: Deck
    var selected = false
    var body: some View {
        HStack(spacing: 9) {
            Image(nsImage: NSWorkspace.shared.icon(forFile: deck.id))
                .resizable().frame(width: 26, height: 26)
            VStack(alignment: .leading, spacing: 1) {
                Text(deck.name).font(.system(size: 12, weight: .medium)).lineLimit(1)
                Text(deck.folder).font(.system(size: 10)).foregroundStyle(.secondary)
                    .lineLimit(1).truncationMode(.head)
            }
            Spacer(minLength: 4)
            Text(when(deck.lastUsed))
                .font(.system(size: 10).monospacedDigit()).foregroundStyle(.secondary)
        }
        .padding(.vertical, 3)
        .padding(.horizontal, 6)
        .background(RoundedRectangle(cornerRadius: 8, style: .continuous)
            .fill(selected ? Color.accentColor.opacity(0.15) : Color.clear))
        .padding(.horizontal, -6)
        .contentShape(Rectangle())
        .background(GeometryReader { g in
            Color.clear.preference(key: RowFramesKey.self, value: [deck.id: g.frame(in: .global)])
        })
        .contextMenu {
            Button("Open") { DeckStore.shared.open(deck.id) }
            Button("Show in Finder") { NSWorkspace.shared.activateFileViewerSelecting([deck.url]) }
        }
    }

    func when(_ d: Date) -> String {
        let cal = Calendar.current
        let f = DateFormatter()
        if cal.isDateInToday(d) { f.dateFormat = "HH:mm"; return f.string(from: d) }
        if cal.isDateInYesterday(d) { return "Yesterday" }
        f.dateFormat = cal.isDate(d, equalTo: Date(), toGranularity: .year) ? "d MMM" : "d MMM yy"
        return f.string(from: d)
    }
}

// Same width as the ClaudeMeter card (344), two grid cells tall (344), inset 8pt in a 360×360 window.
struct PowerPointWidgetView: View {
    @ObservedObject var store: DeckStore

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 6) {
                Image(systemName: "rectangle.on.rectangle.angled.fill")
                    .foregroundStyle(Color(red: 0.77, green: 0.24, blue: 0.13))
                Text("Recent PowerPoint")
                Spacer()
            }
            .font(.system(size: 14, weight: .bold))
            .padding(.bottom, 2)

            if store.decks.isEmpty {
                Text("No recently opened presentations").font(.system(size: 11)).foregroundStyle(.secondary)
            }
            ForEach(store.decks) { DeckRow(deck: $0, selected: store.selected == $0.id) }
            Spacer(minLength: 0)
        }
        .padding(14)
        .frame(width: 344, height: 344, alignment: .topLeading)
        .background(CardBackground())
        .clipShape(RoundedRectangle(cornerRadius: 22, style: .continuous))
        .onPreferenceChange(RowFramesKey.self) { frames in
            MainActor.assumeIsolated { DeckStore.shared.rowFrames = frames }
        }
        .contextMenu {
            Button("Refresh") { store.rebuild() }
            Button("Move under Claude") { WidgetManager.shared.placeDefault(.powerpoint) }
            Button("Hide this widget") { WidgetManager.shared.setVisible(.powerpoint, false) }
            Button("Quit MacBook Desktop Widget") { NSApp.terminate(nil) }
        }
        .padding(8)
    }
}
