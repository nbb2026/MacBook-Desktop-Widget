// Folder Tree widget: a folder drawn as a left-to-right tree. The root's contents are the first column;
// clicking a folder branches its contents out in the next column to the right, with connector lines. When the
// tree gets deeper than two columns the view slides right and a back chip appears in the top-left corner.
// Long columns scroll. Click an item and press Return to rename it in place (Esc cancels), or ⌥⌘C to copy its path.
// The arrow keys move the selection: up/down within a column, right into a folder, left back out.
// Choose the folder from the card's right-click menu (stored in UserDefaults as "tree.root").

import SwiftUI
import AppKit

struct TreeItem: Identifiable, Equatable {
    let name: String
    let url: URL
    let isFolder: Bool
    var id: String { url.path }
}

/// One drawn row.
struct TreeRow: Identifiable {
    let id: String
    let rect: CGRect           // in card coordinates (top-left origin)
    let item: TreeItem
    let level: Int             // depth below the root (0 = the root's own children)
    let onPath: Bool           // an expanded folder
    let parent: URL
}

/// One column on screen: where it is, which folder it lists and how far it can scroll.
struct TreeColumn {
    let minX: CGFloat
    let maxX: CGFloat
    let key: String            // the folder's path
    let maxOffset: CGFloat     // 0 when everything fits
}

struct TreeLayout {
    var anchor = CGRect.zero
    var anchorName = ""
    var anchorIsRoot = true
    var rows: [TreeRow] = []
    var links: [(from: CGPoint, to: CGPoint, strong: Bool)] = []
    var columns: [TreeColumn] = []
    var bars: [CGRect] = []    // scroll indicators of the columns that scroll
}

@MainActor
final class TreeStore: ObservableObject {
    static let shared = TreeStore()
    static let card = CGSize(width: 344, height: 344)
    static let columns = 2
    static let rowHeight: CGFloat = 18

    @Published var root: URL?
    @Published var path: [String] = []        // expanded folder names, from the root down
    @Published var selected: String?          // path of the item clicked last (file or folder)
    @Published var scroll: [String: CGFloat] = [:]   // scroll offset of each long folder, by folder path
    @Published var tick = 0                   // bumps when folder contents are re-read
    @Published var refreshing = false         // a moment after the refresh button was clicked: the button dims
    static let refreshRect = CGRect(x: 8, y: 7, width: 18, height: 18)   // refresh button, top-left corner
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
        selected = nil
        scroll = [:]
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

    /// The refresh button: re-read the folders now, and dim the button briefly so the click shows.
    func refreshNow() {
        reload()
        refreshing = true
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) { MainActor.assumeIsolated { self.refreshing = false } }
    }

    /// Geometry for the whole card: up to two columns of rows, the connector lines and the back chip.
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
        // When the tree has slid right, a small "back" chip sits in the top-left corner, after the refresh button.
        out.anchor = out.anchorIsRoot ? .zero : CGRect(x: Self.refreshRect.maxX + 6, y: 7, width: 150, height: 18)
        var from = CGPoint(x: pad - 4, y: midY)

        // Rows live between these two lines; a column taller than that scrolls, a shorter one is centred.
        let topInset: CGFloat = out.anchorIsRoot ? 8 : 30, bottomInset: CGFloat = 8
        let available = Self.card.height - topInset - bottomInset

        for col in 0..<Self.columns {
            let level = first + col
            guard level < levels, let folder = url(level: level) else { break }
            let all = children(of: folder)
            let x = pad + lead + CGFloat(col) * (colW + gap)
            let content = CGFloat(all.count) * Self.rowHeight
            let maxOffset = max(0, content - available)
            let offset = min(max(0, scroll[folder.path] ?? 0), maxOffset)
            let top = maxOffset > 0 ? topInset - offset : topInset + (available - content) / 2
            out.columns.append(TreeColumn(minX: x - gap / 2, maxX: x + colW + gap / 2, key: folder.path, maxOffset: maxOffset))
            if maxOffset > 0 {
                let h = max(24, available * available / content)
                out.bars.append(CGRect(x: x + colW + 2, y: topInset + (available - h) * offset / maxOffset, width: 2.5, height: h))
            }
            let expanded = level < path.count ? path[level] : nil
            var next: CGPoint?
            for (i, item) in all.enumerated() {
                let rect = CGRect(x: x, y: top + CGFloat(i) * Self.rowHeight, width: colW, height: Self.rowHeight)
                let on = item.isFolder && item.name == expanded
                // The branch to the next column leaves from the expanded folder, or from the edge it scrolled past.
                if on { next = CGPoint(x: rect.maxX, y: min(max(rect.midY, topInset), topInset + available)) }
                guard rect.midY >= topInset - 1, rect.midY <= topInset + available + 1 else { continue }   // scrolled out
                out.rows.append(TreeRow(id: item.id, rect: rect, item: item, level: level, onPath: on, parent: folder))
                out.links.append((from, CGPoint(x: rect.minX, y: rect.midY), on))
            }
            guard let n = next else { break }
            from = n
        }
        return out
    }

    /// Scroll the column under `p` (card coordinates) by `dy` points.
    func scrollBy(_ dy: CGFloat, at p: CGPoint) {
        guard let col = layout().columns.first(where: { p.x >= $0.minX && p.x < $0.maxX }), col.maxOffset > 0 else { return }
        let now = min(max(0, scroll[col.key] ?? 0), col.maxOffset)
        let new = min(max(0, now - dy), col.maxOffset)
        if new != now { scroll[col.key] = new }
    }

    enum Move { case up, down, left, right }

    /// Arrow keys. Up/down move the selection within its column (scrolling it into view); right opens the
    /// selected folder and steps into it; left steps back to the folder the column belongs to.
    func moveSelection(_ move: Move) {
        guard root != nil else { return }
        let firstShown = max(0, path.count + 1 - Self.columns)
        // Which column is the selection in? (Its parent folder must be one of the folders on the path.)
        var level: Int?
        if let selected {
            let parent = URL(fileURLWithPath: selected).deletingLastPathComponent().path
            level = (0...path.count).first { url(level: $0)?.path == parent }
        }
        guard let level, let folder = url(level: level),
              let index = children(of: folder).firstIndex(where: { $0.id == selected }) else {
            // Nothing selected yet: start at the expanded folder of the first column, or its first item.
            guard let folder = url(level: firstShown) else { return }
            let list = children(of: folder)
            let start = firstShown < path.count ? list.firstIndex { $0.name == path[firstShown] } : nil
            if !list.isEmpty { select(start ?? 0, in: folder, level: firstShown) }
            return
        }
        let list = children(of: folder)
        switch move {
        case .up: select(max(0, index - 1), in: folder, level: level)
        case .down: select(min(list.count - 1, index + 1), in: folder, level: level)
        case .right:
            let item = list[index]
            guard item.isFolder else { return }
            if !(level < path.count && path[level] == item.name) { setPath(Array(path.prefix(level)) + [item.name]) }
            if !children(of: item.url).isEmpty { select(0, in: item.url, level: level + 1) }   // empty while it loads
        case .left:
            guard level > 0, let parent = url(level: level - 1),
                  let i = children(of: parent).firstIndex(where: { $0.name == path[level - 1] }) else { return }
            select(i, in: parent, level: level - 1)
        }
    }

    /// Select item `index` of `folder` and scroll its column so the row is on screen.
    private func select(_ index: Int, in folder: URL, level: Int) {
        let list = children(of: folder)
        guard list.indices.contains(index) else { return }
        selected = list[index].id
        let slid = path.count + 1 > Self.columns
        let available = Self.card.height - (slid ? 30 : 8) - 8
        let content = CGFloat(list.count) * Self.rowHeight
        guard content > available else { return }
        let top = CGFloat(index) * Self.rowHeight
        var offset = min(max(0, scroll[folder.path] ?? 0), content - available)
        if top < offset { offset = top }
        if top + Self.rowHeight > offset + available { offset = top + Self.rowHeight - available }
        scroll[folder.path] = offset
    }

    /// Put a path on the clipboard: the given one, else the selected item's, else the root folder's.
    func copyPath(_ given: String? = nil) {
        guard let p = given ?? selected ?? root?.path else { return }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(p, forType: .string)
    }

    /// The row of the selected item, if it is on screen (used to place the rename field).
    func selectedRow() -> TreeRow? {
        guard let selected else { return nil }
        return layout().rows.first { $0.id == selected }
    }

    /// Rename a file or folder in place. Returns false (and changes nothing) if the name is not usable.
    func rename(_ row: TreeRow, to raw: String) -> Bool {
        let name = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        let old = row.item
        if name == old.name { return true }
        guard !name.isEmpty, !name.hasPrefix("."), !name.contains("/"), !name.contains(":") else { return false }
        let target = row.parent.appendingPathComponent(name)
        // A change of letter case only is fine; any other existing name is not.
        if FileManager.default.fileExists(atPath: target.path), name.lowercased() != old.name.lowercased() { return false }
        do { try FileManager.default.moveItem(at: old.url, to: target) } catch {
            Store.log("tree: rename failed: \(error.localizedDescription)")
            return false
        }
        if row.onPath, row.level < path.count { var p = path; p[row.level] = name; setPath(p) }
        // Show the new name at once; the background re-read then confirms it.
        if var list = cache[row.parent.path], let i = list.firstIndex(where: { $0.id == old.id }) {
            list[i] = TreeItem(name: name, url: target, isFolder: old.isFolder)
            cache[row.parent.path] = list.sorted {
                $0.isFolder != $1.isFolder ? $0.isFolder : $0.name.localizedStandardCompare($1.name) == .orderedAscending
            }
        }
        if let moved = scroll.removeValue(forKey: old.url.path) { scroll[target.path] = moved }
        selected = target.path
        tick += 1
        reload()
        return true
    }

    /// A click at `p` (card coordinates). One click selects the item and, for a folder, expands or collapses
    /// it; a double-click opens it. The back chip steps up when the tree has slid right.
    func click(at p: CGPoint, count: Int) {
        let l = layout()
        if root != nil, Self.refreshRect.insetBy(dx: -4, dy: -4).contains(p) { refreshNow(); return }
        if !l.anchorIsRoot, l.anchor.contains(p) { setPath(Array(path.dropLast())); return }
        guard let row = l.rows.first(where: { $0.rect.contains(p) }) else { selected = nil; return }
        let item = row.item
        if count >= 2 { NSWorkspace.shared.open(item.url); return }
        selected = item.id
        if item.isFolder {
            setPath(row.onPath ? Array(path.prefix(row.level)) : Array(path.prefix(row.level)) + [item.name])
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
            let item = row.item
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
        }
        .padding(.horizontal, 5)
        .frame(width: row.rect.width, height: row.rect.height - 2)
        .background(RoundedRectangle(cornerRadius: 5, style: .continuous)
            .fill(selected ? Color.accentColor.opacity(0.28) : (row.onPath ? Color.accentColor.opacity(0.13) : Color.clear)))
        .frame(width: row.rect.width, height: row.rect.height)
        .contextMenu {
            Button("Open") { NSWorkspace.shared.open(row.item.url) }
            Button("Show in Finder") { NSWorkspace.shared.activateFileViewerSelecting([row.item.url]) }
            Button("Copy path") { TreeStore.shared.copyPath(row.item.url.path) }
        }
    }
}

// Same size as the Recent Files card: 344×344, inset 8pt in a 360×360 window (two grid cells each way).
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

                // Refresh button, top-left corner.
                Image(systemName: "arrow.clockwise")
                    .font(.system(size: 9, weight: .bold))
                    .foregroundStyle(store.refreshing ? Color.secondary.opacity(0.4) : Color.primary.opacity(0.75))
                    .frame(width: TreeStore.refreshRect.width, height: TreeStore.refreshRect.height)
                    .background(Circle().fill(Color.primary.opacity(0.08)))
                    .offset(x: TreeStore.refreshRect.minX, y: TreeStore.refreshRect.minY)

                ForEach(l.rows) { row in
                    TreeRowView(row: row, selected: row.id == store.selected)
                        .offset(x: row.rect.minX, y: row.rect.minY)
                }
                ForEach(Array(l.bars.enumerated()), id: \.offset) { _, bar in
                    Capsule().fill(Color.primary.opacity(0.18))
                        .frame(width: bar.width, height: bar.height)
                        .offset(x: bar.minX, y: bar.minY)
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
