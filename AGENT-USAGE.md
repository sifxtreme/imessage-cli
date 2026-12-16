# imsg — read-only iMessage CLI

Reads `~/Library/Messages/chat.db`. Never writes to it.

## Why this exists

macOS grants Full Disk Access (FDA) to a **binary**, not to a terminal window.
Work running under tmux is attributed to the tmux server, and Homebrew's tmux is
**ad-hoc signed at a version-pinned path** (`Cellar/tmux/3.6a/bin/tmux`). Every
`brew upgrade tmux` writes a new path, orphans the grant, and silently breaks
every protected read. Measured on 2026-08-12: the grant row survived the upgrade
pointing at a deleted binary, and reads started failing with no warning.

**Terminals.** A command run in a terminal app is attributed to that app's server process, which needs Full Disk Access. The tmux rows below describe the trap for a tmux server; `imsg` and its LaunchAgent do not depend on the terminal. Sending needs Automation permission for Messages.app for the process that runs `imsg send`: grant it to your terminal (or run the send from the LaunchAgent).

`imsg` sidesteps that. It is signed with a **stable identity** (for example a Developer ID, `<TEAMID>`), so its
designated requirement names an identity rather than a content hash:

```
identifier "com.example.imsg" and anchor apple generic
  and certificate leaf[subject.OU] = "<TEAMID>"
```

No `cdhash`. Rebuild and re-sign as often as you like — the grant holds.
**Verified 2026-08-12:** rebuilt, re-signed, read again from a launchd-spawned
process — still allowed.

## Where it works, and where it does not

macOS enforces FDA against the **responsible process**, not the binary doing the
read. That single rule decides everything below. All four rows were measured on
2026-08-12, each with an ungranted `head` as a control.

| Launch context | Responsible process | Direct read | With daemon |
|---|---|---|---|
| Claude Code / shell in iTerm | iTerm (FDA granted) | **yes** | yes |
| launchd → `imsg` | imsg itself | **yes** | yes |
| launchd → `zsh` → `imsg` | imsg itself | **yes** | yes |
| launchd → tmux server → `imsg` | the tmux server | **no** | **yes** |

**A granted binary does not beat an ungranted tmux parent.** That last row is
why the daemon exists.

## The daemon

`imsg install-agent` writes a LaunchAgent that runs `imsg serve`. Because
**launchd** starts it, that process is its own responsible process, so its FDA
grant applies. Clients hand their argv to it over a UNIX socket at
`~/.imsg/imsg.sock` and get the output back — they never open `chat.db`, so they
never need a grant of their own.

```
tmux → imsg          direct read → denied
                     ↓ automatic fallback
                     socket → imsgd (launchd-spawned, granted) → reads chat.db
```

Fallback is automatic and silent. `imsg recent` behaves identically in both
places; `imsg doctor` reports which path served the request. `--no-daemon`
disables the fallback, which is how you test that the direct path really is
blocked.

**Security boundary:** the socket is mode `0600`, so only this user can query
it. Any process running as this user can therefore read your messages through
it. That is narrower than granting FDA to `/usr/bin/sqlite3` — the daemon
exposes a fixed set of read-only iMessage commands, not every protected file on
the disk — but it is wider than the binary alone. Remove it with
`imsg uninstall-agent`.

**The plist stores an absolute path to the binary.** Move or rename the repo and
you must re-run `imsg install-agent`. Rebuilding in place needs it too, so the
agent picks up the new binary.

### Testing this without fooling yourself

A tmux server *started from iTerm* inherits iTerm's grant and every read
succeeds for the wrong reason. Use `launchctl submit` to get a launchd-parented
server, and always run an ungranted control alongside:

```bash
launchctl submit -l t -- /opt/homebrew/bin/tmux new-session -d -s t 'sleep 120'
tmux run-shell 'head -c 1 ~/Library/Messages/chat.db && echo OK || echo DENIED'
```

**If the control prints OK, the test is contaminated and proves nothing.** This
caught a wrong conclusion on 2026-08-12.

## Commands

```bash
imsg recent [-n 20]          # most recent messages
imsg thread <who> [-n 40]    # by handle, contact, or chat name (substring)
imsg search <text> [-n 20]   # substring search, incl. attributedBody payloads
imsg chats [-n 20]           # conversations by most recent activity
imsg attachments [who]       # images, screenshots, video, files
imsg images [who]            # attachments, images only
imsg selftest [-n 500]       # score the attributedBody decoder; exits 1 on any miss

imsg doctor                  # which access path works, and why
imsg install-agent           # install the LaunchAgent (needed for tmux/cron)
imsg uninstall-agent         # remove it
imsg serve                   # run the daemon in the foreground

--json                       # machine-readable
--paths                      # bare file paths only
--preview                    # downscale images to JPEG in /tmp, print those paths
--no-daemon                  # never fall back to the daemon (for testing)
--db <path>                  # override database location
```

### First run

```bash
swiftc -O imsg.swift -o imsg
codesign -s "Developer ID Application: <Your Name> (<TEAMID>)" \
  --force --options runtime --identifier com.example.imsg imsg
imsg install-agent      # then grant FDA to the binary it prints
imsg doctor             # expect: direct OK (in iTerm), daemon OK, agent loaded
```

### Reading an image

Attachment files are HEIC straight off the phone, commonly 1–3 MB, which exceeds
the 256 KB limit most readers accept. `--preview` runs each through `sips`
(macOS's built-in image converter) into a 1200 px JPEG under
`/tmp/imsg-previews/` and prints those paths instead:

```bash
imsg images -n 3 --preview     # → /tmp/imsg-previews/*.jpg, ~200 KB each
```

Previews are cached by source path, so re-running is free. `/tmp` clears on
reboot.

## Build

```bash
swiftc -O imsg.swift -o imsg
codesign -s "Developer ID Application: <Your Name> (<TEAMID>)" \
  --force --options runtime --identifier com.example.imsg imsg
```

`./build.sh` does the same and reads `IMSG_SIGN_IDENTITY` and `IMSG_BUNDLE_ID` (see README).

Re-signing with the same identity after a rebuild preserves the FDA grant. If
you ever ad-hoc sign it (`codesign -s -`), the grant keys to the content hash
instead and you inherit the exact tmux problem this tool was written to avoid.

## What may break it

Run **`imsg doctor`** first, always. It names the broken piece and prints the
fix. These are the only known ways this stops working.

| Trigger | Symptom | Fix |
|---|---|---|
| **Reboot** | agent not loaded, daemon unreachable | `imsg install-agent` |
| **Moving or renaming this directory** | daemon answers with stale behaviour, or not at all — the plist stores an absolute path | `imsg install-agent` |
| **Rebuilding `imsg`** | FDA grant survives, but the running daemon still holds the old binary | `imsg install-agent` |
| **Device-management policy revokes the grant** | `direct: denied` *and* `daemon: not reachable`, with no change on your side | re-grant FDA to the binary, then `imsg install-agent` |
| **macOS major upgrade** | same as above; TCC entries can be reset | same |

`imsg doctor` compares the plist's recorded binary path against the running
binary, so the middle three are detected rather than guessed at.

**Reboot persistence is the one thing never tested.** `RunAtLoad` and
`KeepAlive` are both set and the plist is in `~/Library/LaunchAgents`, which is
structurally correct — but no one has restarted this Mac since it was installed.
Run `imsg doctor` after the next restart and expect three OK lines.

### Not breakage — known limits

- **Sending from a launchd-started tmux session does not work.** It needs
  Automation permission for Messages.app, a different grant from Full Disk
  Access. The dry-run works anywhere; the real send needs an iTerm session.
  Every read works everywhere.
- **`contacts.json` is gitignored**, so it does not follow a clone to another
  machine. Recreate it there.

## Hardening (2026-08-12, after an independent review)

Two defects could kill the daemon from an unprivileged client. Both were
reproduced before fixing and re-run after.

| Attack | Before | After |
|---|---|---|
| Client hangs up mid-response | **daemon dies** — `write()` raised SIGPIPE | survives; `SIGPIPE` ignored, `write()` returns `EPIPE` |
| `-n 99999999999` | **daemon dies** — `Int32(limit)` overflow trap, exit 133 | `-n takes a whole number from 1 to 100000` |
| Client connects, sends nothing | would stall the single-threaded loop | 5s `SO_RCVTIMEO`/`SO_SNDTIMEO`; other clients unaffected |
| Second daemon starts | unlinks the live socket, first is orphaned | refused via `flock` on `<socket>.lock` |

Also fixed:

- **`sqlite3_step` results.** Only `SQLITE_DONE` means finished. Every other
  non-`ROW` value — `SQLITE_BUSY`, I/O error, corruption — used to read as a
  clean end of results with exit code 0. Added `sqlite3_busy_timeout(2s)`, which
  a WAL reader needs while Messages.app writes.
- **`LIKE` wildcards.** `%` and `_` in a search term are now escaped with
  `ESCAPE '\'`. Verified: `imsg search '%'` returns **32** rows, matching a
  direct SQL count, not all 51,658.
- **Request framing.** Requests are capped at 64 KB and truncated at the first
  newline across the accumulated buffer, not the current chunk.
- **Preview cache.** Moved from a predictable `/tmp/imsg-previews` to the
  per-user temp directory at mode `0700`, named by SHA-256 of the full source
  path. The old last-80-characters scheme could collide and serve the wrong
  image. These files are decrypted copies of private photos.
- **Database open.** Plain path with `SQLITE_OPEN_READONLY` instead of a
  `file:` URI, which misparsed a literal `?`, `#`, or `%HH` in `--db`.

**Deliberately not changed.** A fresh SQLite connection per request is correct —
each command is one SELECT, so it gets a consistent snapshot while Messages
appends to the WAL, with no retained transaction. Do not use `immutable=1` on a
live database. The single-threaded accept loop is fine now that timeouts bound
every connection.

### The selftest measures two different things

```
accuracy   : 2000/2000 exact (100.0%)  — rows that also have a plain `text`
decode rate: 2000/2000 (100.0%)        — rows where `text` is NULL
```

Accuracy alone is misleading: it only scores rows where decoding was never
needed, because `text` was already there. The rows that matter are the ones with
`text IS NULL`, and those have no ground truth — so the second line reports a
bare decode *rate*. High accuracy with a low rate would mean the decoder is
quietly failing exactly where it is load-bearing. Only accuracy is assertable;
a rate below 95% prints a warning.

Known decoder limits, none of which the accuracy number can see: archives with
several `NSString` objects where the first is metadata, bodies split into
multiple attributed runs, alternative string encodings, and a coincidental
`0x2B` inside the 16-byte scan window. Treat it as best-effort.

## Traps

- **83% of messages have `NULL text`.** Content lives in `attributedBody`, an
  NSArchiver *streamtyped* blob — not a keyed archive, so `NSKeyedUnarchiver`
  cannot read it. `decodeAttributedBody` walks the typedstream to the
  length-prefixed UTF-8 run after the `NSString` marker. Verified 2026-08-12:
  **2000/2000 exact matches** against rows that also carry a plain `text` value.
  Re-run `imsg selftest` after any decoder edit; it exits non-zero on a miss.
- **`message.date` is nanoseconds since 2001-01-01**, not unix seconds. Very old
  rows store seconds. `appleDate()` branches on magnitude.
- **`chat.display_name` is empty for one-to-one chats** — fall back to
  `chat_identifier`.
- **Messages with no text and no body are attachments.** 1 in 300 recent rows.
  Rendered as `[no text — attachment or undecodable]`.
- **`search` casts `attributedBody` to text** so body-only messages stay
  findable. That matches the raw UTF-8 inside the blob, so a hit can occasionally
  land on archive metadata rather than message text.

## Verifying the grant

```bash
# is the grant present?
sqlite3 "file:/Library/Application Support/com.apple.TCC/TCC.db?mode=ro" \
  "select client, auth_value from access
   where service='kTCCServiceSystemPolicyAllFiles' and client like '%imsg%';"
# auth_value 2 = allowed, 0 = denied

# does it actually read? (the only answer that counts)
imsg recent -n 1
```

Reading `TCC.db` itself requires FDA, so that first query only works from an
already-granted context.
