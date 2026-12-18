# MacBook Desktop Widget

Desktop widgets for macOS that sit right alongside the system widgets (Clock, Weather, Calendar…), with the same card style, grid and layer:

| Widget | What it shows |
|---|---|
| **Claude** | The Mac's memory (RAM) in use, and your Claude plan usage (5-hour session limit, weekly limit, and per-model weekly limits such as Fable) as rings with time until reset, and every running Claude Code session with a pulsing dot while it is working. The session list scrolls; click a session to select it, double-click (or Return) to open it in the Claude desktop app, and use the up / down arrow keys to move the selection |
| **Recent Files** | Your 20 most recently opened PowerPoint files (left) and PDFs (right) with folder and time, 7 in view and the rest a scroll away; double-click (or Return twice) to open one, Return to rename it in place |
| **Genshin** | Status of the daily BetterGI run on a Windows PC (read over ssh), resin left, next run, and the Primogem count |
| **Folder Tree** | Any folder as a left-to-right tree: its contents on the left, and each folder you click branches out into its subfolders and files on the right |
| **Simulation** | Progress of simulation jobs on a Windows PC, read over ssh: runs finished of the Python Monte-Carlo batch and of the mumax3 job, CPU and GPU load and temperature, and when the jobs should finish |
| **Footprints** | The places you have been, shaded in blue on a world map, with the number of countries, provinces / states and cities; click it for a full map you can pan and zoom, your cities grouped by country and province, and a search box to add more |

- Cards live on the desktop-widget layer: above the wallpaper, below app windows, on every Space.
- Drag a card anywhere: an outline shows where it will snap to (the macOS widget grid, or lined up with the edge of another card, a system widget or the screen, never overlapping), and it slides into place when you let go; positions are remembered.
- Like the system widgets, cards are full colour while the desktop is in front and turn into see-through, monochrome glass while another app is.
- Rings turn orange at 70% and red at 90%.
- A menu bar item (`✳︎ 12%`) gives a detailed Claude panel and show/hide switches for each widget.

> Unofficial community tool. Not affiliated with or endorsed by Anthropic, Apple or Microsoft.

## Download

1. Download **MacBookDesktopWidget.zip** from the [latest release](https://github.com/nbb2026/MacBook-Desktop-Widget/releases/latest) and unzip it.
2. Move **MacBook Desktop Widget.app** to your Applications folder.
3. Open it. The app is not notarized by Apple, so the first time macOS blocks it:
   - open **System Settings → Privacy & Security**, scroll down and click **Open Anyway**, or
   - run once in Terminal: `xattr -dr com.apple.quarantine "/Applications/MacBook Desktop Widget.app"`
4. Allow access to your **Desktop, Documents and Downloads** folders when asked; the Recent Files widget needs it to see your files.

Universal app (Apple Silicon and Intel), macOS 14 Sonoma or later.

To start it at login: **System Settings → General → Login Items → +** and pick MacBook Desktop Widget.

## Using it

- **Move**: drag a card; it snaps to the widget grid or to the edges of other cards.
- **Claude**: if the Claude Code CLI gets signed out, the card shows a **Sign in** button. It runs `claude auth login`, which opens the sign-in page in your browser; approve there and the card reloads.
- **Recent Files**: scroll a column to see older files. Click to select, double-click to open. Return, or a click on the file that is already selected, renames it in place (the extension is kept; Esc cancels); Return twice in a row opens it. After a click, ↑/↓ move the selection, ←/→ switch between the PowerPoint and PDF columns, Esc clears. ⌥⌘C copies the selected file's path. Right-click a row for Open / Show in Finder / Copy path.
- **Folder Tree**: right-click → **Choose folder…** to pick the folder. Click a folder to branch it out (click again to fold it), double-click anything to open it. Long columns scroll. Click an item and press Return to rename it in place, as in Finder (Esc cancels). ⌥⌘C copies the selected item's path. The arrow keys move the selection: ↑/↓ within a column, → into a folder, ← back out. Deeper than two levels, the tree slides right and a back button appears in the corner.
- **Simulation**: tell it the project folder on the PC with `defaults write io.github.nbb2026.macbookdesktopwidget sim.root 'D:/my project'` (forward slashes; it uses the same ssh host as the Genshin card; `sim.host` overrides it). The folder layout it reads is described at the top of `Sources/Simulation.swift`. The GPU temperature comes from `nvidia-smi`. For the CPU temperature, run [LibreHardwareMonitor](https://github.com/LibreHardwareMonitor/LibreHardwareMonitor) on the PC with its web server on (port 8085); the card reads it on the PC itself, so block that port in the Windows firewall to keep it off the network.
- **Genshin and Simulation**: the round ↻ button beside the title fetches the status from the PC now. The Folder Tree card has one in its top-left corner that re-reads the folders.
- **Footprints**: click the card to open the map. Type a city in **Add a city…** and press Return, then click the result to light it up; right-click a city in the list to remove it. The list stays on your Mac, in `~/Library/Application Support/MacBook Desktop Widget/footprints.json`. Border lines (countries, and China's provinces and cities) need a boundary file: download the free data listed at the top of `tools/footprints_boundaries.py` and run it once. Without it the map shows Apple's own borders only. The map's lines step aside when you zoom in far enough for Apple Maps to draw its own. **Dots / Areas** above the search box switches the map between dots and filling in the whole city of every place you have been (China's cities; elsewhere the district, county or city-state, from optional geoBoundaries files); the city you tap in the list is drawn darker.
- **Right-click a card**: refresh, move back to its default spot, hide the widget, quit.
- **Show a hidden widget**: menu bar item → widgets button, or simply open the app again.
- Like system widgets, the cards are behind app windows; click the wallpaper to show the desktop.

## Claude widget: requirements and how it works

Usage numbers need the **Claude Code command-line tool, logged in with your Claude subscription** (Pro or Max):

```bash
curl -fsSL https://claude.ai/install.sh | bash
claude          # then type /login and sign in
```

The Claude desktop app keeps its login to itself, so the CLI login is needed even if you mostly use the desktop app. Without it the session list still works and the card says what is missing.

| What | Where it comes from |
|---|---|
| Sessions | `~/.claude/sessions/*.json`, written by Claude Code; only sessions whose process is alive are shown |
| Usage | `https://api.anthropic.com/api/oauth/usage`, the same source as Claude Code's `/usage`, refreshed every 2 minutes |
| Login | Claude Code's own login in your login Keychain (`Claude Code-credentials` → `claudeAiOauth.accessToken`), read fresh on each refresh and never stored |

**Privacy:** the token is only ever sent to `api.anthropic.com`. Nothing else is read from that Keychain item (it can also hold MCP connector tokens, which are ignored). No analytics.

**Login renewal:** access tokens expire after a few hours. The app then asks the official `claude` CLI to renew its own login (first `claude auth status`, then if needed a one-word Haiku request via `claude -p`), at most once every 30 minutes. The app never handles the refresh token itself.

The usage endpoint is not a documented public API and may change.

## Genshin widget: how it works

- Shows the daily [BetterGI](https://github.com/babalae/better-genshin-impact) one-dragon run on a Windows PC: done / running / skipped / not run yet, how long it took, domain runs and resin left, and the next scheduled run.
- Every 5 minutes (every 30 s during a run) the app runs one read-only PowerShell query on the PC over `ssh`. The host alias defaults to `winpc`; change it with `defaults write io.github.nbb2026.macbookdesktopwidget genshin.host <alias>`. It expects BetterGI's logs in `E:\BetterGI\log`, a scheduler log at `%USERPROFILE%\BetterGI-Schedule\schedule.log` and a scheduled task named "BetterGI Daily OneDragon". The scheduler script that writes that log is in [AI4game](https://github.com/nbb2026/AI4game/tree/main/1-Game/1-Genshin).
- Primogems appear once something writes a line `PRIMOGEMS=<number>` into BetterGI's log; until then the card shows "—".
- No game icons are included. BetterGI is a separate project by [babalae](https://github.com/babalae/better-genshin-impact) and its contributors; this app only reads its log and is not affiliated with it or with HoYoverse.

## Recent Files widget: how it works

It asks Spotlight (`mdfind`) for presentations and PDFs by their "last opened" date (`kMDItemLastUsedDate`) every 20 seconds, so it matches what you open from Finder, PowerPoint or Preview. Files inside other apps' private containers (for example attachments saved inside a chat app) are not indexed by Spotlight and do not appear. Nothing leaves your Mac.

## Troubleshooting

Details are written to `~/Library/Logs/MacBookDesktopWidget.log` (status codes and messages only, never tokens).

- *Recent Files is empty*: allow the folder access in **System Settings → Privacy & Security → Files and Folders**.
- *"No Claude login in Keychain"*: install the Claude Code CLI and run `/login` (see above).

## Build from source

Only the Xcode Command Line Tools are needed (`xcode-select --install`):

```bash
git clone https://github.com/nbb2026/MacBook-Desktop-Widget.git
cd MacBook-Desktop-Widget
./build.sh          # builds and installs to ~/Applications
./build.sh --zip    # builds build/MacBookDesktopWidget.zip for a release
```

| File | Contents |
|---|---|
| `Sources/App.swift` | App entry point and menu bar item |
| `Sources/Widgets.swift` | Shared widget window, drag / click / keyboard handling, placement, snapping while dragging, and the see-through style |
| `Sources/Claude.swift` | Claude usage and session data, Claude card and menu bar panel |
| `Sources/RecentFiles.swift` | Recent PowerPoint / PDF data and card |

## License

MIT, see [LICENSE](LICENSE).
