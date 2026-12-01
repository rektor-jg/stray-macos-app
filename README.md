# Stray

**Your AI coding agent finished. Its processes didn't.**

Stray is a free menu bar app for macOS. It finds what AI coding agents leave behind on your Mac: scripts stuck at full CPU for hours, dev servers nobody closed, memory that keeps growing, and gigabytes of caches and build folders on disk. For each one it tells you which agent session left it, and lets you clean it up.

[![Download](https://img.shields.io/github/v/release/rektor-jg/stray-macos-app?label=download&color=2ea44f)](https://github.com/rektor-jg/stray-macos-app/releases/latest)
[![License: MIT](https://img.shields.io/badge/license-MIT-blue.svg)](LICENSE)
![Platform: macOS 14+](https://img.shields.io/badge/platform-macOS%2014%2B-black)
![No telemetry](https://img.shields.io/badge/telemetry-none-brightgreen)

**[⬇ Download the latest DMG](https://github.com/rektor-jg/stray-macos-app/releases/latest)**: macOS 14+, free.

![Stray demo: the agent's leftover processes in the terminal, then Stray's Processes, Overview and Disk tabs](docs/media/stray-demo.gif)

### What it catches

| | |
|---|---|
| 🔴 **Stuck scripts** | a script the agent started that burns CPU for hours without getting anywhere |
| 🟠 **Forgotten dev servers** | `next dev`, `vite`, `expo` still running after the agent's session ended, holding RAM and ports |
| 🟡 **Memory leaks** | processes whose memory only goes up |
| 💾 **Disk leftovers** | agent files, build caches and `node_modules`, with what is safe to delete |

Activity Monitor tells you *something* is eating your CPU. Stray tells you **whose it is, whether it is still doing anything useful, and whether it is safe to kill.** Nothing is ever killed or deleted without your click.

No telemetry, no account, no root. Stray itself uses about 0.7% of one core ([measured](#performance)).

---

**Contents** — [The problem](#the-problem) · [Why this happens](#why-this-happens--it-is-not-a-bug) · [What it does](#what-it-does) · [Stuck has a signature](#the-core-insight-stuck-has-a-signature) · [Attribution](#attribution-how-we-know-it-is-ai) · [Architecture](#architecture) · [Performance](#performance) · [Deleting safely](#deleting-things-safely) · [Install](#install) · [Privacy](#privacy-and-permissions) · [Status](#status) · [Contributing](#contributing)

---

## The problem

A one-line summary of the incident that started this project:

> A script an AI agent wrote in a previous session hung on catastrophic regex backtracking and burned **95% of one core for 6 hours and 51 minutes**. Activity Monitor showed only `Python`. No script name, no context, no owner.

Tracing it took `ps`, a walk up the parent chain, and `sample`. The parent turned out to be an agent session that had been blocked waiting for that script's output the entire time.

Scanning the rest of the machine surfaced something worse:

| PID | Command | Age | RAM | Port |
|---|---|---|---|---|
| 12672 | `npm exec next dev -p 3111` | 4 h 37 m | 654 MB | 3111 |
| 39845 | `npm exec expo start --port 8081` | 59 m | 443 MB | 8081 |

Both had `PPID == 1` — the shell that started them was long dead and `launchd` had adopted them. Neither used measurable CPU, so **neither would ever appear in any "what's slowing down my Mac" list**. They just sat there holding 1.1 GB and two ports.

AI agents generate a new class of system debris, and no existing tool understands it, because no existing tool knows what an *agent session* is.

## Why this happens — it is not a bug

The first reaction from every experienced engineer who sees this is one of two things: *"you must be running it in tmux"* or *"that can't happen — killing the parent kills the child."* Both are wrong, and it is worth being precise about why, because the mechanism is what makes this problem universal rather than a quirk of one tool.

**Killing a parent never kills its children.** POSIX has no such rule. Orphans are reparented to PID 1 and carry on. What normally cleans up your dev servers when you close a terminal tab is something else entirely: the kernel sends `SIGHUP` to the foreground process group of that terminal's *controlling TTY*.

**Agents don't allocate a TTY.** They have to capture stdout, so they run commands through pipes, not through a pseudo-terminal. A process started that way has no controlling terminal — `ps` shows `??` in the TTY column:

```
  PID  PPID TTY      COMMAND
12672     1 ??       npm exec next dev -p 3111
39845     1 ??       npm exec expo start --port 8081
```

No controlling terminal means no `SIGHUP`, ever. There is nothing to close that would make these processes die. The parent exits, `launchd` adopts them, and they run until the machine reboots.

**tmux is the opposite of the explanation.** A multiplexer is a *deliberate* mechanism for keeping processes alive across sessions. These processes are alive because a mechanism that would normally kill them is *absent*.

The correct fix on the agent's side would be to place children in their own process group and kill the group when the session ends. Nobody does that, because a long-running dev server is often exactly what the user wanted — it is supposed to outlive the single command that started it. Nobody has defined for how long. Stray sits in that gap.

Stray reads the controlling TTY of every process it tracks and reports its absence as independent evidence alongside `PPID == 1`: the first says the parent died, the second says why nothing cleaned up afterwards.

---

## What it does

Three tabs, each answering a different question.

| Overview | Processes | Disk |
|:---:|:---:|:---:|
| <img src="docs/media/overview.png" width="270" alt="Overview tab"> | <img src="docs/media/processes.png" width="270" alt="Processes tab"> | <img src="docs/media/disk.png" width="270" alt="Disk tab"> |

<sub>Rendered straight from the app on demo data: `Stray --render-screens docs/media`. No real processes or paths from anyone's machine.</sub>

### Overview — what is AI costing me right now

Live process and memory totals for everything traceable to an agent — split into **CLI sessions** (the ones that leave orphans), the **desktop app** and its helpers, and their descendants, because "13 agents" is technically true and completely misleading — plus CPU-hours accumulated today and this week, a ranked "worth turning off" list, and a disk summary. Every number is labelled with how confidently it can be attributed (see [Attribution](#attribution-how-we-know-it-is-ai)).

### Processes — what is broken right now, and who did it

Findings from three detectors, coloured by how much you would reclaim, each with a one-sentence recommendation — **grouped by the agent session that left them**:

```
── claude · ttys000 · PID 2061   still running   ·   2 left behind · 638 MB
   next dev :3111     Orphan — 8 h 48 min, no connections
   expo start :8081   Orphan, but in use — 5 conn.
```

Killing an orphan does not stop the session from producing the next one. "2 orphans, 638 MB" tells you what to clean; "session ttys000 left 2 servers and is still running" tells you which terminal tab to look at.

| Detector | Signal |
|---|---|
| **Stuck** | high CPU **and** single-threaded **and** zero wakeups **and** zero disk I/O — a loop making no progress |
| **Orphan** | `PPID == 1` **and** a CLI dev tool **and** old — with sockets sampled over time to tell "in use" from "forgotten" |
| **Leak** | RSS climbing monotonically across a 10-minute window |

Below the findings, **every live AI process Stray is tracking** — name, PID, CPU, memory
and the session it belongs to, ranked by memory. Without it, a clean machine and a broken
scanner produced the same screen: "All clear", while fifteen agent processes held 3.8 GB.
The classification comes from the same ledger that produces the Overview totals, so the
rows add up to the number one screen over rather than being a second opinion.

Any row can be killed, behind a confirmation calibrated to what the process is — a live
CLI session, the desktop app, a descendant whose parent session will simply start it
again. The card states what actually disappears, because killing walks the whole subtree
leaves-first while the row shows only its root. **Cancel is the default action on every
variant**: on a list where everything is working correctly, nothing destructive should be
one Return away.

### Disk — what AI left on the filesystem

Agent data, build caches, package caches, and `node_modules`, each tagged with attribution confidence and whether it is safe to delete. Deletion is available per item or in bulk, behind [several barriers](#deleting-things-safely).

---

## The core insight: stuck has a signature

A CPU threshold on its own is worthless. An Xcode build also sits at 100%, and that is correct behaviour. What separates a stuck process from a busy one is **lack of progress**, and that is measurable:

```
Python    72% CPU   1 thread    0 wakeups     ← spinning
iTerm2    22% CPU   9 threads   209 wakeups   ← healthy
Brave     19% CPU   25 threads  265 wakeups   ← healthy
```

A compiler writes to disk constantly and yields the CPU dozens of times a second. A process buried in regex backtracking does neither. Four conditions checked together — high CPU, one thread, no wakeups, no disk I/O — give high precision without drowning the user in false alarms every time they build something.

---

## Attribution: how we know it is AI

This is the hardest question in the project, and the easiest place to lie with a big number. Two mechanisms, in order of trustworthiness.

### 1. Environment markers — a measurement

Agents set environment variables on the processes they spawn, and environments are inherited through `fork`/`exec`. A process carries them **for its entire life, including after it is orphaned**:

```
CLAUDECODE=1                       ← this is an agent's descendant
CLAUDE_CODE_SESSION_ID=52cefadb-…  ← which session
CLAUDE_PID=2061                    ← what PID that session runs under
```

`KERN_PROCARGS2` returns them alongside the command line, so it is one `sysctl` and no extra cost.

This solves what the process tree cannot. An orphan loses its `ppid` permanently, but it never loses its environment. The two dev servers above were unattributable until Stray started reading it:

```
before:  origin unknown — already an orphan before Stray started
after:   left behind by claude 52cefadb — session PID 2061 still running
```

> **Security note.** Reading another process's environment means walking past live secrets — `CLAUDE_CODE_MESSAGING_TOKEN` sits right next to the markers. The parser reads values only for keys on a closed allowlist, has a second guard rejecting any name containing `TOKEN`/`SECRET`/`KEY`/`AUTH`, and discards everything else in the same loop. There is a test for this.

### 2. Binary name and recorded ancestry — an inference

Used for agent processes themselves and as a fallback. Matching is **exact, not prefix-based**: a prefix match on `cursor` also matched `CursorUIViewService`, an Apple text-input service, and counted it as AI. Anything under `/System/` is now rejected regardless of name.

### Confidence tiers

Numbers from different tiers are **never summed without a label**. The easiest way to produce an impressive-looking figure is to fold in five years of npm cache and call it "AI".

| Tier | Meaning | Example |
|---|---|---|
| 🟢 **measured** | an agent process, its live subtree, or its own directory | `~/.claude`, session scratchpads, `claude.exe` and descendants |
| 🔵 **traced** | recorded ancestry, or a path inside an agent working directory | `DerivedData` pointing at `/scratchpad/` or `.claude/worktrees/` |
| ⚪️ **inferred** | circumstantial project evidence — an estimate, not a measurement | npm cache, `node_modules` in a repo containing `CLAUDE.md` |

Processes orphaned **before Stray started** that carry no environment markers go into a separate "unattributed" bucket and are never counted towards AI. An inflated number would be worse than no number.

---

## Why it has to be a resident app

An orphan loses its parent permanently — `launchd` rewrites `ppid` to 1 and the link to the session that created it is gone. No `ps` run afterwards can recover it.

Stray samples continuously, so it saw the process **while its parent was still alive**, and recorded the ancestry then. That, plus environment markers, is the whole reason this is a daemon rather than a cron script.

---

## Architecture

Everything hangs off one three-second tick.

```
ProcScanner.listPIDs()                     → ~780 PIDs
   │
   ├─ 2 syscalls each                       (~2.3 ms total)
   │     proc_pidinfo(PROC_PIDTASKALLINFO)  → ppid, uid, name, threads, CPU, RSS
   │     proc_pid_rusage(RUSAGE_INFO_V4)    → disk I/O, wakeups
   │
   ├─ own UID only                          → ~780 readable, root processes skipped
   │
   ├─ first time seen?
   │     └─ record metadata ONCE: full command line, start time,
   │        ancestry chain, and agent environment markers
   │
   ├─ append numbers to a ring buffer       (120 samples = 10 minutes)
   │
   └─ cheap candidate filter                → full windows built only for
                                              processes a detector could care about
                    │
                    ▼
            ProcWindow = metadata + time series + subtree + socket history
                    │
                    ▼
            Detectors — pure functions, (window) -> Finding?
                    │
                    ▼
            Policy — ignore list, dedup, notification cooldown
                    │
                    ├─→ SwiftUI menu-bar UI
                    └─→ AI footprint ledger (persisted daily)
```

Four decisions everything else follows from:

**Metadata is stored separately from numbers.** 780 processes × 120 samples is 94,000 records. Keeping strings in each would cost hundreds of MB, so text is recorded once per process and the time series is pure numbers.

**The subtree is the unit, not the process.** `npm exec next dev` is really `npm → node → next-server`, where the top process holds 56 MB and its grandchild holds 531 MB and owns the port. Measuring only the root understated memory tenfold — and killing only the root would have orphaned the children further. `terminateTree` works from the leaves up.

**Detectors are pure functions.** No system access, no state: they take an observation window and return a finding or nothing. That is why the 26 detector and ring-buffer tests run in 0.02 seconds. Socket probing is injected rather than called directly — when it was not, a test with a made-up PID hit a real process on the machine and failed for reasons that had nothing to do with the code under test.

**Disk is a different model entirely.** `du` on a 25 GB directory takes seconds, so the disk layer runs on demand and once a day, cached — never in the sampling loop.

---

## Performance

Measured **externally**, by differencing the process's cumulative CPU time over a
known window — never by the app's own stopwatch, and never by a number the app
reports about itself:

| | |
|---|---|
| CPU | **0.71%** of one core (steady state, 500 processes tracked) |
| Memory | 79 MB RSS (21 MB is the core; the rest is the SwiftUI baseline) |
| Sampling tick | ~21 ms of CPU per 3 s |
| Full disk scan | 8.4 s |

A tool for catching resource hogs has to publish its own bill, so the popover footer
shows Stray's current CPU usage at all times.

<details>
<summary><b>This number has been wrong twice, in opposite directions, and the second time was far worse</b> — three bugs of the same class, and one fix that was measured and thrown away</summary>

> An early version wrapped a wall-clock stopwatch around the scan and
> overstated its cost by 10×. The fix — measuring CPU time via `proc_pid_rusage`,
> the same way every other process is measured — was correct in principle and wrong
> in practice, because `pti_total_user` and `pti_total_system` are **not nanoseconds**.
> They are mach absolute time units. On Intel one unit is exactly 1 ns and nothing
> looks amiss; on Apple Silicon it is 125/3 ns, so every CPU figure in the app was
> understated by **41.67×**. That was not a cosmetic error: D1 requires a single
> thread, so 100% of a core is its ceiling — divided by 41.67 that ceiling became 2.4%,
> against a 70% threshold. **The spinner detector could never fire on any M-series Mac.**
>
> With the conversion fixed, the real cost turned out to be **8.25% of a core**, not the
> 0.267% printed here for months. Two algorithmic bugs accounted for almost all of it:
> `isDevTool` re-split the entire command line once per candidate token — up to 30 passes
> per process per tick — and `RingBuffer.values.last` copied the whole 120-sample buffer
> to read one element, twice per process per tick. Fixing both brought a tick from 247 ms
> of CPU down to 25 ms. The lesson is in the first sentence of this section: an app's
> self-reported cost is a claim, not a measurement, until something outside it agrees.
>
> A later pass found the figure had drifted back to **1.22%**, and the cause was the same
> class of mistake in a new disguise. With Foundation imported, `String.contains` is *not*
> the standard-library method — it resolves to one that goes through
> `range(of:options:range:locale:)`, i.e. locale-aware, canonical-equivalence comparison.
> Searching for the ASCII constant `/System/Library/` cost **2162 ns** that way against
> **216 ns** for a plain UTF-8 scan, and it ran for every one of ~500 processes every tick.
> Second: `lastTick` was published on every tick and read by nobody — and because
> `ObservableObject` invalidates at object granularity, that alone rebuilt the entire
> `MenuBarExtra` scene every 3 s to redraw an identical glyph. Third: `RingBuffer.values.last`
> — the *same* bug called out above — had survived in `childMap()`, because a second call
> site looked like a harmless helper.
>
> One proposed fix was **measured and thrown away**: suspending UI updates while the popover
> is closed. The hypothesis came from comparing a 44-minute-old process against a
> 20-second-old one, which is not a controlled comparison — the history buffer takes 6 minutes
> to fill, and that, not the popover, explained the gap. A three-way A/B showed the gate
> was worth 0.53% → 0.54%, i.e. nothing, so it was removed rather than kept for the story.

</details>

---

## Deleting things safely

Killing a process is undone by restarting it. Deleting a directory is undone by nothing. Every item passes four barriers, all re-checked **immediately before deletion** rather than at scan time, because a report can be minutes old:

1. **Marked safe by the scanner.** `~/.claude/projects` (session transcripts) and `node_modules` do not even get a button.
2. **Path sandbox.** Only inside `DerivedData`, `~/.claude`, known caches, and session scratchpads. Verified against traversal: `~/.claude/../../../etc/passwd` normalises to `/etc/passwd` and falls outside every allowed root.
3. **Symlinks rejected**, so the target of a link is never removed in place of the link.
4. **Dead artifacts re-verified.** A project can come back — an unmounted disk, a restored repo, a switched worktree.

**Trash by default**, not `rm`. On the same volume that is a rename, so it is instant even for 12 GB, and reversible in one click. Permanent deletion lives in a separate menu so it cannot be hit by accident. The cost of using the Trash is stated on the confirmation screen: space returns only once it is emptied.

### The fifth barrier, which was not in the plan

While this module was being written, the scratchpad directory contained a session folder modified **37 minutes earlier** — that is, a running one. "Clean up scratchpads, those sessions finished long ago" would have deleted the working directory out from under active work.

So only subdirectories untouched for 24 hours are removed, and the button promises what will actually disappear:

```
× session scratchpads      6 MB
    456 MB skipped — sessions touched in the last 24 h
```

`Stray --clean` performs a dry run and deletes nothing. Deletion exists only in the GUI, where the confirmation screen is: a tool that removes gigabytes behind a single terminal flag will eventually do it to someone by accident.

---

## Install

### Download

Get the DMG from [Releases](https://github.com/rektor-jg/stray-macos-app/releases/latest), open it and drag Stray to Applications.

The current build is not notarized yet (a notarized one is on the way), so macOS blocks the first launch. Try to open it once, then go to **System Settings → Privacy & Security** and click **Open Anyway**. Or in Terminal:

```bash
xattr -dr com.apple.quarantine /Applications/Stray.app
```

### Build from source

```bash
git clone https://github.com/rektor-jg/stray-macos-app
cd stray-macos-app
./scripts/bundle.sh release
open build/Stray.app
```

Requires macOS 14+ and a Swift 6 toolchain (Xcode 16+).

### Command line

The same data as each tab, without the GUI:

```bash
Stray --scan        # Processes tab
Stray --footprint   # Overview tab: what AI is costing you
Stray --disk        # Disk tab
Stray --clean       # dry run: what a cleanup would remove (deletes nothing)
```

### Demo mode and screenshots

```bash
Stray --demo                      # the menu-bar app on fixed demo data, for recordings
Stray --render-screens docs/media # writes overview/processes/disk.png and exits
```

Demo mode never samples, never scans the disk and never sends a signal or deletes a file: its PIDs and paths are made up, and on a real machine those numbers could belong to anything. "Kill" and "Clean up" only remove the row.

### Tests

```bash
swift test          # 81 tests, ~2 s
```

---

## Privacy and permissions

- **No telemetry, and exactly one network call — off by default.** Through 0.2.0 this app linked no networking symbols at all, and a test enforced it. Optional update checking changed that, so the guarantee was replaced rather than quietly dropped:

  - It does nothing until you turn it on. A missing preference means disabled, and a test pins that.
  - When on, it makes **one** request, at most once a day: `GET https://api.github.com/repos/…/releases/latest`. The URL is hard-coded, not configurable and not taken from any response.
  - The request has **no body**, no query string, and exactly two headers. `User-Agent` is the constant `"Stray"` — the default header would leak the app version and your macOS version. A test asserts all of this by inspecting the request object, so what leaves the binary is auditable without a packet capture.
  - The session is ephemeral: no cookies, no cache, no credential store.
  - It never downloads or installs anything. It shows a badge; clicking it opens your browser.
  - Nothing about your machine, processes, or environment is transmitted — there is no field in the request capable of carrying it.

  The old `nm -u` test survives in narrowed form: the binary must still link **no BSD sockets**, so `URLSession` remains the single auditable path out. This matters more here than in most apps — Stray reads other processes' environment variables, which means it walks past live API tokens.
- **No root, no sandbox.** Everything works on processes owned by the current user via `libproc`. No password prompts, no privileged helper. App Store distribution is therefore impossible — its sandbox blocks reading other processes, which is the entire function of the app.
- **Secrets are masked** before anything is copied to the clipboard, shown in the UI, or written to disk. Command lines routinely contain API keys. 24 token prefixes and 20 parameter names, in both `=` and space-separated forms.
- **No subprocess injection.** The two external tools invoked (`/usr/bin/du`, `/usr/bin/sample`) are called with absolute paths and argument arrays. No shell is involved anywhere.

---

## Language

English and Polish. There is no language switcher, because macOS picks from the user's preferred-language list on its own; English is the base localization. An override lives in the `⋯` menu for anyone who wants to force it.

---

## Status

Working, in daily use on the machine it was written on. The DMG on Releases is ad-hoc signed; a notarized build is on the way.

| | |
|---|---|
| Detectors | Stuck, Orphan, Leak — implemented |
| Disk layer | dead artifacts, caches, `node_modules` — implemented |
| Deletion | per item and in bulk, Trash by default — implemented |
| Notarized release | in progress; how it is built — see [`docs/DYSTRYBUCJA.md`](docs/DYSTRYBUCJA.md) |
| Planned | duplicate dev-server herds, dead ports by traffic rather than connection count, disk-write burn |

### Non-goals

- Not a general system monitor — Stats and iStat Menus do that well.
- Not a throttler — App Tamer does that.
- macOS only. `libproc` is not a portable API.
- Never kills or deletes anything automatically. Every destructive action is one human click.
- No account, no cloud, no subscription.

---

## Documentation

The design notes are in Polish, written as the project was built:

- [`docs/PROJEKT.md`](docs/PROJEKT.md) — full design: detectors, thresholds, false-alarm handling, UI, architecture decisions, and what each round of testing against a live system changed
- [`docs/case-study-2026-08-18.md`](docs/case-study-2026-08-18.md) — the original incident with raw commands and output
- [`docs/DYSTRYBUCJA.md`](docs/DYSTRYBUCJA.md) — signing, notarization, and why the App Store is out

---

## Contributing

Issues and pull requests are welcome, and the useful ones here are usually **observations, not code**: a process an agent left behind that Stray failed to attribute, a detector that fired on something healthy, or an agent runtime whose environment markers are not yet recognised.

What makes a report actionable:

```bash
ps -o pid,ppid,tty,etime,rss,comm -p <PID>   # PPID, controlling TTY, age
Stray --scan                                  # what Stray sees, if anything
```

Before opening a PR: `swift test` has to stay green, detectors stay pure functions with no
system access (a detector that cannot be tested without a live machine will not be merged),
and anything that deletes or kills goes through the existing confirmation path — see
[Deleting things safely](#deleting-things-safely). Design notes, including thresholds and
what each round of live testing changed, are in [`docs/PROJEKT.md`](docs/PROJEKT.md).

Bug reports about false positives are more valuable than feature requests. A tool that
cries wolf about a healthy build is worse than no tool.

---

## License

MIT.
