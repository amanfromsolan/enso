<div align="center">
  <img src="docs/icon.png" width="128" alt="Enso icon" />
  <h1>Enso</h1>
  <p><strong>The terminal that keeps itself organized.</strong></p>
  <p>
    <img src="https://img.shields.io/badge/platform-macOS-6fa8ff" alt="macOS" />
    <img src="https://img.shields.io/badge/built%20on-libghostty-ff7eb6" alt="libghostty" />
    <img src="https://img.shields.io/github/v/release/enso-hq/enso?color=ffb454&label=release" alt="latest release" />
  </p>
</div>

Enso is a native macOS terminal. Tabs show what's actually running in them, with names and icons instead of `zsh · 80×24`. Workspaces keep projects apart, the command palette finds everything, and it's all GPU-fast thanks to [libghostty](https://github.com/ghostty-org/ghostty). If you run AI coding agents all day, Enso is especially good at that.

![Enso screenshot](docs/screenshot.png)

## Download

**[⬇ Download Enso.dmg](https://github.com/enso-hq/enso/releases/latest)** — signed & notarized, no security prompts. Drag to Applications, open, done.

> ⚠️ Enso is pre-1.0 — expect breaking changes between releases.

## Highlights

- **🪷 Spaces:** swipeable workspaces in the sidebar, each with its own tabs and folders. Swipe past the last one to create a new one.

- **🕵️ Icons for what's running:** Claude, Codex, Gemini, and Ollama show their real logos; vim, ssh, git, and docker get glyphs; idle shells show a default terminal icon.

- **⌘D Splits:** put two terminals side by side or stacked, drag the gap to resize, and reach split and close from the controls in each pane's header. The pane you're typing in takes a ring while the others dim.

- **🔁 Tabs that survive a restart:** tabs running Claude or Codex pick up right where they left off after a relaunch.

- **🌙 Sleep a tab, keep the conversation:** park a pinned tab's shell to free the RAM, and wake it later with your Claude or Codex conversation intact.

- **⌘T Command palette:** every tab, space, and command in one search. Jump with `⌘1–9`, rename inline, duplicate, close others, open in Finder.

- **⌃Tab switcher:** flip through your recent tabs with a live preview, like the app switcher but for terminals.

- **🌗 Feels like a Mac app:** native SwiftUI chrome that follows your system's light or dark look, while the terminal keeps your Ghostty theme.

- **📌 A sidebar that never rots:** pin tabs to keep them forever, group them into folders that nest as deep as you like, double-click to rename. Unpinned tabs quietly expire after 24 hours.

## Keyboard

| Shortcut | Action |
| --- | --- |
| `⌘T` / `⌘P` | Command center |
| `⌘N` | New tab |
| `⌘D` / `⇧⌘D` | Split right / split down |
| `⌘W` | Close tab |
| `⌃Tab` | MRU tab switcher |
| `⌘1–9` | Jump to tab |
| `⇧⌘P` | Pin / unpin tab |
| `⇧⌘[` / `⇧⌘]` | Previous / next tab |
| `⌘,` | Settings |

## Sidebar CLI

Run `enso sidebar` inside Enso to list spaces, folders and tabs in sidebar order. Use a live terminal address like `t7`, a terminal name, a unique tab title, or the UUID from `enso sidebar --json`. The JSON includes sleeping tabs and the contents of collapsed folders.

```sh
enso create space Work
enso create folder Work Services
enso create tab Work API --folder Services -- bun dev
enso create tab Work Logs --pin
enso move Logs --after API
enso rename Logs "API logs"
enso show "API logs"
```

`enso create tab` opens an independent shell in the caller's directory. Add `--focus` to select it. Arguments after `--` are passed as individual words. Use `-- sh -c '…'` for a shell expression.

`enso run --bg --name web bun dev` starts a server job. Enso adds the live terminal to its parent's space, or the active space if there is no parent. The tab goes away when the job finishes. By default a child job ends with its parent. Use `--no-parent` for an independent job.

```sh
enso pin web
enso move web --space Work --folder Services
enso move web --before API
enso unpin web
enso close web
```

`close` stops the program and removes the tab, even if pinned. `sleep` keeps the row and stops its program. `wake` opens a fresh shell and can resume saved agent conversations. It never replays an arbitrary job.

Sidebar commands require the app to be open. From another terminal, use `~/.local/bin/enso --session enso-next sidebar` for Next or `--session enso` for stable. With one channel open, the CLI detects it automatically. Specify the session when starting background jobs with Enso closed, so it finds them on launch. See `enso sidebar --help` for all commands.

## Build from source

Enso embeds [Ghostty](https://github.com/ghostty-org/ghostty)'s `GhosttyKit.xcframework`, which isn't vendored in this repo:

```sh
git clone https://github.com/ghostty-org/ghostty references/ghostty
cd references/ghostty && zig build -Doptimize=ReleaseFast -Demit-macos-app=false   # needs zig 0.16+
cd ../.. && ln -s ../references/ghostty/macos/GhosttyKit.xcframework macos/GhosttyKit.xcframework
xcodebuild -project macos/Enso.xcodeproj -scheme Enso build
```

With the pinned `enso-server` repository alongside this checkout, `script/build_and_run.sh` embeds both the server and the sidebar CLI in the development app. `script/release.sh` cuts a signed, notarized DMG (needs a Developer ID certificate and a `notarytool` keychain profile).

## Credits

Terminal core by [Ghostty](https://ghostty.org). Icon design by [Shubhang Rajput](https://www.shubhangrajput.com).

## License

Enso is open source under the [GNU General Public License v3.0](LICENSE). Ghostty (MIT) and other bundled components retain their original licenses.
