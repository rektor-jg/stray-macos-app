# Working on Stray

Notes for AI coding agents (and people) working in this repo.

## Public vs internal

This repository is public, and everything in `docs/` is published on GitHub Pages.

- **Internal notes go to `docs-internal/`**, which is git-ignored: plans, case studies, raw `ps`
  output, incident write-ups, release checklists, anything with personal data. Write them there,
  never in `docs/` or the README.
- Never commit usernames, home directory paths, email addresses, Apple team details, tokens or
  names of other private projects. Use placeholders such as `/Users/someone` in tests and docs.
- Demo data (`--demo`, `--render-screens`) is made up on purpose. Screenshots and recordings come
  from demo mode, never from a real machine.

## Code

- Comments, commit messages and docs in English. User-facing strings go through `L("key")` with
  entries in both `en.lproj` and `pl.lproj`.
- Detectors stay pure functions with no system access, so they can be tested without a live Mac.
- Anything that kills a process or deletes a file goes through the existing confirmation path and
  the checks in `Sources/Stray/Actions`.
- `swift test` must stay green. CI runs it on every push, pull request and `v*` tag.

## Releases

`scripts/release.sh` builds, signs, notarizes and staples the DMG. Publish it under two names:
`Stray-<version>.dmg` and `Stray.dmg` (the website links to `releases/latest/download/Stray.dmg`).
See the Releasing section of the README.
