# ClaudeMeter

A small macOS desktop widget that shows your **Claude plan usage** and **Claude Code session status** at a glance.

- **Usage rings**: 5-hour session limit, weekly limit (all models), and any per-model weekly limits your plan has, with time until each resets. Rings turn orange at 70% and red at 90%.
- **Sessions**: every running Claude Code session (terminal or Claude desktop app), with a pulsing green dot while it is working and how long others have been idle.
- **Sits on the desktop like a widget**: a medium-widget-sized card on the same layer as the macOS desktop widgets, above the wallpaper and below your app windows, on every Space. Drag it anywhere and it snaps to the widget grid. On first launch it places itself under the Weather widget if you have one.
- A menu bar item (`✳︎ 12%`) with a detailed panel, if your menu bar has room.

> Unofficial community tool. Not affiliated with or endorsed by Anthropic.

## Download

1. Download **ClaudeMeter.zip** from the [latest release](https://github.com/nbb2026/ClaudeMeter/releases/latest) and unzip it.
2. Move **ClaudeMeter.app** to your Applications folder.
3. Open it. The app is not notarized by Apple, so the first time macOS will block it:
   - Open **System Settings → Privacy & Security**, scroll down and click **Open Anyway** next to ClaudeMeter, or
   - run once in Terminal: `xattr -dr com.apple.quarantine /Applications/ClaudeMeter.app`

Universal app (Apple Silicon and Intel), macOS 14 Sonoma or later.

To start it at login: **System Settings → General → Login Items → +** and pick ClaudeMeter.

## Requirements

Usage numbers need the **Claude Code command-line tool, logged in with your Claude subscription** (Pro or Max):

```bash
curl -fsSL https://claude.ai/install.sh | bash
claude          # then type /login and sign in
```

The Claude desktop app keeps its login to itself, so the CLI login is needed even if you mostly use the desktop app. Without it the session list still works, and the card explains what is missing.

## How it works

| What | Where it comes from |
|---|---|
| Sessions | `~/.claude/sessions/*.json`, written by Claude Code; only sessions whose process is alive are shown |
| Usage | `https://api.anthropic.com/api/oauth/usage`, the same source as Claude Code's `/usage`, refreshed every 2 minutes |
| Login | Claude Code's own login in your login Keychain (`Claude Code-credentials` → `claudeAiOauth.accessToken`), read fresh on each refresh and never stored |

**Privacy:** the token is only ever sent to `api.anthropic.com`. ClaudeMeter reads nothing else from that Keychain item (it can also hold MCP connector tokens, which are ignored). No analytics, no other network calls.

**Login renewal:** access tokens expire after a few hours. When that happens ClaudeMeter asks the official `claude` CLI to renew its own login (first `claude auth status`, then if needed a one-word Haiku request via `claude -p`), at most once every 30 minutes. ClaudeMeter never handles the refresh token itself.

The usage endpoint is not a documented public API and may change.

Troubleshooting details are written to `~/Library/Logs/ClaudeMeter.log` (status codes and messages only, never tokens).

## Build from source

Only the Xcode Command Line Tools are needed (`xcode-select --install`):

```bash
git clone https://github.com/nbb2026/ClaudeMeter.git
cd ClaudeMeter
./build.sh          # builds and installs to ~/Applications
./build.sh --zip    # builds build/ClaudeMeter.zip for a release
```

It is a single Swift file, `ClaudeMeter.swift`.

## Usage tips

- **Move**: drag the card; it snaps to the desktop widget grid.
- **Right-click** the card: Refresh usage, Move under Weather, Quit.
- Like system widgets, it is hidden behind app windows; click the wallpaper to show the desktop.

## License

MIT, see [LICENSE](LICENSE).
