// Shared desktop-widget plumbing: the borderless window on the desktop-widget layer, click / drag / keyboard
// handling, placement next to the system widgets, snapping (to the 180pt widget grid and the edges of other cards)
// while dragging, and show/hide per widget.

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

// White card like Calendar / Reminders; dark grey in Dark Mode. See-through while another app is in front:
// the blurred wallpaper then comes from the glass view behind the card (see `WidgetManager.show`).
struct CardBackground: View {
    @Environment(\.colorScheme) var scheme
    @Environment(\.cardDimmed) var dimmed
    var body: some View {
        if dimmed {
            RoundedRectangle(cornerRadius: 22, style: .continuous)
                .fill(Color.white.opacity(0.04))
                .overlay(RoundedRectangle(cornerRadius: 22, style: .continuous).strokeBorder(Color.white.opacity(0.22), lineWidth: 1))
        } else {
            scheme == .dark ? Color(white: 0.13) : Color.white
        }
    }
}

private struct CardDimmedKey: EnvironmentKey { static let defaultValue = false }
extension EnvironmentValues {
    var cardDimmed: Bool {
        get { self[CardDimmedKey.self] }
        set { self[CardDimmedKey.self] = newValue }
    }
}

/// Like the system widgets with the Automatic widget style: full colour while the desktop is in front,
/// see-through and monochrome while another app is.
@MainActor
final class DesktopFocus: ObservableObject {
    static let shared = DesktopFocus()
    @Published private(set) var dimmed = false
    private var timer: Timer?

    func start() {
        NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didActivateApplicationNotification, object: nil, queue: .main) { _ in
            MainActor.assumeIsolated { DesktopFocus.shared.update() }
        }
        // While Finder is active, opening a Finder window or clicking the wallpaper changes no app: look again.
        timer = Timer.scheduledTimer(withTimeInterval: 0.5, repeats: true) { _ in
            MainActor.assumeIsolated {
                if NSWorkspace.shared.frontmostApplication?.bundleIdentifier == "com.apple.finder" { DesktopFocus.shared.update() }
            }
        }
        update()
    }

    func update() {
        let dim: Bool
        if let front = NSWorkspace.shared.frontmostApplication {
            if front.processIdentifier == getpid() { dim = false }   // a card or our own window was clicked
            else if front.bundleIdentifier == "com.apple.finder" { dim = frontWindowOwner() == front.processIdentifier }
            else { dim = true }
        } else { dim = false }
        guard dim != dimmed else { return }
        withAnimation(.easeInOut(duration: 0.3)) { dimmed = dim }
        WidgetManager.shared.setGlass(dim)
    }

    /// The process owning the frontmost ordinary window (not the desktop, menu bar or our cards).
    private func frontWindowOwner() -> pid_t? {
        let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] ?? []
        for w in list where (w[kCGWindowLayer as String] as? Int) == 0 && (w[kCGWindowAlpha as String] as? Double ?? 1) > 0 {
            guard let b = w[kCGWindowBounds as String] as? [String: CGFloat], (b["Width"] ?? 0) > 60, (b["Height"] ?? 0) > 60 else { continue }
            return w[kCGWindowOwnerPID as String] as? pid_t
        }
        return nil
    }
}

/// Every card goes through this: white text and no colour while dimmed, like the system widgets.
struct CardChrome: View {
    @ObservedObject var focus = DesktopFocus.shared
    @Environment(\.colorScheme) var scheme
    let content: AnyView
    var body: some View {
        let card = content
            .environment(\.cardDimmed, focus.dimmed)
            .environment(\.colorScheme, focus.dimmed ? .dark : scheme)
        ZStack {
            card.saturation(focus.dimmed ? 0 : 1)
            if focus.dimmed {
                // Grey on glass reads poorly: add a copy on top to lift the greys (rings, dots) towards white.
                // Adding leaves the transparent parts transparent. The copy takes no clicks.
                card.saturation(0).blendMode(.plusLighter).opacity(0.6)
                    .allowsHitTesting(false)
                    .transition(.opacity)
            }
        }
        .compositingGroup()
    }
}

final class WidgetWindow: NSWindow {
    var kind: WidgetKind = .claude
    override var canBecomeKey: Bool { true }   // right-click menus and keyboard focus
}

// Left-drag (more than 4pt) moves the widget, with an outline showing where it will snap to. For the Recent Files widget a click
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
                    let hit = store.hit(p)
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
                dragWindow(win, from: start)
                return
            }
        }
    }

    /// Moves the card with the mouse while an outline shows where it will land; on release it slides there.
    private func dragWindow(_ win: NSWindow, from start: NSPoint) {
        let origin = win.frame.origin, k = kind
        func follow() {
            let m = NSEvent.mouseLocation
            win.setFrameOrigin(NSPoint(x: origin.x + m.x - start.x, y: origin.y + m.y - start.y))
            MainActor.assumeIsolated { WidgetManager.shared.dragMoved(k) }
        }
        follow()
        while let next = win.nextEvent(matching: [.leftMouseUp, .leftMouseDragged]) {
            follow()
            if next.type == .leftMouseUp { break }
        }
        MainActor.assumeIsolated { WidgetManager.shared.dragEnded(k) }
    }

    // MARK: Folder Tree: scrolling and renaming

    override func scrollWheel(with event: NSEvent) {
        if kind == .claude {   // the session list
            let dy = event.hasPreciseScrollingDeltas ? event.scrollingDeltaY : event.scrollingDeltaY * Store.sessionRowHeight
            MainActor.assumeIsolated { Store.shared.scrollSessions(by: dy) }
            return
        }
        if kind == .powerpoint {   // each column scrolls on its own
            guard renameField == nil else { return }
            var p = convert(event.locationInWindow, from: nil)
            if !isFlipped { p.y = bounds.height - p.y }
            let dy = event.hasPreciseScrollingDeltas ? event.scrollingDeltaY : event.scrollingDeltaY * FileStore.rowHeight
            MainActor.assumeIsolated { FileStore.shared.scrollBy(dy, at: p) }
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
            guard renameField == nil, let id = store.selected else { return }
            if !store.reveal(id) {   // scrolled out of view: bring it in, then rename once the rows have moved
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) { [weak self] in self?.beginFileRename() }
                return
            }
            guard let row = store.rowFrames[id], let file = (store.decks + store.pdfs).first(where: { $0.id == id }) else { return }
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
    private var glasses: [WidgetKind: NSVisualEffectView] = [:]

    /// A rounded-rect mask (22pt corners) that stretches to any card size.
    static let cardMask: NSImage = {
        let r: CGFloat = 22, size = NSSize(width: r * 2 + 1, height: r * 2 + 1)
        let img = NSImage(size: size, flipped: false) { rect in
            NSColor.black.setFill()
            NSBezierPath(roundedRect: rect, xRadius: r, yRadius: r).fill()
            return true
        }
        img.capInsets = NSEdgeInsets(top: r, left: r, bottom: r, right: r)
        img.resizingMode = .stretch
        return img
    }()

    func setGlass(_ on: Bool) {
        NSAnimationContext.runAnimationGroup { ctx in
            ctx.duration = 0.3
            for g in glasses.values { g.animator().alphaValue = on ? 1 : 0 }
        }
    }

    func isVisible(_ kind: WidgetKind) -> Bool {
        UserDefaults.standard.object(forKey: "show.\(kind.rawValue)") as? Bool ?? true
    }

    func setVisible(_ kind: WidgetKind, _ on: Bool) {
        UserDefaults.standard.set(on, forKey: "show.\(kind.rawValue)")
        objectWillChange.send()
        if on { show(kind) } else { windows[kind]?.orderOut(nil) }
    }

    func start() {
        DesktopFocus.shared.start()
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
        let host = WidgetHostingView(rootView: AnyView(CardChrome(content: view)))
        host.kind = kind
        let w = WidgetWindow(contentRect: NSRect(origin: .zero, size: kind.size),
                             styleMask: [.borderless], backing: .buffered, defer: false)
        w.kind = kind
        // The glass (blurred wallpaper) under the card, shown while another app is in front.
        let box = NSView(frame: NSRect(origin: .zero, size: kind.size))
        let glass = NSVisualEffectView(frame: box.bounds.insetBy(dx: 8, dy: 8))
        glass.material = .hudWindow
        glass.blendingMode = .behindWindow
        glass.state = .active
        glass.appearance = NSAppearance(named: .darkAqua)
        glass.maskImage = Self.cardMask
        glass.autoresizingMask = [.width, .height]
        glass.alphaValue = DesktopFocus.shared.dimmed ? 1 : 0
        host.frame = box.bounds
        host.autoresizingMask = [.width, .height]
        box.addSubview(glass)
        box.addSubview(host)
        glasses[kind] = glass
        w.contentView = box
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

    // MARK: Snapping

    private var ghost: NSWindow?

    /// The visible area of the screen the rect is mostly on, in CoreGraphics coordinates.
    private func visibleArea(for r: CGRect) -> CGRect {
        let mid = NSPoint(x: r.midX, y: screenHeight - r.midY)
        let s = NSScreen.screens.first { $0.frame.contains(mid) } ?? NSScreen.screens.first
        guard let v = s?.visibleFrame else { return r }
        return CGRect(x: v.minX, y: screenHeight - v.maxY, width: v.width, height: v.height)
    }

    /// Where a card at `r` should land: on the 180pt grid of the system widgets, or lined up with an edge of
    /// another card, a system widget or the screen, whichever is nearest; never overlapping anything, and on screen.
    func snapTarget(_ kind: WidgetKind, _ r: CGRect) -> CGRect {
        let sys = systemWidgets().map(\.rect)
        let others = obstacles(except: kind)
        let area = visibleArea(for: r)
        let ox = sys.map(\.minX).min() ?? 8, oy = sys.map(\.minY).min() ?? 41
        let w = r.width, h = r.height
        var xs: [CGFloat] = [area.minX, area.maxX - w], ys: [CGFloat] = [area.minY, area.maxY - h]
        for k in -12...12 { xs.append(ox + CGFloat(k) * cell); ys.append(oy + CGFloat(k) * cell) }
        for o in others {   // beside it (windows include the 8pt inset, so cards end up 16pt apart) or edge-aligned
            xs += [o.minX, o.maxX, o.minX - w, o.maxX - w]
            ys += [o.minY, o.maxY, o.minY - h, o.maxY - h]
        }
        // Closest coordinates first; then the nearest rect that is on screen and free.
        let cx = xs.filter { $0 >= area.minX - 1 && $0 + w <= area.maxX + 1 }.sorted { abs($0 - r.minX) < abs($1 - r.minX) }
        let cy = ys.filter { $0 >= area.minY - 1 && $0 + h <= area.maxY + 1 }.sorted { abs($0 - r.minY) < abs($1 - r.minY) }
        var best: CGRect?, bestD = CGFloat.infinity
        for x in cx.prefix(24) {
            for y in cy.prefix(24) {
                let d = hypot(x - r.minX, y - r.minY)
                guard d < bestD else { continue }
                let c = CGRect(x: x, y: y, width: w, height: h)
                if others.contains(where: { $0.insetBy(dx: 10, dy: 10).intersects(c) }) { continue }
                best = c; bestD = d
            }
        }
        return best ?? r
    }

    func dragMoved(_ kind: WidgetKind) {
        guard let w = windows[kind] else { return }
        let t = snapTarget(kind, cgRect(w))
        let frame = NSRect(x: t.minX, y: screenHeight - t.maxY, width: t.width, height: t.height)
        let g = ghost ?? makeGhost()
        g.setFrame(frame, display: true)
        if !g.isVisible { g.order(.below, relativeTo: w.windowNumber) }
    }

    func dragEnded(_ kind: WidgetKind) {
        ghost?.orderOut(nil)
        guard let w = windows[kind] else { return }
        let t = snapTarget(kind, cgRect(w))
        let frame = NSRect(x: t.minX, y: screenHeight - t.maxY, width: t.width, height: t.height)
        if frame != w.frame { w.setFrame(frame, display: true, animate: true) }
    }

    /// The landing outline: a translucent rounded card, the same size as the dragged one.
    private func makeGhost() -> NSWindow {
        let g = NSWindow(contentRect: .zero, styleMask: [.borderless], backing: .buffered, defer: false)
        g.isOpaque = false
        g.backgroundColor = .clear
        g.hasShadow = false
        g.ignoresMouseEvents = true
        g.isReleasedWhenClosed = false
        g.level = NSWindow.Level(rawValue: Int(CGWindowLevelForKey(.desktopIconWindow)) + 1)
        g.collectionBehavior = [.canJoinAllSpaces, .ignoresCycle]
        g.contentView = NSHostingView(rootView:
            RoundedRectangle(cornerRadius: 22, style: .continuous)
                .fill(Color.primary.opacity(0.10))
                .overlay(RoundedRectangle(cornerRadius: 22, style: .continuous)
                    .strokeBorder(Color.primary.opacity(0.35), style: StrokeStyle(lineWidth: 1.5, dash: [6, 4])))
                .padding(8))
        ghost = g
        return g
    }

    /// At launch: a restored position can be a few points off, so settle it the same way as after a drag.
    func scheduleSnap(_ kind: WidgetKind) {
        snapWork[kind]?.cancel()
        let work = DispatchWorkItem { [weak self] in
            MainActor.assumeIsolated {
                guard let self, let w = self.windows[kind] else { return }
                if NSEvent.pressedMouseButtons != 0 { self.scheduleSnap(kind); return }   // still dragging
                let r = self.cgRect(w), t = self.snapTarget(kind, r)
                if abs(t.minX - r.minX) > 0.5 || abs(t.minY - r.minY) > 0.5 { self.setTopLeft(kind, t.minX, t.minY) }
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
