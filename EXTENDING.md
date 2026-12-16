# Extending imsg into a personal-data broker

**Proposal, 2026-08-16.** The question: every tool kept needing its own access grant. Is there a library or a proxy
that would actually improve this?

**Answer: stop granting per tool. There is already exactly one granted process on
this machine. Serve everything through it.**

---

## Why grants kept breaking, and why they stopped

macOS enforces TCC against the **responsible process**, and identifies a binary by
its **designated requirement**. Two things used to break that:

| Cause | Effect |
|---|---|
| **Ad-hoc signing** — DR is a `cdhash` | **Every rebuild is a new identity.** Grant lost |
| **tmux parentage** — Homebrew tmux is ad-hoc signed at a version-pinned path | `brew upgrade tmux` orphans the grant, **silently** |

**`imsg` already solved both**, and the fix is verified on this machine:

```
designated => identifier "com.example.imsg" and anchor apple generic
              and certificate leaf[subject.OU] = "<TEAMID>"
```

**No `cdhash`. The DR names the Developer ID identity**, so rebuild and re-sign as
often as you like — the grant holds. And the **LaunchAgent** makes launchd the
responsible process, so no shell or tmux parent can strip it.

**The repeated-granting pain predates that fix.** It is not the current state.

## The current state, measured

```
$ imsg doctor
direct  : denied — no FDA for the responsible process
daemon  : OK at ~/.imsg/imsg.sock
agent   : loaded  (~/Library/LaunchAgents/com.example.imsgd.plist)
```

**One granted, running, socket-addressable process already exists.** The `direct:
denied` line is the whole point — the shell has no grant and does not need one.

## The proposal — one broker, zero new prompts

**Full Disk Access is not per-store.** A process holding FDA can read Messages,
**Contacts**, **Notes**, Photos, Reminders and Calendars. `imsgd` holds it.

So adding Contacts is **not a new permission** — it is a new subcommand on a binary
that is already trusted.

```bash
imsg contacts search "Garret"      # ← today: blocked in the shell, TCC "Operation not permitted"
imsg notes search "Home Depot"     # ← today: blocked, PermissionError on NoteStore.sqlite
```

| Store | Path | Status |
|---|---|---|
| Messages | `~/Library/Messages/chat.db` | ✅ served |
| **Contacts** | `~/Library/Application Support/AddressBook/**/*.abcddb` | ❌ `Operation not permitted` from a shell |
| **Notes** | `~/Library/Group Containers/group.com.apple.notes/NoteStore.sqlite` | ❌ `PermissionError` from a shell |
| Photos | `~/Pictures/Photos Library.photoslibrary/database/Photos.sqlite` | ✅ **already readable without the broker** |

⚠️ **Photos is the exception — it needs no broker.** Do not route it through one.

### Rejected: AppleScript

Tested 2026-08-16, and it is worse:

- **Contacts** → `Application isn't running (-600)` — requires the GUI app launched
- **Notes** → `AppleEvent timed out (-1712)` — **hung for 120 s** and had to be
  backgrounded

**Automation permission is a separate TCC bucket, per-app, and prompts again.** It
trades one grant problem for a flakier one that depends on GUI apps being open.

### Rejected: granting FDA to the terminal

Works, and it is the fastest thing today — but the grant belongs to **iTerm**, so it
dies on an iTerm reinstall, does not apply under launchd or cron, and hands every
process in every tab full disk access. **Broad and fragile, which is the combination
to avoid.**

## Build sketch

Extend `imsg.swift` — no new project, no new identity, no new grant.

1. `contacts` subcommand — open the `.abcddb`, join `ZABCDRECORD` /
   `ZABCDPHONENUMBER` / `ZABCDEMAILADDRESS`
2. `notes` subcommand — ⚠️ **note bodies are gzipped protobuf**; scans have **no text
   layer**. Reuse whatever `notes-search/` already does for decoding
3. Route both through the existing socket, same as `recent`/`search`
4. Re-sign with the **same** Developer ID, `imsg install-agent`, done

**Effort: ~3–4 h. New permission prompts: zero. Running cost: $0.**

**The test that matters:** run it from a launchd-spawned tmux with an ungranted
`head` as a control — see § *Testing this without fooling yourself*. If the control
prints `OK`, the test is contaminated.

## What it closes

- **Contacts** — Garret's number, and every "what is X's number" question
- **Notes** — 🔴 **the store scanned paper receipts actually live in.** A "not found"
  there currently means nothing, which is a live blind spot in
  [`personal/house/DOCUMENTS.md`](../personal/house/DOCUMENTS.md)
