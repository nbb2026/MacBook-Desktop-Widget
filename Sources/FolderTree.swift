// Folder Tree widget: a folder drawn as a left-to-right tree. The root's contents are the first column;
// clicking a folder branches its contents out in the next column to the right, with connector lines. When the
// tree gets deeper than three columns the view slides right and a back chip appears in the top-left corner.
// Choose the folder from the card's right-click menu (stored in UserDefaults as "tree.root").

import SwiftUI
import AppKit

struct TreeItem: Identifiable, Equatable {
    let name: String
    let url: URL
    let isFolder: Bool
    var id: String { url.path }
}

/// One drawn row: an item, or the "+ N more" row that stands for the rest of a long folder.
struct TreeRow: Identifiable {
    let id: String
    let rect: CGRect           // in card coordinates (top-left origin)
    let item: TreeItem?        // nil for the "+ N more" row
    let level: Int             // depth below the root (0 = the root's own children)
    let more: Int              // > 0 for the "+ N more" row
    let onPath: Bool           // an expanded folder
    let parent: URL
}

struct TreeLayout {
    var anchor = CGRect.zero
    var anchorName = ""
    var anchorIsRoot = true
    var rows: [TreeRow] = []
    var links: [(from: CGPoint, to: CGPoint, strong: Bool)] = []
}

@MainActor
final class TreeStore: ObservableObject {
    static let shared = TreeStore()
    static let card = CGSize(width: 524, height: 344)
    static let columns = 3
    static let rowHeight: CGFloat = 18
    static let maxRows = 17

    @Published var root: URL?
    @Published var path: [String] = []        // expanded folder names, from the root down
    @Published var selectedFile: String?      // path of the file clicked last
    @Published var tick = 0                   // bumps when folder contents are re-read
    private var cache: [String: [TreeItem]] = [:]
    private var loading: Set<String> = []
    private var timer: Timer?
    private let d = UserDefaults.standard

    init() {
        if let p = d.string(forKey: "tree.root") { root = URL(fileURLWithPath: p) }
        path = d.stringArray(forKey: "tree.path") ?? []
        timer = Timer.scheduledTimer(withTimeInterval: 30, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.reload() }
        }
    }

    /// Re-read the folders on screen, keeping the old listing visible until the new one arrives.
    func reload() {
        for key in Array(cache.keys) where !loading.contains(key) {
            loading.insert(key)
            let url = URL(fileURLWithPath: key)
            Task.detached {
                let items = Self.read(url)
                await MainActor.run {
                    self.loading.remove(key)
                    if self.cache[key] != items { self.cache[key] = items; self.tick += 1 }
                }
            }
        }
    }

    func setRoot(_ url: URL?) {
        root = url
        path = []
        selectedFile = nil
        d.set(url?.path, forKey: "tree.root")
        d.set(path, forKey: "tree.path")
        cache.removeAll()
        tick += 1
    }

    func chooseRoot() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.allowsMultipleSelection = false
        panel.prompt = "Show as tree"
        NSApp.activate(ignoringOtherApps: true)
        if panel.runModal() == .OK, let url = panel.url { setRoot(url) }
    }

    /// Contents of a folder from the cache. A folder not read yet comes back empty and is read in the
    /// background (never on the main thread: the first read of a protected folder such as Desktop waits for
    /// the macOS permission prompt, which would freeze every widget).
    func children(of url: URL) -> [TreeItem] {
        if let hit = cache[url.path] { return hit }
        let key = url.path
        guard !loading.contains(key) else { return [] }
        loading.insert(key)
        Task.detached {
            let items = Self.read(url)
            await MainActor.run {
                self.loading.remove(key)
                self.cache[key] = items
                self.tick += 1
            }
        }
        return []
    }

    /// Folders first, then files, each in Finder's order. Hidden files, caches and Office lock files are left out.
    nonisolated static func read(_ url: URL) -> [TreeItem] {
        let urls = (try? FileManager.default.contentsOfDirectory(
            at: url, includingPropertiesForKeys: [.isDirectoryKey, .isPackageKey], options: [.skipsHiddenFiles])) ?? []
        return urls.compactMap { u -> TreeItem? in
            let name = u.lastPathComponent
            if name.hasPrefix("~$") || name.hasPrefix("$") || name == "__pycache__" || name == "node_modules" { return nil }
            let v = try? u.resourceValues(forKeys: [.isDirectoryKey, .isPackageKey])
            return TreeItem(name: name, url: u, isFolder: (v?.isDirectory ?? false) && !(v?.isPackage ?? false))
        }.sorted {
            $0.isFolder != $1.isFolder ? $0.isFolder
                : $0.name.localizedStandardCompare($1.name) == .orderedAscending
        }
    }

    private func url(level: Int) -> URL? {
        guard var u = root else { return nil }
        for name in path.prefix(level) { u = u.appendingPathComponent(name) }
        return u
    }

    /// Geometry for the whole card: up to three columns of rows, the connector lines and the back chip.
    func layout() -> TreeLayout {
        var out = TreeLayout()
        guard let root else { return out }
        // Drop expanded folders that no longer exist.
        var valid: [String] = []
        var u = root
        for name in path {
            let next = u.appendingPathComponent(name)
            if let listed = cache[u.path], !listed.contains(where: { $0.name == name && $0.isFolder }) { break }
            valid.append(name); u = next
        }
        if valid != path {   // not during a view update: fix the path, then draw again
            DispatchQueue.main.async { MainActor.assumeIsolated { self.setPath(valid) } }
            return out
        }

        let levels = path.count + 1                         // columns that exist
        let first = max(0, levels - Self.columns)           // level shown in the first column
        // No root node: the first column fans out from a point at the left edge.
        let pad: CGFloat = 12, lead: CGFloat = 18, gap: CGFloat = 20
        let colW = (Self.card.width - pad * 2 - lead - gap * CGFloat(Self.columns - 1)) / CGFloat(Self.columns)
        let midY = Self.card.height / 2

        let anchorURL = url(level: first) ?? root
        out.anchorIsRoot = first == 0
        out.anchorName = anchorURL.lastPathComponent
        // When the tree has slid right, a small "back" chip sits in the top-left corner.
        out.anchor = out.anchorIsRoot ? .zero : CGRect(x: pad, y: 8, width: 150, height: 18)
        var from = CGPoint(x: pad - 4, y: midY)

        for col in 0..<Self.columns {
            let level = first + col
            guard level < levels, let folder = url(level: level) else { break }
            let all = children(of: folder)
            let shown = all.count > Self.maxRows ? Array(all.prefix(Self.maxRows - 1)) : all
            let extra = all.count - shown.count
            let count = shown.count + (extra > 0 ? 1 : 0)
            let x = pad + lead + CGFloat(col) * (colW + gap)
            let top = midY - CGFloat(count) * Self.rowHeight / 2
            let expanded = level < path.count ? path[level] : nil
            var next: CGPoint?
            for (i, item) in shown.enumerated() {
                let rect = CGRect(x: x, y: top + CGFloat(i) * Self.rowHeight, width: colW, height: Self.rowHeight)
                let on = item.isFolder && item.name == expanded
                out.rows.append(TreeRow(id: item.id, rect: rect, item: item, level: level, more: 0, onPath: on, parent: folder))
                out.links.append((from, CGPoint(x: rect.minX, y: rect.midY), on))
                if on { next = CGPoint(x: rect.maxX, y: rect.midY) }
            }
            if extra > 0 {
                let rect = CGRect(x: x, y: top + CGFloat(shown.count) * Self.rowHeight, width: colW, height: Self.rowHeight)
                out.rows.append(TreeRow(id: folder.path + "/+more", rect: rect, item: nil, level: level, more: extra,
                                        onPath: false, parent: folder))
                out.links.append((from, CGPoint(x: rect.minX, y: rect.midY), false))
            }
            guard let n = next else { break }
            from = n
        }
        return out
    }

    /// A click at `p` (card coordinates). One click expands or collapses a folder, or selects a file;
    /// a double-click opens the item. The left node steps back up when the tree has slid right.
    func click(at p: CGPoint, count: Int) {
        let l = layout()
        if !l.anchorIsRoot, l.anchor.contains(p) { setPath(Array(path.dropLast())); return }
        guard let row = l.rows.first(where: { $0.rect.contains(p) }) else { return }
        guard let item = row.item else { NSWorkspace.shared.open(row.parent); return }
        if count >= 2 { NSWorkspace.shared.open(item.url); return }
        if item.isFolder {
            selectedFile = nil
            setPath(row.onPath ? Array(path.prefix(row.level)) : Array(path.prefix(row.level)) + [item.name])
        } else {
            selectedFile = item.id
        }
    }

    private func setPath(_ new: [String]) {
        path = new
        d.set(new, forKey: "tree.path")
    }
}

// MARK: - Views

struct TreeRowView: View {
    let row: TreeRow
    let selected: Bool

    var body: some View {
        HStack(spacing: 4) {
            if let item = row.item {
                if item.isFolder {
                    Image(systemName: row.onPath ? "folder.fill" : "folder")
                        .font(.system(size: 10)).foregroundStyle(Color.accentColor).frame(width: 14)
                } else {
                    Image(nsImage: NSWorkspace.shared.icon(forFile: item.url.path))
                        .resizable().frame(width: 13, height: 13).frame(width: 14)
                }
                Text(item.name)
                    .font(.system(size: 11, weight: row.onPath ? .semibold : .regular))
                    .lineLimit(1).truncationMode(.middle)
                Spacer(minLength: 0)
                if item.isFolder {
                    Image(systemName: "chevron.right").font(.system(size: 7, weight: .bold))
                        .foregroundStyle(row.onPath ? Color.accentColor : Color.secondary.opacity(0.6))
                }
            } else {
                Text("+ \(row.more) more…").font(.system(size: 10)).foregroundStyle(.secondary).padding(.leading, 18)
                Spacer(minLength: 0)
            }
        }
        .padding(.horizontal, 5)
        .frame(width: row.rect.width, height: row.rect.height - 2)
        .background(RoundedRectangle(cornerRadius: 5, style: .continuous)
            .fill(row.onPath || selected ? Color.accentColor.opacity(0.15) : Color.clear))
        .frame(width: row.rect.width, height: row.rect.height)
        .contextMenu {
            if let item = row.item {
                Button("Open") { NSWorkspace.shared.open(item.url) }
                Button("Show in Finder") { NSWorkspace.shared.activateFileViewerSelecting([item.url]) }
            }
        }
    }
}

// Same size as the Recent Files card: 524×344, inset 8pt in a 540×360 window.
struct FolderTreeWidgetView: View {
    @ObservedObject var store: TreeStore

    var body: some View {
        let l = store.layout()
        ZStack(alignment: .topLeading) {
            if store.root == nil {
                VStack(spacing: 6) {
                    Image(systemName: "point.3.connected.trianglepath.dotted").font(.system(size: 26))
                        .foregroundStyle(Color(red: 0.85, green: 0.47, blue: 0.34))
                    Text("Folder Tree").font(.system(size: 14, weight: .bold))
                    Text("Right-click and choose a folder to show").font(.system(size: 11)).foregroundStyle(.secondary)
                }
                .frame(width: TreeStore.card.width, height: TreeStore.card.height)
            } else {
                // Connector lines: a smooth S-curve from the parent to each child.
                Canvas { ctx, _ in
                    for strong in [false, true] {
                        var path = Path()
                        for link in l.links where link.strong == strong {
                            let mid = (link.from.x + link.to.x) / 2
                            path.move(to: link.from)
                            path.addCurve(to: link.to, control1: CGPoint(x: mid, y: link.from.y),
                                          control2: CGPoint(x: mid, y: link.to.y))
                        }
                        ctx.stroke(path, with: .color(strong ? Color.accentColor.opacity(0.9) : Color.primary.opacity(0.16)),
                                   lineWidth: strong ? 1.5 : 1)
                    }
                }
                .frame(width: TreeStore.card.width, height: TreeStore.card.height)
                .allowsHitTesting(false)

                // Back chip, only while the tree has slid right past the root.
                if !l.anchorIsRoot {
                    HStack(spacing: 3) {
                        Image(systemName: "chevron.left").font(.system(size: 8, weight: .bold))
                        Text(l.anchorName).font(.system(size: 10, weight: .semibold)).lineLimit(1).truncationMode(.middle)
                    }
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, 7)
                    .frame(height: l.anchor.height)
                    .background(Capsule().fill(Color.primary.opacity(0.07)))
                    .frame(width: l.anchor.width, alignment: .leading)
                    .offset(x: l.anchor.minX, y: l.anchor.minY)
                }

                ForEach(l.rows) { row in
                    TreeRowView(row: row, selected: row.item?.id == store.selectedFile)
                        .offset(x: row.rect.minX, y: row.rect.minY)
                }
            }
        }
        .frame(width: TreeStore.card.width, height: TreeStore.card.height, alignment: .topLeading)
        .background(CardBackground())
        .clipShape(RoundedRectangle(cornerRadius: 22, style: .continuous))
        .contextMenu {
            Button("Choose folder…") { store.chooseRoot() }
            if let root = store.root {
                Button("Open \(root.lastPathComponent) in Finder") { NSWorkspace.shared.open(root) }
                Button("Collapse all") { store.path = []; UserDefaults.standard.set([String](), forKey: "tree.path") }
                Button("Refresh") { store.reload() }
            }
            Divider()
            Button("Hide this widget") { WidgetManager.shared.setVisible(.tree, false) }
            Button("Quit MacBook Desktop Widget") { NSApp.terminate(nil) }
        }
        .padding(8)
    }
}
