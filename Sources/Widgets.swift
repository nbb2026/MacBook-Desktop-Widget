// Shared desktop-widget plumbing: the borderless window on the desktop-widget layer, click / drag / keyboard
// handling, placement next to the system widgets, snapping to the 180pt widget grid, and show/hide per widget.

import SwiftUI
import AppKit

enum WidgetKind: String, CaseIterable, Identifiable {
    case claude, powerpoint, genshin, tree, sim, foot   // `powerpoint` is the Recent Files widget (name kept so saved settings carry over)
    var id: String { rawValue }
    var title: String {
        switch self {
        case .claude: return "Claude usage"
        case .powerpoint: return "Recent Files"
        case .genshin: return "Genshin"
        case .tree: return "Folder Tree"
        case .sim: return "Simulation"
        case .foot: return "Footprints"
        }
    }
    // Window size = card + 8pt inset on each side, like the system widgets' grid cells.
    var size: NSSize {
        switch self {
        case .powerpoint: return NSSize(width: 360, height: 360)
        case .genshin, .sim: return NSSize(width: 360, height: 180)
        case .tree: return NSSize(width: 360, height: 360)
        case .foot: return NSSize(width: 180, height: 180)
        default: return NSSize(width: 540, height: 180)
        }
    }
}

// White card like Calendar / Reminders; dark grey in Dark Mode.
struct CardBackground: View {
    @Environment(\.colorScheme) var scheme
    var body: some View { scheme == .dark ? Color(white: 0.13) : Color.white }
}

final class WidgetWindow: NSWindow {
    var kind: WidgetKind = .claude
    override var canBecomeKey: Bool { true }   // right-click menus and keyboard focus
}

// Left-drag (more than 4pt) moves the widget, then it snaps to the grid. For the Recent Files widget a click
// selects a row, a double-click opens it, a click on the selected row or Return renames it (Return twice opens),
// and the arrow keys / Esc work once it has been clicked.
// The Folder Tree widget also takes the scroll wheel, and Return to rename the selected item.
// Right-click goes to SwiftUI for the context menus.
final class WidgetHostingView: NSHostingView<AnyView>, NSTextFieldDelegate {
    var kind: WidgetKind = .claude
    private var renameField: NSTextField?      // Folder Tree and Recent Files: the inline rename box
    private var renameOriginal = ""
    private var renameStarted = Date.distantPast
    private var renameCommit: ((String) -> Bool)?   // false = the name was refused
    private var renameOpen: (() -> Void)?           // a second Return straight after the first opens the item
    private var pendingRename: DispatchWorkItem?    // Recent Files: a click on the selected row, unless it becomes a double-click

    override var mouseDownCanMoveWindow: Bool { true }
    override var acceptsFirstResponder: Bool { kind == .powerpoint || kind == .tree || kind == .claude }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override func mouseDown(with event: NSEvent) {
        guard let win = window else { return }
        pendingRename?.cancel()
        endRename(commit: true)
        if kind == .powerpoint || kind == .tree || kind == .claude {
            NSApp.activate(ignoringOtherApps: true)
            win.makeKey()
            win.makeFirstResponder(self)
        }
        let start = NSEvent.mouseLocation
        while let next = win.nextEvent(matching: [.leftMouseUp, .leftMouseDragged]) {
            if next.type == .leftMouseUp {
                var p = convert(event.locationInWindow, from: nil)
                if !isFlipped { p.y = bounds.height - p.y }
                if kind == .genshin {   // the update button, Run now and Schedule
                    MainActor.assumeIsolated {
                        let store = GenshinStore.shared
                        var ids = ["refresh", "run", "schedule"]
                        if store.status.updateAvailable && store.status.canUpdate { ids.append("update") }
                        let hit = ids.first { store.frames[$0]?.insetBy(dx: -4, dy: -4).contains(p) == true }
                        switch hit {
                        case "refresh": store.refresh()
                        // after this mouse-tracking loop ends, so the dialog gets the next clicks
                        case "run": DispatchQueue.main.async { MainActor.assumeIsolated { store.confirmRunNow() } }
                        case "schedule": DispatchQueue.main.async { MainActor.assumeIsolated { store.showSchedule() } }
                        case "update": DispatchQueue.main.async { MainActor.assumeIsolated { store.confirmUpdate() } }
                        default: break
                        }
                    }
                    return
                }
                if kind == .sim {   // the only clickable thing is the update button
                    let sim = kind == .sim
                    MainActor.assumeIsolated {
                        let frame = sim ? SimStore.shared.frames["refresh"] : GenshinStore.shared.frames["refresh"]
                        guard frame?.insetBy(dx: -5, dy: -5).contains(p) == true else { return }
                        if sim { SimStore.shared.refresh() } else { GenshinStore.shared.refresh() }
                    }
                    return
                }
                if kind == .foot {   // a click anywhere on the card opens the Footprints window
                    MainActor.assumeIsolated { FootStore.shared.openWindow() }
                    return
                }
                if kind == .tree {   // card coordinates: the card is inset 8pt in the window
                    let q = CGPoint(x: p.x - 8, y: p.y - 8), clicks = event.clickCount
                    MainActor.assumeIsolated { TreeStore.shared.click(at: q, count: clicks) }
                    return
                }
                if kind == .claude {   // "Sign in" (shown when the CLI is signed out), or a row of the session list
                    let clicks = event.clickCount
                    MainActor.assumeIsolated {
                        let store = Store.shared
                        if store.needsLogin, store.frames["signin"]?.insetBy(dx: -3, dy: -3).contains(p) == true { store.signIn() }
                        else { store.clickSession(at: p, count: clicks) }
                    }
                    return
                }
                let clicks = event.clickCount
                MainActor.assumeIsolated {
                    let store = FileStore.shared
                    let hit = store.rowFrames.first(where: { $0.value.contains(p) })?.key
                    let was = store.selected
                    store.selected = hit
                    guard let hit else { return }
                    if clicks >= 2 { store.open(hit); return }
                    guard hit == was else { return }
                    // A click on the row that is already selected renames it, as in Finder, unless a second
                    // click follows in time to make it a double-click.
                    let work = DispatchWorkItem { [weak self] in
                        MainActor.assumeIsolated { if FileStore.shared.selected == hit { self?.beginFileRename() } }
                    }
                    pendingRename = work
                    DispatchQueue.main.asyncAfter(deadline: .now() + NSEvent.doubleClickInterval, execute: work)
                }
                return
            }
            let now = NSEvent.mouseLocation
            if hypot(now.x - start.x, now.y - start.y) > 4 {
                win.performDrag(with: event)
                let k = kind
                MainActor.assumeIsolated { WidgetManager.shared.scheduleSnap(k) }
                return
            }
        }
    }

    // MARK: Folder Tree: scrolling and renaming

    override func scrollWheel(with event: NSEvent) {
        if kind == .claude {   // the session list
            let dy = event.hasPreciseScrollingDeltas ? event.scrollingDeltaY : event.scrollingDeltaY * Store.sessionRowHeight
            MainActor.assumeIsolated { Store.shared.scrollSessions(by: dy) }
            return
        }
        guard kind == .tree, renameField == nil else { super.scrollWheel(with: event); return }
        var p = convert(event.locationInWindow, from: nil)
        if !isFlipped { p.y = bounds.height - p.y }
        let dy = event.hasPreciseScrollingDeltas ? event.scrollingDeltaY : event.scrollingDeltaY * TreeStore.rowHeight
        MainActor.assumeIsolated { TreeStore.shared.scrollBy(dy, at: CGPoint(x: p.x - 8, y: p.y - 8)) }
    }

    /// Folder Tree: a text field over the selected row, with the name (minus its extension) selected, as Finder does.
    private func beginRename() {
        MainActor.assumeIsolated {
            guard renameField == nil, let row = TreeStore.shared.selectedRow() else { return }
            let h: CGFloat = 20
            let frame = NSRect(x: 8 + row.rect.minX + 21, y: 8 + row.rect.midY - h / 2, width: row.rect.width - 22, height: h)
            let name = row.item.name as NSString
            let stem = row.item.isFolder ? name.length : (name.deletingPathExtension as NSString).length
            showRenameField(frame: frame, text: row.item.name, select: stem > 0 ? stem : name.length, size: 11,
                            commit: { text in MainActor.assumeIsolated { TreeStore.shared.rename(row, to: text) } },
                            open: { NSWorkspace.shared.open(row.item.url) })
        }
    }

    /// Recent Files: a text field over the name of the selected file. The name is shown without its extension,
    /// and the extension is kept.
    private func beginFileRename() {
        MainActor.assumeIsolated {
            let store = FileStore.shared
            guard renameField == nil, let id = store.selected, let row = store.rowFrames[id],
                  let file = (store.decks + store.pdfs).first(where: { $0.id == id }) else { return }
            let frame = NSRect(x: row.minX + 31, y: row.minY + 1, width: row.width - 31 - 4, height: 20)
            showRenameField(frame: frame, text: file.name, select: (file.name as NSString).length, size: 12,
                            commit: { text in MainActor.assumeIsolated { FileStore.shared.rename(id, to: text) } },
                            open: { MainActor.assumeIsolated { FileStore.shared.open(FileStore.shared.selected ?? id) } })
        }
    }

    /// `frame` is in this view's coordinates with the origin at the top left.
    private func showRenameField(frame topLeft: NSRect, text: String, select: Int, size: CGFloat,
                                 commit: @escaping (String) -> Bool, open: @escaping () -> Void) {
        var frame = topLeft
        if !isFlipped { frame.origin.y = bounds.height - frame.maxY }
        let field = NSTextField(frame: frame)
        field.stringValue = text
        field.font = .systemFont(ofSize: size)
        field.isBezeled = true
        field.bezelStyle = .squareBezel
        field.focusRingType = .exterior
        field.cell?.isScrollable = true
        field.cell?.wraps = false
        field.delegate = self
        addSubview(field)
        renameField = field
        renameOriginal = text
        renameStarted = Date()
        renameCommit = commit
        renameOpen = open
        window?.makeFirstResponder(field)
        field.currentEditor()?.selectedRange = NSRange(location: 0, length: select)
    }

    private func endRename(commit: Bool) {
        guard let field = renameField else { return }
        let save = renameCommit
        renameField = nil      // first, so the end-of-editing callback below does nothing
        renameCommit = nil
        renameOpen = nil
        let text = field.stringValue
        field.delegate = nil
        field.removeFromSuperview()
        window?.makeFirstResponder(self)
        if commit, save?(text) == false { NSSound.beep() }
    }

    func control(_ control: NSControl, textView: NSTextView, doCommandBy selector: Selector) -> Bool {
        if selector == #selector(NSResponder.insertNewline(_:)) {
            // Return twice in a row (the name untouched): open the item instead of renaming it.
            if let field = renameField, field.stringValue == renameOriginal, let open = renameOpen,
               Date().timeIntervalSince(renameStarted) < 0.6 {
                endRename(commit: false)
                open()
            } else { endRename(commit: true) }
            return true
        }
        if selector == #selector(NSResponder.cancelOperation(_:)) { endRename(commit: false); return true }
        return false
    }

    func controlTextDidEndEditing(_ obj: Notification) { endRename(commit: true) }   // clicked elsewhere, Tab

    // ⌥⌘C copies the selected item's path (the folder shown, if nothing is selected), as in Finder.
    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        let mods = event.modifierFlags.intersection([.command, .option, .control, .shift])
        if kind == .tree, renameField == nil, window?.isKeyWindow == true, event.type == .keyDown,
           event.keyCode == 8, mods == [.command, .option] {
            MainActor.assumeIsolated { TreeStore.shared.copyPath() }
            return true
        }
        if kind == .powerpoint, renameField == nil, window?.isKeyWindow == true, event.type == .keyDown,
           event.keyCode == 8, mods == [.command, .option] {
            MainActor.assumeIsolated { FileStore.shared.copyPath() }
            return true
        }
        return super.performKeyEquivalent(with: event)
    }

    override func keyDown(with event: NSEvent) {
        pendingRename?.cancel()
        if kind == .tree {
            switch event.keyCode {
            case 36, 76: beginRename()                                              // return, enter
            case 125: MainActor.assumeIsolated { TreeStore.shared.moveSelection(.down) }
            case 126: MainActor.assumeIsolated { TreeStore.shared.moveSelection(.up) }
            case 123: MainActor.assumeIsolated { TreeStore.shared.moveSelection(.left) }
            case 124: MainActor.assumeIsolated { TreeStore.shared.moveSelection(.right) }
            case 53: MainActor.assumeIsolated { TreeStore.shared.selected = nil }   // esc
            default: super.keyDown(with: event)
            }
            return
        }
        if kind == .claude {
            switch event.keyCode {
            case 125: MainActor.assumeIsolated { Store.shared.moveSessionSelection(down: true) }
            case 126: MainActor.assumeIsolated { Store.shared.moveSessionSelection(down: false) }
            case 36, 76: MainActor.assumeIsolated { Store.shared.openSelectedSession() }   // return, enter
            case 53: MainActor.assumeIsolated { Store.shared.selectedSession = nil }       // esc
            default: super.keyDown(with: event)
            }
            return
        }
        guard kind == .powerpoint else { super.keyDown(with: event); return }
        let handled: Bool = MainActor.assumeIsolated {
            let store = FileStore.shared
            switch event.keyCode {
            case 125: store.moveSelection(.down); return true
            case 126: store.moveSelection(.up); return true
            case 123: store.moveSelection(.left); return true
            case 124: store.moveSelection(.right); return true
            case 36, 76:   // return, enter: rename (a second Return straight after opens)
                DispatchQueue.main.async { [weak self] in self?.beginFileRename() }; return true
            case 53:   // esc
                store.selected = nil; return true
            default: return false
            }
        }
        if !handled { super.keyDown(with: event) }
    }
}

@MainActor
final class WidgetManager: ObservableObject {
    static let shared = WidgetManager()
    let cell: CGFloat = 180
    private(set) var windows: [WidgetKind: WidgetWindow] = [:]
    private var snapWork: [WidgetKind: DispatchWorkItem] = [:]

    func isVisible(_ kind: WidgetKind) -> Bool {
        UserDefaults.standard.object(forKey: "show.\(kind.rawValue)") as? Bool ?? true
    }

    func setVisible(_ kind: WidgetKind, _ on: Bool) {
        UserDefaults.standard.set(on, forKey: "show.\(kind.rawValue)")
        objectWillChange.send()
        if on { show(kind) } else { windows[kind]?.orderOut(nil) }
    }

    func start() {
        for kind in WidgetKind.allCases where isVisible(kind) { show(kind) }   // Claude first: PowerPoint goes under it
    }

    func showAll() { for kind in WidgetKind.allCases { setVisible(kind, true) } }

    func show(_ kind: WidgetKind) {
        if let w = windows[kind] { w.orderFront(nil); return }
        let view: AnyView
        switch kind {
        case .claude: view = AnyView(ClaudeWidgetView(store: Store.shared))
        case .powerpoint: view = AnyView(RecentFilesWidgetView(store: FileStore.shared))
        case .genshin: view = AnyView(GenshinWidgetView(store: GenshinStore.shared))
        case .tree: view = AnyView(FolderTreeWidgetView(store: TreeStore.shared))
        case .sim: view = AnyView(SimulationWidgetView(store: SimStore.shared))
        case .foot: view = AnyView(FootprintsWidgetView(store: FootStore.shared))
        }
        let host = WidgetHostingView(rootView: view)
        host.kind = kind
        let w = WidgetWindow(contentRect: NSRect(origin: .zero, size: kind.size),
                             styleMask: [.borderless], backing: .buffered, defer: false)
        w.kind = kind
        w.contentView = host
        w.isOpaque = false
        w.backgroundColor = .clear
        w.hasShadow = false
        // Same layer as the system desktop widgets: above wallpaper and icons, below app windows, on every Space.
        // Not `.stationary`: a stationary window stays on screen in Mission Control, where the system widgets hide.
        w.level = NSWindow.Level(rawValue: Int(CGWindowLevelForKey(.desktopIconWindow)) + 1)
        w.collectionBehavior = [.canJoinAllSpaces, .ignoresCycle]
        windows[kind] = w
        let name = "Widget.\(kind.rawValue)"
        let restored = w.setFrameUsingName(name)
        w.setFrameAutosaveName(name)
        w.setContentSize(kind.size)
        if !restored || overlapsOther(kind) { placeDefault(kind) }
        w.orderFront(nil)
        scheduleSnap(kind)   // a restored position can be a few points off the grid
    }

    // MARK: Geometry (CoreGraphics coordinates: top-left origin of the main screen)

    private var screenHeight: CGFloat { NSScreen.screens.first?.frame.height ?? 0 }

    func cgRect(_ w: NSWindow) -> CGRect {
        CGRect(x: w.frame.minX, y: screenHeight - w.frame.maxY, width: w.frame.width, height: w.frame.height)
    }

    /// The system desktop widgets. `.optionAll`: they count as off-screen while app windows cover the desktop.
    func systemWidgets() -> [(name: String, rect: CGRect)] {
        let list = CGWindowListCopyWindowInfo([.optionAll], kCGNullWindowID) as? [[String: Any]] ?? []
        return list.compactMap { w in
            guard let owner = w[kCGWindowOwnerName as String] as? String, owner.hasPrefix("Notification Cent"),
                  (w[kCGWindowLayer as String] as? Int ?? 0) < 0,
                  let b = w[kCGWindowBounds as String] as? [String: CGFloat], (b["Width"] ?? 0) >= 100,
                  (b["X"] ?? 0) >= 0 else { return nil }   // negative x: the drag placeholder, not a widget
            return ((w[kCGWindowName as String] as? String) ?? "",
                    CGRect(x: b["X"] ?? 0, y: b["Y"] ?? 0, width: b["Width"] ?? 0, height: b["Height"] ?? 0))
        }
    }

    /// Everything a widget must not overlap: system widgets and our other visible widgets.
    func obstacles(except kind: WidgetKind) -> [CGRect] {
        systemWidgets().map(\.rect) + windows.filter { $0.key != kind && $0.value.isVisible }.map { cgRect($0.value) }
    }

    func overlapsOther(_ kind: WidgetKind) -> Bool {
        guard let w = windows[kind] else { return false }
        let mine = cgRect(w).insetBy(dx: 10, dy: 10)
        return obstacles(except: kind).contains { $0.intersects(mine) }
    }

    func setTopLeft(_ kind: WidgetKind, _ x: CGFloat, _ y: CGFloat) {
        guard let w = windows[kind] else { return }
        w.setFrame(NSRect(x: x, y: screenHeight - y - kind.size.height, width: kind.size.width, height: kind.size.height),
                   display: true)
    }

    /// Claude: under the Weather widget. Recent Files: under Claude. Genshin: under Claude, right side.
    /// Otherwise the first free grid slot.
    func placeDefault(_ kind: WidgetKind) {
        let sys = systemWidgets()
        let others = obstacles(except: kind)
        func free(_ r: CGRect) -> Bool {
            let bottom = screenHeight - (NSScreen.screens.first?.visibleFrame.minY ?? 0)
            return r.maxY <= bottom && !others.contains { $0.insetBy(dx: 10, dy: 10).intersects(r) }
        }
        // Genshin (two cells wide): the right two-thirds under the Claude card, beside a one-cell widget.
        if kind == .genshin, let c = windows[.claude], c.isVisible {
            let a = cgRect(c)
            let r = CGRect(x: a.minX + cell, y: a.maxY, width: kind.size.width, height: kind.size.height)
            if free(r) { setTopLeft(kind, r.minX, r.minY); return }
        }
        var anchor: CGRect?
        if anchor == nil, kind != .claude, let c = windows[.claude], c.isVisible { anchor = cgRect(c) }
        if anchor == nil { anchor = sys.first(where: { $0.name.localizedCaseInsensitiveContains("weather") })?.rect }
        if let a = anchor {
            let r = CGRect(x: a.minX, y: a.maxY, width: kind.size.width, height: kind.size.height)
            if free(r) { setTopLeft(kind, r.minX, r.minY); return }
        }
        let ox = sys.map(\.rect.minX).min() ?? 8, oy = sys.map(\.rect.minY).min() ?? 41
        let width = NSScreen.screens.first?.frame.width ?? 1440
        for row in 0..<8 {
            for col in 0..<12 {
                let r = CGRect(x: ox + CGFloat(col) * cell, y: oy + CGFloat(row) * cell,
                               width: kind.size.width, height: kind.size.height)
                // Leave the right edge clear for desktop icons, unless the card is too wide to fit otherwise.
                let margin: CGFloat = kind.size.width > 540 ? 8 : 150
                if r.maxX <= width - margin, free(r) { setTopLeft(kind, r.minX, r.minY); return }
            }
        }
        setTopLeft(kind, ox, oy)
    }

    /// After a drag, snap onto the same 180pt grid the system widgets use.
    func scheduleSnap(_ kind: WidgetKind) {
        snapWork[kind]?.cancel()
        let work = DispatchWorkItem { [weak self] in
            MainActor.assumeIsolated {
                guard let self, let w = self.windows[kind] else { return }
                if NSEvent.pressedMouseButtons != 0 { self.scheduleSnap(kind); return }   // still dragging
                let sys = self.systemWidgets()
                let ox = sys.map(\.rect.minX).min() ?? 8, oy = sys.map(\.rect.minY).min() ?? 41
                let r = self.cgRect(w)
                var sx = ox + ((r.minX - ox) / self.cell).rounded() * self.cell
                var sy = oy + ((r.minY - oy) / self.cell).rounded() * self.cell
                // macOS sometimes keeps its own widgets a few points off the grid: line up with a
                // system widget in the same row or column rather than sit a few points out of step.
                for o in sys.map(\.rect) {
                    if abs(o.minY - sy) <= 8, o.maxX <= sx + 8 || o.minX >= sx + r.width - 8 { sy = o.minY }
                    if abs(o.minX - sx) <= 8, o.maxY <= sy + 8 || o.minY >= sy + r.height - 8 { sx = o.minX }
                }
                if abs(sx - r.minX) > 0.5 || abs(sy - r.minY) > 0.5 { self.setTopLeft(kind, sx, sy) }
            }
        }
        snapWork[kind] = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.4, execute: work)
    }
}

/// Show/hide toggles, used in the menu bar panel.
struct WidgetToggles: View {
    @ObservedObject var manager = WidgetManager.shared
    var body: some View {
        ForEach(WidgetKind.allCases) { kind in
            Toggle(kind.title, isOn: Binding(get: { manager.isVisible(kind) },
                                             set: { manager.setVisible(kind, $0) }))
        }
    }
}

/// A pill-shaped button for a card. The hosting view handles left clicks itself (so a card can be dragged),
/// so the button only reports its frame under `id` through RowFramesKey; the click is hit-tested there.
/// Small round "update now" button for a card header. Reports its frame under `id` like CardButton;
/// shows "Updating…" beside it while a fetch is running.
struct RefreshChip: View {
    var id = "refresh"
    var showsLabel = true      // the Genshin header has no room for "Updating…" next to its buttons
    let busy: Bool

    var body: some View {
        HStack(spacing: 5) {
            Image(systemName: "arrow.clockwise")
                .font(.system(size: 10, weight: .bold))
                .foregroundStyle(busy ? Color.secondary.opacity(0.5) : Color.primary.opacity(0.75))
                .frame(width: 20, height: 20)
                .background(Circle().fill(Color.primary.opacity(0.08)))
                .background(GeometryReader { g in
                    Color.clear.preference(key: RowFramesKey.self, value: [id: g.frame(in: .global)])
                })
            if busy && showsLabel { Text("Updating…").font(.system(size: 9, weight: .semibold)).foregroundStyle(.secondary).lineLimit(1) }
        }
    }
}

struct CardButton: View {
    let id: String
    let title: String
    let symbol: String
    var prominent = false

    var body: some View {
        HStack(spacing: 4) {
            Image(systemName: symbol)
            Text(title)
        }
        .font(.system(size: 11, weight: .semibold))
        .foregroundStyle(prominent ? Color.white : Color.primary)
        .padding(.horizontal, 10).padding(.vertical, 6)
        .background(Capsule().fill(prominent ? Color.accentColor : Color.primary.opacity(0.08)))
        .contentShape(Capsule())
        .background(GeometryReader { g in
            Color.clear.preference(key: RowFramesKey.self, value: [id: g.frame(in: .global)])
        })
    }
}

extension String: @retroactive Error {}
