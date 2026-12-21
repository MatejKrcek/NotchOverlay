# NotchOverlay

**Dynamic Island for your Mac — watch your AI coding agents right in the notch.**

NotchOverlay turns the MacBook display cutout into a live dashboard of your
running Claude Code sessions: colored dots tell you who's working, who's done
and who's waiting for you, with your real rate-limit percentages ticking
alongside. Hover to expand the island into a panel with per-session details —
jump straight into the right terminal, or approve/deny a permission request
with one click, without switching windows. Native AppKit, zero dependencies,
tokens never leave your machine.

[![Buy Me a Coffee](https://img.shields.io/badge/Buy%20Me%20a%20Coffee-☕-yellow)](https://buymeacoffee.com/matejkrcek)

*Czech version: [README.cs.md](README.cs.md)*

## What it looks like

Compact state in the notch — session dots on the left, limit usage on the right:

![Compact state in the notch](docs/compact.png)

Hover → expanded panel with all sessions, quotas and Allow/Deny buttons:

![Expanded panel with sessions](docs/expanded.png)

## Install

### Homebrew (recommended)

```sh
brew tap matejkrcek/notchoverlay
brew trust matejkrcek/notchoverlay   # newer Homebrew requires trusting third-party taps
brew install --cask notchoverlay
```

The quarantine flag is removed automatically (postflight) — nothing to approve
manually.

### DMG

Download `NotchOverlay.dmg` from [Releases](https://github.com/MatejKrcek/NotchOverlay/releases)
and drag the app into Applications. The app is ad-hoc signed, so Gatekeeper
blocks it after download ("cannot verify the developer"). To allow it:

- right-click the app → **Open** → confirm **Open** (older macOS:
  System Settings → Privacy & Security → **Open Anyway**), or
- in the terminal: `xattr -cr /Applications/NotchOverlay.app`

### From source (Xcode Command Line Tools are enough)

```sh
curl -fsSL https://raw.githubusercontent.com/MatejKrcek/NotchOverlay/main/install.sh | bash
```

Or from a cloned repo:

```sh
./install.sh   # build → /Applications/NotchOverlay.app + LaunchAgent
               # (starts at login, auto-restarts on crash)
```

> Difference: installing from source also adds a LaunchAgent (the app starts
> at login and restarts after a crash). Homebrew/DMG just installs the app —
> you launch it yourself from /Applications. Either way, Settings → General →
> **Open at login** turns the start at login on or off. Updating from source
> keeps your choice.

## First launch

1. Open **NotchOverlay** from /Applications — a settings window appears and
   the island shows up in the notch. Reopen the window anytime by clicking
   the app or **right-clicking the island**.
2. **Sign in with Claude** (in the window) — quotas are otherwise read from
   Claude Code credentials, so if you use Claude Code you usually don't need to.
3. The first time you use the **Allow/Deny** buttons, macOS asks for the
   **Automation** permission (System Events + your terminal) — grant it,
   otherwise the buttons have no way to send the answer to the terminal.
4. Optional: `hooks/install-hooks.sh` for more precise events (see below).

## Update

- Homebrew: `brew update && brew upgrade --cask notchoverlay`
- DMG: download a new one from Releases and replace the app
- From source: run the install one-liner again

## Uninstall

```sh
# Homebrew (the rm removes the login item, if Open at login was on):
brew uninstall --cask notchoverlay
rm -f ~/Library/LaunchAgents/com.matejkrcek.notchoverlay.plist

# DMG / from source:
launchctl bootout gui/$UID/com.matejkrcek.notchoverlay 2>/dev/null
rm -rf /Applications/NotchOverlay.app ~/Library/LaunchAgents/com.matejkrcek.notchoverlay.plist
```

Quit without uninstalling: app window → **Quit NotchOverlay** (stays off
until your next login, or until you open it again if Open at login is off).

## Development without installing

```sh
./build.sh          # compile (swiftc; SPM is broken on this machine)
./bin/NotchOverlay  # run it for a spin
# trackpad gesture tests (synthetic touches, no trackpad needed)
swiftc -target arm64-apple-macos13.0 Sources/NotchOverlay/[A-Z]*.swift Tests/TrackpadTests.swift -o bin/TrackpadTests && bin/TrackpadTests
# Brainstorm only (no island, accounts or quotas) on a test port and data folder;
# the key comes from OPENAI_API_KEY and stays in memory
./bin/NotchOverlay --brainstorm-test 5189 /tmp/brainstorm-test [--window]
```

## Features

- **Compact state in the notch** — agent status dots on the left, "5h X %"
  on the right (real 5-hour window usage from the API), or ⚠ N when
  something waits for you. A floating pill on displays without a notch.
- **Hover → expand** — the panel unfolds below the notch: a header with
  quotas (5h window + weekly limit in %, reset times) and a row per session
  (ai-title name, state, project, branch, model, time since last activity).
- **Real quotas** — OAuth token from Keychain (own login, otherwise
  "Claude Code-credentials") → `api.anthropic.com/api/oauth/usage`,
  refreshed every 5 min. The token never leaves your machine except to the
  Anthropic API. Debug: `~/.claude/vibe-quota-debug.txt`.
- **Colors**: blue = working · green = done · orange = needs your action
  (permission/question/stalled) · red = failed (API error).
- **Click a row → jump to the terminal** (TERM_PROGRAM from hooks, otherwise
  the first running known terminal: iTerm2, Ghostty, Warp, WezTerm, kitty,
  Alacritty, Terminal, VS Code/Cursor).
- **Allow/Deny buttons** on permission requests — they activate the terminal
  and send a keystroke into the dialog (1 = allow, Esc = deny; requires the
  Automation permission for System Events).
- **8-bit sounds** — synthesized square wave (start, permission, question,
  done, deny). Off by default; enable in settings.
- **Non-activating overlay** — the panel never steals focus or activation.
- **Settings** (click the app or right-click the island; a floating sidebar
  with General, Island, Trackpad, Accounts, Usage, Weather, frosted cards and a
  short note under every option; resizable, remembers its size and section) — island on/off,
  island size (0.7–1.5×), panel size (0.8–1.6×, the expanded list), sounds,
  per-session tokens and/or spend estimate, quota in the bar, header second
  line (Codex limit / Fable 5 limit / account rotation),
  Claude accounts with their 5-hour, weekly and Fable usage, Codex/Gemini
  sign in/out, Open at login, and Quit.
- **Stale quota indicator** — the app reads the Claude Code OAuth token and
  never refreshes it itself (refresh tokens rotate). When that token expires,
  values are shown as `~12%` with a "stale" note and the Keychain is re-read
  every 30 s until Claude Code refreshes it.
- **Menu bar** — in General → Menu bar, enable **5h session in menu bar**.
  Under **Provider**, choose Claude (default) or Codex. Use **Style** to show
  usage as a percentage or the reset time. The app remembers your choice.
  It only affects the item next to the clock.
- **Codex** — Accounts shows the current login, plan and available 5-hour
  and weekly limits. Sign in or out through Codex CLI in Terminal.
  NotchOverlay reads the account and limits through [`codex app-server`](https://developers.openai.com/codex/app-server/).
  On older installations it can use the latest local session reading (marked
  with `~` in the menu bar). For API keys or plans without a 5-hour window,
  click the dash next to the clock to see why usage is unavailable.
- **Trackpad gestures** (Settings → Trackpad, off by default) — the edges and
  corners of the trackpad become controls:
  - slide up or down the right edge for volume, the left edge for display
    brightness, sideways along the top edge for the keyboard light, and swipe
    along the bottom edge to skip to the next or previous track. Each edge can
    do any of these, or nothing,
  - double-tap a corner for Mission Control, app windows, show desktop, Apps,
    Spotlight, mute, play/pause, next or previous track, lock screen, sleep
    display, a screenshot or an app you pick. Double-tapping the bottom edge
    can play or pause,
  - a live map of the trackpad in settings shows what each edge does, its
    current level and your finger while you touch the trackpad. Click an edge
    or a corner to change it, or pick it in the Edges and Corners lists below
    the map. Set any of them to None to keep, for example, only brightness,
  - corner double-taps need Accessibility (without it a double-tap would also
    click under the pointer). Edge slides work without it,
  - haptic ticks (off / light / medium / strong), sensitivity, edge width,
    precise sliding (quarter steps; or hold ⇧⌥ while sliding), active area of
    the side edges, require fn or ⌥, keep the pointer still while sliding,
  - normal clicks, taps and scrolling keep working: only a one-finger slide
    that starts at an edge counts, a second finger cancels it, and the click of
    a tap in a corner waits about 0.3 s in case a second tap follows,
  - with Accessibility it presses the real media keys (macOS shows its own
    volume and brightness display, ⇧⌥ gives quarter steps), keeps the pointer
    still and swallows the click of a corner double-tap. Without it, volume
    and brightness are set directly and media keys don't work. Touches come
    from the system multitouch framework and cost nothing while no finger is on
    the trackpad. Debug log: `defaults write com.matejkrcek.notchoverlay
    trackpadDebug -bool true` → `~/.claude/vibe-trackpad-debug.txt`.
- **Weather on the desktop** (Settings → Weather, off by default) — snow,
  autumn leaves, rain or cherry blossom over the whole screen, drawn with
  Metal in a click-through overlay:
  - snow settles into drifts along the bottom of the screen, on the Dock and
    on the top edges of windows that have room above them (following their
    rounded corners), and slumps to a natural slope; leaves and petals build
    heaps you can tell are made of leaves and petals,
  - the cursor plows through a drift and sprays it; dragging or shaking a
    window sheds its snow, closing or minimizing one drops it in lumps that
    burst on landing; switching Spaces keeps it with the window,
  - rain splashes, spatters the glass under window edges and runs down it in
    beads that stall, collect droplets and leave a wet trail, hang under
    bottom edges until they drip, smear under the cursor and fly off a shaken
    window,
  - Halloween (Oct 30 – dawn Nov 1, or any day with the switch): jack-o'-lanterns
    glow in the drift and ghosts with signs pop out of it,
  - options: intensity (Light / Steady / Heavy / Variable), opacity, what it
    settles on (ground, Dock, windows, desktop widgets), melt / wither / wilt,
    clear, deep interaction (snow on a selection dragged across the desktop),
    behind windows, over full-screen apps, visible in screenshots (hidden from
    screenshots and screen sharing by default), max performance,
  - light on resources: about 2–3 % of one CPU core and ~60 MB while it
    snows (most of that memory is the full-screen GPU surface macOS needs),
    nothing at all when it's off. It draws 20 fps while snow just falls and
    30 fps when something moves fast (the cursor in a drift, a dragged window,
    rain), at half resolution — Max performance switches to the display's
    full rate and resolution. Pauses while the display sleeps, the screen is
    locked or covered, or the screen saver runs. The Dock outline comes from
    Accessibility (granted for Allow/Deny already); without it the Dock size
    is estimated.

## Account rotation

Got more than one Claude account, plus Codex? Keep working when one hits its limit.

- **Add your accounts** - run `/login` in Claude Code with an account, then
  Settings → Accounts → Rotation → **Add current Claude Code login**. Repeat
  for each account. Codex joins automatically once you're signed in with
  `codex login`.
- **Switch with `/login`, never `/logout`** - `/logout` revokes the login on
  Anthropic's side, so the copy NotchOverlay saved for that account stops working
  too. `/login` with another account leaves the previous login valid.
- **Pick the order** - ↑/↓ sets priority. By default every Claude account comes
  first and Codex last.
- **Rotation on** - when the active account reaches the threshold (95% of the
  5-hour or weekly window by default), NotchOverlay switches Claude Code to the
  next account with room left. When every Claude account is out, you get a
  notification, or Codex opens in Terminal in your latest project if you
  choose that. When a higher-priority account resets, Claude Code goes back to it.
- New Claude Code sessions use the new account. Restart sessions that were
  already running.
- Second line → **Account rotation** shows every account at a glance in the island.
- Settings → Accounts lists every Claude account with its 5-hour, weekly and Fable
  usage. The account Claude Code uses now is marked **IN USE**. Its usage
  appears next to the notch and in the menu bar when Claude is selected.
  The island shows the accounts under your agents. Turn off **Show all accounts**
  to see only the active Claude account.

## Brainstorm

Think out loud and watch a mind map grow. Menu bar → **New Brainstorm** (or
Settings → Brainstorm → **New**) opens a window. Talk, and each sentence becomes
a short label in a tree of circles around your topic: options under one circle,
criteria under another, a dashed arrow only for a dependency you state. Cards in
the bottom right suggest perspectives and questions to ask yourself.

The map draws while you are still talking: your first words show in the middle
right away, and labels appear every few words. When the sentence ends, the map
is tidied up from the whole sentence. This sends more requests to OpenAI than
drawing once per sentence.

- **Your own OpenAI key**: Settings → Brainstorm → API key. It is stored in your
  Keychain (item `NotchOverlay-openai-api-key`) and never reaches the page.
  Speech is transcribed by OpenAI (`gpt-live-transcribe`); the map, the cards and
  the summary come from the Responses API. Everything is billed to your key.
- **Edit it like a whiteboard**: sticky notes, text, circles, rectangles and
  lines from the left toolbar. Drag a circle and its branch moves with it; drop
  it on another circle to move it there. Color, text size and shape are in the
  bar above the selection. What you write, color or move yourself, the AI leaves alone.
- **Background**: white, black, or follow the system (*Background*).
- **Export**: a Markdown file with a summary, the map and the full transcript.
- **History**: *Boards* lists earlier maps. New Brainstorm moves the current map there.
- The page is in English. The map, the question cards and the summary follow the language you speak: English, or Czech when you speak mostly Czech. Mixed speech gives English.
- Maps are saved in `~/Library/Application Support/NotchOverlay/Brainstorm`.
  To remove everything, delete that folder and the Keychain item.
- macOS asks for the microphone once. Ad-hoc signed builds may ask again after an update.

## Data sources

1. **Passive**: tailing transcripts `~/.claude/projects/**/*.jsonl` every
   1.5 s (state from the transcript tail + mtime). Works with zero
   configuration.
2. **Hooks** (more precise events): `hooks/install-hooks.sh` registers
   `hooks/vibe-event.sh` in `~/.claude/settings.json` for SessionStart,
   Notification, Stop and SessionEnd. Events flow through a file queue in
   `~/.claude/vibe-events/`. **Uninstall**: restore
   `~/.claude/settings.json.vibe-backup` or remove the `vibe-event.sh` entries.

Debug: the app continuously writes the current session state to
`~/.claude/vibe-state.json`.

## Contributing

Contributions are welcome! The repo is public, but only the maintainer can
push — the standard GitHub flow applies:

1. Fork the repo and create a branch.
2. Make your change (`./build.sh` must pass).
3. Open a pull request — I review and merge.

## Support

The app is free and open source. If it saves you time, you can buy me a
coffee: **[buymeacoffee.com/matejkrcek](https://buymeacoffee.com/matejkrcek)** ☕

---

Developed by **[Matej Krcek](https://www.linkedin.com/in/matejkrcek)** from
**[Kreedl](https://kreedl.com)**.
