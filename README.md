# imsg - local message search (iMessage + WhatsApp exports)

Search and read your own iMessage history from the command line, send a message with safety checks, and search a
WhatsApp chat export. macOS only. Reads `~/Library/Messages/chat.db` and never writes to it.

![imsg chats, thread and search output, with made-up names and numbers](docs/terminal.png)

> **AI agents:** read [`AGENT-USAGE.md`](./AGENT-USAGE.md) first. The tool hinges on **Full Disk Access** (reads) and
> **Automation permission for Messages.app** (sends). `imsg doctor` tells you which access path is live before you trust an
> empty result. Design notes for a broader personal-data tool: [`EXTENDING.md`](./EXTENDING.md).

## How it works

<picture>
  <source media="(prefers-color-scheme: dark)" srcset="docs/architecture-dark.png">
  <img alt="imsg reads chat.db directly or through a launchd daemon over a socket, and sends through imsg-helper, osascript and Messages.app" src="docs/architecture-light.png">
</picture>

Reads go straight to `chat.db` when the calling process has Full Disk Access. When it does not (a cron job, a tmux
server), `imsg` hands the request to `imsgd`, a LaunchAgent that has the access, over a mode-0600 socket at
`~/.imsg/imsg.sock`. Sends and WhatsApp imports go to `imsg-helper` (Go). A send is a dry run unless you pass `--yes`,
is stamped `(from ai)`, goes out through AppleScript and Messages.app, and is read back out of `chat.db` before it is
reported as sent.

## Prerequisites

macOS, the Xcode command line tools (`swiftc`), and Go 1.25 or newer (the version in `go/go.mod`).

## Build and sign

```bash
./build.sh        # builds imsg (Swift) and imsg-helper (Go), then signs imsg
imsg install-agent   # install the LaunchAgent, then grant Full Disk Access to the binary it prints
imsg doctor          # which access path works
```

Signing matters. macOS keys the Full Disk Access grant to the binary's code-signing identity. `build.sh` signs with your identity, and ad-hoc (`-`) by default. An ad-hoc signed daemon loses its Full Disk Access grant on every rebuild, so `build.sh` prints a warning when it signs ad-hoc. With a stable identity the grant survives rebuilds. Set it before building:

```bash
export IMSG_SIGN_IDENTITY="Developer ID Application: <Your Name> (<TEAMID>)"
export IMSG_BUNDLE_ID="com.example.imsg"      # code-signing identifier
./build.sh
```

Or put those lines in `local/env.sh`, which `build.sh` reads and git ignores.

If you change the LaunchAgent label (default `com.example.imsgd`), export `IMSG_AGENT_LABEL` in your shell, or set it in the launchd plist, for every `imsg` run. It is read at runtime, not at build time. The daemon logs to `~/.imsg/imsgd.log`.

Put the repo's `imsg` on your PATH, for example `ln -s "$PWD/imsg" ~/.local/bin/imsg`. `imsg-helper` must sit beside it.

## Commands

**Run everything through `imsg`** (put it on your PATH). It is one command over two halves:

- **Swift binary** (`imsg.swift`) — all reads, plus attachments and image
  previews. Signed with your identity (ad-hoc by default), and backed by a LaunchAgent so it works
  from tmux and cron. See `AGENT-USAGE.md` for the access model.
- **Go helper** (`go/`, binary `imsg-helper` beside `imsg`) — `send` and WhatsApp ingest.
  `imsg` delegates these two commands to it; the guardrails (stamp, dry run, chat.db read-back) live there.
  Rebuild: `cd go && go build -o ../imsg-helper .` (test: `go test ./...`).

```bash
imsg recent [-n N]                     # most recent messages
imsg thread <who> [-n N]               # messages with a handle, contact or chat name
imsg search <text> [-n N]              # substring search across all messages
imsg chats [-n N]                      # conversations by most recent activity
imsg attachments [who]                 # images, screenshots, video, files
imsg images [who]                      # attachments, images only
imsg selftest [-n N]                   # score the attributedBody decoder
imsg who [--min N]                     # handles by message volume
imsg wa <export.txt> [term]            # search a WhatsApp export  (-> imsg-helper)
imsg send --to <handle> "text" [--yes]       # 1:1, dry run without --yes  (-> imsg-helper)
imsg send --chat <name> "text" [--yes]       # group, dry run without --yes (-> imsg-helper)
imsg contacts                          # aliases from contacts.json
imsg doctor                            # which access path works, and why
imsg install-agent | uninstall-agent   # the LaunchAgent
imsg serve                             # run the daemon in the foreground
```

`imsg --help` is the source of truth for this list.

## Contact aliases

`contacts.json`, beside the binary, maps short names to handles. It is
**gitignored and mode 600** — personal handles never belong in a commit.

```json
{ "wife": "+15551234567", "mom": "+15559876543" }
```

```bash
imsg contacts             # list them
imsg thread wife -n 20    # alias works on reads
imsg send --to wife "hi"  # and on sends (dry-run without --yes)
```

Anything not in the file passes straight through, so raw numbers and emails
behave exactly as before.

Reads take `-n N` and `--json`. `imsg wa` also takes `--since YYYY-MM-DD`, `--until YYYY-MM-DD` (exclusive), `--with <phone|email|ROWID>` (repeatable), `--limit N` and `--all`.

```bash
imsg search accident -n 20
imsg thread +15551234567 -n 40
imsg wa ~/Downloads/_chat.txt "fender" --since 2025-12-01 --json
```

## Why this exists

**The body is not in `message.text`.** On macOS Ventura+ it lives in
`message.attributedBody`, a typedstream blob. In a real sample **8,085 of 8,089**
messages in a one-year window had `text = NULL`.

Any `WHERE text LIKE '%foo%'` query therefore returns **zero rows** and reads as
"no such messages" — a false negative that looks exactly like a true one. This
tool decodes `attributedBody`, and *also* raw-byte-scans the blob, so a decode
failure can never masquerade as an absence of results.

## Access

The database is opened read-only. The terminal app that runs `imsg` needs Full Disk Access, and a LaunchAgent covers cron and tmux. Run `imsg doctor` to see which path is live. Sending additionally needs Automation permission for Messages.app for the process that runs `imsg send`; it works from a terminal that holds that grant, but not from a launchd-started tmux one.

## WhatsApp

WhatsApp is **not** in `chat.db`, and WhatsApp.app keeps no queryable local store
on macOS (newer desktop builds encrypt theirs). The only reliable path:

> On the phone: open the chat → contact name → **Export Chat** → *Without Media* →
> mail it to yourself. Then `imsg wa <that file>`.

Handles both iOS (`[12/11/25, 4:31:07 PM] Name: text`) and Android
(`12/11/25, 4:31 PM - Name: text`) exports, strips the LTR marks iOS sprinkles in,
and folds continuation lines into the preceding message — dropping those would
silently truncate exactly the long messages most worth finding.

## Sending

<picture>
  <source media="(prefers-color-scheme: dark)" srcset="docs/send-path-dark.png">
  <img alt="The send path: imsg hands off to imsg-helper, which dry-runs, then sends through osascript and Messages.app and reads the message back from chat.db" src="docs/send-path-light.png">
</picture>

`send` goes through Messages.app via AppleScript. Three guardrails:

1. **Every message is stamped `(from ai)`** by `stamp()` inside `send_message()` — the single
   chokepoint, so no call path can omit it. Idempotent.
2. **Dry-run is the default.** It prints the resolved target and the exact final text and refuses
   without `--yes`. This caught the `--to` handle leaking into the message body on first use.
3. **Verified after sending.** AppleScript reports success even when delivery silently fails, so
   the message is read back out of `chat.db` before success is reported. For `--chat` the
   read-back checks the message landed **in that thread** (via `chat_message_join`), not merely
   that some outgoing message exists — otherwise delivery to the wrong thread verifies clean.

Group threads are addressed by `chat.guid` (`any;+;chat123…`), never by participant — sending a
group message "to a participant" silently opens a new 1:1 with one person instead. `--chat` takes
a display name, chat identifier, or guid; an ambiguous match lists the candidates and refuses.

The message body and target are passed to `osascript` through **`argv`**, never interpolated into
the script source: JSON-style escaping turns non-ASCII into `\uXXXX`, which AppleScript does not
understand, so a single emoji in the body turned the whole script into a syntax error.
