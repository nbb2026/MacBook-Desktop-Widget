// MacBook Desktop Widget — desktop widgets for macOS that sit alongside the system widgets:
//   • Claude: plan usage limits (5-hour, weekly) and Claude Code session status   (Claude.swift)
//   • Recent Files: recently opened PowerPoint files and PDFs, double-click to open  (RecentFiles.swift)
//   • Genshin: status of the daily BetterGI run on a Windows PC (over ssh) and the Primogem count  (Genshin.swift)
//   • Folder Tree: a folder drawn as a left-to-right tree you can expand by clicking  (FolderTree.swift)
//   • Simulation: progress of a batch of Monte-Carlo runs on a Windows PC, read over ssh  (Simulation.swift)
//   • Footprints: the places you have been on a world map; click to open the full map  (Footprints.swift)
// Shared window / placement / snapping code is in Widgets.swift.

import SwiftUI
import AppKit

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    func applicationDidFinishLaunching(_ note: Notification) {
        WidgetManager.shared.start()
        // `open "MacBook Desktop Widget.app" --args --footprints` opens the Footprints map at launch.
        if CommandLine.arguments.contains("--footprints") { FootStore.shared.openWindow() }
    }

    // Re-opening the app (Finder, Spotlight, `open`) shows the widgets again, including hidden ones.
    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        let m = WidgetManager.shared
        if WidgetKind.allCases.allSatisfy({ !m.isVisible($0) }) { m.showAll() }
        else { for kind in WidgetKind.allCases where m.isVisible(kind) { m.show(kind) } }
        return true
    }
}

@main
struct MacBookDesktopWidgetApp: App {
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
