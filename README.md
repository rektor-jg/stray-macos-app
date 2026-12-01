<p align="center">
  <img src="docs/media/paw.svg" width="72" alt="">
</p>

<h1 align="center">Stray</h1>

<p align="center">
  <b>Your AI coding agent finished. Its processes didn't.</b><br>
  A free, open-source menu bar app for macOS that finds what AI coding agents leave behind.
</p>

<p align="center">
  <a href="https://github.com/rektor-jg/stray-macos-app/releases/latest/download/Stray.dmg"><img src="https://img.shields.io/github/v/release/rektor-jg/stray-macos-app?label=download&color=ff5f57" alt="Download"></a>
  <a href="https://github.com/rektor-jg/stray-macos-app/actions/workflows/tests.yml"><img src="https://github.com/rektor-jg/stray-macos-app/actions/workflows/tests.yml/badge.svg" alt="Tests"></a>
  <img src="https://img.shields.io/badge/macOS-14%2B-black" alt="macOS 14+">
  <img src="https://img.shields.io/badge/telemetry-none-brightgreen" alt="No telemetry">
  <a href="LICENSE"><img src="https://img.shields.io/badge/license-MIT-blue.svg" alt="MIT license"></a>
</p>

<p align="center">
  <a href="https://github.com/rektor-jg/stray-macos-app/releases/latest/download/Stray.dmg"><b>Download Stray.dmg</b></a> ·
  <a href="https://rektor-jg.github.io/stray-macos-app/">Website</a> ·
  <a href="docs/how-it-works.md">How it works</a>
</p>

![Stray demo: the agent's leftover processes in the terminal, then Stray's Processes, Overview and Disk tabs](docs/media/stray-demo.gif)

Stray sits in your menu bar and finds scripts stuck at full CPU, dev servers nobody closed, memory that keeps growing and gigabytes of agent junk on disk. For each one it tells you which agent session left it, and lets you clean it up. Nothing is ever killed or deleted without your click.

## What it catches

| | Example | How Stray knows | Verdict |
|---|---|---|---|
| 🔴 **Stuck** | `python3 parse_logs.py`, 6 h 51 min at 95% CPU | busy but going nowhere: one thread, no disk activity, no wakeups | Turn off |
| 🟠 **Orphan** | `next dev :3111`, 654 MB | the session that started it is gone and nothing is connected to it | Probably stale |
| 🟢 **Orphan, in use** | `expo start :8081`, 5 connections | orphaned, but still in use, so it is left alone | In use |
| 🟠 **Leak** | `vite :5173`, +212 MB in 10 min | memory only goes up across a ten-minute window | Probably stale |
| 💾 **Disk** | `DerivedData`, caches, `node_modules` | checked against whether the project still exists | Safe to delete / keep |

Activity Monitor tells you *something* is eating your CPU. Stray tells you **whose it is, whether it is still doing anything useful, and whether it is safe to kill.**

## Why this happens

AI agents run commands through pipes, not a real terminal, because they need to read the output. A process started that way has no controlling terminal, so when the agent's session ends nothing sends it the hangup signal that normally cleans up after you close a terminal tab. It keeps running until you reboot, and its parent is gone, so Activity Monitor can't tell you where it came from.

Stray watches continuously, so it sees each process while its session is still alive, and it reads the markers agents leave in the environment of everything they start. That is how it can say *"left behind by the session in ttys002, which has ended"*. The full story, with the `ps` output and the kernel details, is in [How Stray works](docs/how-it-works.md#why-this-happens--it-is-not-a-bug).

## Three tabs

| Overview | Processes | Disk |
|:---:|:---:|:---:|
| <img src="docs/media/overview.png" width="270" alt="Overview tab"> | <img src="docs/media/processes.png" width="270" alt="Processes tab"> | <img src="docs/media/disk.png" width="270" alt="Disk tab"> |
| What is AI costing me right now? | What's broken, and which session left it? | What did agents leave on my disk? |

<sub>Rendered straight from the app on demo data (`Stray --render-screens docs/media`). No real processes or paths from anyone's machine.</sub>

## Safety

An app that can kill processes and delete files has to be boringly careful.

- **Never acts on its own.** Every kill and every delete is one click from you, and Cancel is the default button.
- **Trash first.** Deleted files go to the Trash by default, and only from folders Stray knows are safe. Every item is re-checked right before deletion.
- **Nothing leaves your Mac.** No telemetry, no account. The only network call is an optional update check, off by default, with nothing about your Mac in it.
- **No root, no password prompts.** Stray only ever acts on processes that belong to you.
- **Secrets stay hidden.** API keys in command lines are masked before anything is shown, copied or saved.
- **Pays its own bill.** About 0.7% of one core, [measured from outside the app](docs/how-it-works.md#performance), and shown at the bottom of the window.

Details: [Deleting things safely](docs/how-it-works.md#deleting-things-safely) and [Privacy and permissions](docs/how-it-works.md#privacy-and-permissions).

Found a security problem? Please report it privately, see [SECURITY.md](SECURITY.md).

## Requirements

- macOS 14 or later.
- The release DMG is built for Apple silicon. On an Intel Mac, build from source.
- To build: a Swift 6 toolchain (Xcode 16 or later).

## Install

### Download

Download [`Stray.dmg`](https://github.com/rektor-jg/stray-macos-app/releases/latest/download/Stray.dmg), open it and drag Stray to Applications. The link always points at the latest release. The DMG is signed with a Developer ID and notarized by Apple, so it opens without warnings.

### Build from source

```bash
git clone https://github.com/rektor-jg/stray-macos-app
cd stray-macos-app
./scripts/bundle.sh release
open build/Stray.app
```

### Command line

The same data as each tab, without the GUI:

```bash
Stray --scan        # Processes tab
Stray --footprint   # Overview tab: what AI is costing you
Stray --disk        # Disk tab
Stray --clean       # dry run: what a cleanup would remove (deletes nothing)
```

Inside the app bundle the binary is `Stray.app/Contents/MacOS/Stray`.

## Releasing

A release is a signed, notarized and stapled DMG built by `scripts/release.sh`. Once per Mac you need:

- a **Developer ID Application** certificate, with its private key, in the login keychain. Only the Account Holder of the Apple Developer team can create one: developer.apple.com → Certificates → "+";
- a notarization profile in the keychain, from an app-specific password made at appleid.apple.com. The command asks for the password, so it stays out of your shell history:

  ```bash
  xcrun notarytool store-credentials stray-notary --apple-id <Apple ID> --team-id <Team ID>
  ```

Then `scripts/release.sh` builds the app, signs it with the hardened runtime, packs `build/Stray-<version>.dmg`, notarizes and staples it, checks it with `spctl` the way a user's Mac will, and updates the Homebrew cask in `packaging/stray.rb`. The version comes from `CFBundleShortVersionString` in `App/Info.plist`. Use `NOTARY_PROFILE=<name>` for a profile with a different name.

Publish the DMG as a GitHub release under two names: `Stray-<version>.dmg` for the cask, and `Stray.dmg`, which the website and this README link to through `releases/latest/download/Stray.dmg`.

## Tests

```bash
swift test          # 81 tests, ~2 s
```

Detectors are pure functions, so most tests run without touching the system. Demo mode is for recordings and screenshots:

```bash
Stray --demo                      # the menu bar app on fixed demo data
Stray --render-screens docs/media # writes overview/processes/disk.png and exits
```

Demo mode never samples, never scans the disk and never sends a signal or deletes a file. Its PIDs and paths are made up, and on a real machine those numbers could belong to anything, so "Kill" and "Clean up" only remove the row.

## Layout

| Path | What's there |
|---|---|
| `Sources/Stray/Core` | Sampling (`libproc`), the process model, ring buffers, attribution, the disk scanner, the AI footprint ledger |
| `Sources/Stray/Detect` | The detectors (stuck, orphan, leak), policy, ignore list and the wording of findings |
| `Sources/Stray/Actions` | Killing process trees and deleting files, behind the safety checks |
| `Sources/Stray/UI` | The SwiftUI menu bar app: tabs, confirmation cards, notifications |
| `Sources/Stray/Resources` | English and Polish strings |
| `Sources/Stray/CLI.swift` | `--scan`, `--footprint`, `--disk`, `--clean` |
| `Tests/StrayTests` | Detector, disk, security and demo tests |
| `scripts` | `bundle.sh` (local `.app`) and `release.sh` (signed, notarized DMG) |
| `packaging/stray.rb` | Homebrew cask, rewritten by `release.sh` |
| `docs` | The public website (`index.html`), media, and [How Stray works](docs/how-it-works.md). Everything here is published on GitHub Pages |
| `.github/workflows` | CI: build and tests on every push, pull request and release tag |

## Language

English and Polish. macOS picks the language from your preferred languages; English is the base. An override lives in the `⋯` menu.

## Status

Working, and in daily use on the machine it was written on.

- **Done:** the stuck, orphan and leak detectors; the disk layer (dead artifacts, caches, `node_modules`); deletion per item and in bulk, Trash by default; a signed and notarized release.
- **Planned:** herds of duplicate dev servers, dead ports judged by traffic rather than connection count, disk-write burn.

**Non-goals:** not a general system monitor (Stats and iStat Menus do that well), not a throttler (App Tamer does that), macOS only (`libproc` is not portable), and it never kills or deletes anything automatically. No account, no cloud, no subscription.

## Contributing

Issues and pull requests are welcome, and the useful ones here are usually **observations, not code**: a process an agent left behind that Stray failed to attribute, a detector that fired on something healthy, or an agent runtime whose environment markers are not yet recognised.

What makes a report actionable:

```bash
ps -o pid,ppid,tty,etime,rss,comm -p <PID>   # PPID, controlling TTY, age
Stray --scan                                  # what Stray sees, if anything
```

Before opening a PR: `swift test` has to stay green, detectors stay pure functions with no system access (a detector that cannot be tested without a live machine will not be merged), and anything that deletes or kills goes through the existing confirmation path, see [Deleting things safely](docs/how-it-works.md#deleting-things-safely).

Bug reports about false positives are more valuable than feature requests. A tool that cries wolf about a healthy build is worse than no tool.

## License

[MIT](LICENSE) © 2026 Jakub Gora.
