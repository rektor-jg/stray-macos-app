# Security policy

Stray kills processes and deletes files, and to attribute processes it reads their command lines and environment variables, which often contain API keys. A bug in any of that is a security bug, and reports are very welcome.

## Supported versions

Only the latest release gets fixes.

| Version | Supported |
|---|---|
| 0.3.x | ✅ |
| < 0.3 | ❌ |

## Reporting a vulnerability

Please don't open a public issue. Report it privately through GitHub instead: **[Report a vulnerability](https://github.com/rektor-jg/stray-macos-app/security/advisories/new)** (Security tab → "Report a vulnerability").

Include the Stray version, your macOS version, the steps to reproduce and what an attacker could do with it. Expect a first reply within a week. Once a fix is released, the advisory is published with credit to you, unless you prefer not to be named.

## What is especially interesting

- Stray killing a process or deleting a file it shouldn't: escaping the path sandbox, symlink tricks, or a race between the safety check and the deletion.
- Secrets from command lines or environments reaching the UI, the clipboard, logs or disk without being masked.
- Any network traffic other than the optional update check, or that check sending more than [documented](docs/how-it-works.md#privacy-and-permissions).
- Code execution through crafted process names, paths or update responses.

## Out of scope

- Stray killing a process or deleting a file after you confirmed it in the dialog.
- Attacks that need root or an already compromised user account.
