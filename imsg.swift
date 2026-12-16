// imsg — read-only iMessage CLI.
//
// macOS enforces Full Disk Access against the RESPONSIBLE process, not the
// binary doing the read. Under a launchd-started tmux server the tmux binary is
// responsible, so imsg's own grant is ignored and reads fail. Measured
// 2026-08-12, with an ungranted `head` as the control.
//
// The fix is --serve: launchd starts imsg directly, so imsg is its own
// responsible process and its grant applies. Clients anywhere — tmux, cron,
// another shell — hand their argv to that daemon over a UNIX socket and get the
// output back. They never touch chat.db, so they never need a grant.
//
// Sign with Developer ID so the requirement names an identity and not a
// content hash; the grant then survives every rebuild.

import Foundation
import SQLite3
import Darwin
import CryptoKit

let SQLITE_TRANSIENT = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
let appleEpoch: TimeInterval = 978_307_200  // 2001-01-01 → unix

let defaultSocket = NSString(string: "~/.imsg/imsg.sock").expandingTildeInPath
// LaunchAgent label. Set IMSG_AGENT_LABEL to use your own reverse-DNS name.
let agentLabel = ProcessInfo.processInfo.environment["IMSG_AGENT_LABEL"] ?? "com.example.imsgd"
// Daemon log: a private directory, not a shared /tmp.
let daemonLogDir = NSString(string: "~/.imsg").expandingTildeInPath
let daemonLogPath = daemonLogDir + "/imsgd.log"

struct Fail: Error { let msg: String; init(_ m: String) { msg = m } }

/// The real path of this binary, with symlinks resolved.
///
/// NOT `CommandLine.arguments[0]` — invoked through a PATH symlink that is the
/// bare string "imsg", and resolving it lands on the current directory instead.
/// That broke `imsg send` and would have written a LaunchAgent plist pointing at
/// wherever the install happened to be run from.
let selfPath: String = {
    if let p = Bundle.main.executableURL?.resolvingSymlinksInPath().path { return p }
    return URL(fileURLWithPath: CommandLine.arguments[0]).resolvingSymlinksInPath().path
}()

let selfDir = (selfPath as NSString).deletingLastPathComponent

/// Optional alias file beside the binary: {"wife": "+1555…", "mom": "…"}.
/// Gitignored — it holds personal handles and never belongs in a commit.
let contactsPath = selfDir + "/contacts.json"

func loadContacts() -> [String: String] {
    guard let data = FileManager.default.contents(atPath: contactsPath),
          let raw = try? JSONSerialization.jsonObject(with: data) as? [String: String]
    else { return [:] }
    var out: [String: String] = [:]
    for (k, v) in raw { out[k.lowercased()] = v }
    return out
}

/// Turns "wife" into a handle. Anything not in the file passes through, so a
/// raw number or email still works exactly as before.
func resolveHandle(_ s: String) -> String {
    loadContacts()[s.lowercased()] ?? s
}

// MARK: - typedstream

/// Pulls the message text out of `message.attributedBody`.
///
/// The column holds an NSArchiver "streamtyped" blob, not a keyed archive, so
/// NSKeyedUnarchiver cannot read it. The payload is a length-prefixed UTF-8 run
/// following the `NSString` class name and a 0x2B marker. `imsg selftest`
/// measures how often this agrees with the plain `text` column.
func decodeAttributedBody(_ b: [UInt8]) -> String? {
    guard let start = findBytes(b, Array("NSString".utf8)) else { return nil }

    // The marker sits a few bytes past the class name; bound the scan so a
    // malformed blob cannot walk into unrelated data.
    var i = start + 8
    let scanLimit = min(b.count, i + 16)
    while i < scanLimit && b[i] != 0x2B { i += 1 }
    guard i < scanLimit else { return nil }
    i += 1

    guard i < b.count else { return nil }
    var len = Int(b[i])
    i += 1
    if len == 0x81 {
        guard i + 2 <= b.count else { return nil }
        len = Int(b[i]) | Int(b[i + 1]) << 8
        i += 2
    } else if len == 0x82 {
        guard i + 4 <= b.count else { return nil }
        len = Int(b[i]) | Int(b[i + 1]) << 8 | Int(b[i + 2]) << 16 | Int(b[i + 3]) << 24
        i += 4
    } else if len > 0x82 {
        return nil
    }

    guard len > 0, i + len <= b.count else { return nil }
    return String(bytes: b[i ..< (i + len)], encoding: .utf8)
}

/// Last resort when the typedstream layout does not match: the longest
/// printable run in the blob, minus archive class names. Ported from
/// the Go helper's body decoder (`go/body.go`).
///
/// The point is not accuracy, it is that a decode failure must never return an
/// empty body — an empty body reads exactly like "this message says nothing",
/// which is indistinguishable from "no such message". A wrong-looking string is
/// a visible failure; silence is an invisible one.
func longestPrintableRun(_ b: [UInt8]) -> String? {
    let classNames = ["NSString", "NSAttributedString", "NSDictionary", "NSObject",
                      "NSNumber", "NSValue", "streamtyped", "__kIM"]
    var best: [UInt8] = []
    var cur: [UInt8] = []

    func isLead(_ x: UInt8) -> Bool { (0x20 ... 0x7E).contains(x) || (0xC2 ... 0xF4).contains(x) }
    func isTail(_ x: UInt8) -> Bool { (0x20 ... 0x7E).contains(x) || (0x80 ... 0xBF).contains(x) }

    func flush() {
        defer { cur = [] }
        guard cur.count >= 4, let lead = cur.first, isLead(lead) else { return }
        guard let s = String(bytes: cur, encoding: .utf8) else { return }
        guard !classNames.contains(where: { s.contains($0) }) else { return }
        if cur.count > best.count { best = cur }
    }

    for byte in b {
        if isTail(byte) || isLead(byte) { cur.append(byte) } else { flush() }
    }
    flush()

    guard !best.isEmpty, let s = String(bytes: best, encoding: .utf8) else { return nil }
    let trimmed = s.trimmingCharacters(in: .whitespacesAndNewlines)
    return trimmed.isEmpty ? nil : trimmed
}

/// The full body resolution order used everywhere a message is rendered.
func messageBody(_ text: String?, _ blob: [UInt8]?) -> String {
    if let t = text, !t.isEmpty { return t }
    guard let blob else { return "" }
    if let d = decodeAttributedBody(blob), !d.isEmpty { return d }
    return longestPrintableRun(blob) ?? ""
}

func findBytes(_ hay: [UInt8], _ needle: [UInt8]) -> Int? {
    guard !needle.isEmpty, hay.count >= needle.count else { return nil }
    let last = hay.count - needle.count
    outer: for i in 0 ... last {
        for j in 0 ..< needle.count where hay[i + j] != needle[j] { continue outer }
        return i
    }
    return nil
}

// MARK: - model

/// `date` is nanoseconds since the Apple epoch on modern rows and seconds on
/// very old ones. The threshold separates the two without a schema check.
func appleDate(_ raw: Int64) -> Date {
    let secs = raw > 100_000_000_000 ? Double(raw) / 1_000_000_000 : Double(raw)
    return Date(timeIntervalSince1970: secs + appleEpoch)
}

let iso: DateFormatter = {
    let f = DateFormatter()
    f.dateFormat = "yyyy-MM-dd HH:mm"
    return f
}()

struct Row {
    var date: Date, fromMe: Bool, who: String, chat: String, body: String
}

struct Attach {
    var date: Date, who: String, fromMe: Bool
    var mime: String, name: String, bytes: Int64, path: String
    /// Old attachments are pruned from disk while the database row survives.
    var onDisk: Bool
}

/// Converts an attachment to a downscaled JPEG under /tmp and returns the new
/// path. HEIC straight off an iPhone runs 1–3 MB, which most readers reject;
/// `sips` ships with macOS, so this needs no dependency.
func preview(_ src: String, maxPx: Int = 1200) -> String? {
    // Per-user temp directory, mode 0700: these are decrypted copies of private
    // images, and a predictable path under shared /tmp is the wrong home for
    // them. The name is a hash of the FULL source path — truncating the path
    // could map two different attachments onto one cached file.
    let cacheURL = FileManager.default.temporaryDirectory
        .appendingPathComponent("imsg-previews", isDirectory: true)
    do {
        try FileManager.default.createDirectory(at: cacheURL, withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
    } catch { return nil }

    let key = SHA256.hash(data: Data(src.utf8)).prefix(16)
        .map { String(format: "%02x", $0) }.joined()
    let dst = cacheURL.appendingPathComponent("\(key).jpg").path
    if FileManager.default.fileExists(atPath: dst) { return dst }

    let p = Process()
    p.executableURL = URL(fileURLWithPath: "/usr/bin/sips")
    p.arguments = ["-s", "format", "jpeg", "-Z", "\(maxPx)", src, "--out", dst]
    p.standardOutput = FileHandle.nullDevice
    p.standardError = FileHandle.nullDevice
    do { try p.run() } catch { return nil }
    p.waitUntilExit()
    return p.terminationStatus == 0 ? dst : nil
}

func humanBytes(_ n: Int64) -> String {
    if n < 1024 { return "\(n)B" }
    let units = ["KB", "MB", "GB"]
    var v = Double(n) / 1024, i = 0
    while v >= 1024 && i < units.count - 1 { v /= 1024; i += 1 }
    return String(format: "%.1f%@", v, units[i])
}

// MARK: - database

final class ChatDB {
    private var db: OpaquePointer?

    init(path: String) throws {
        // Plain path, not a file: URI — SQLITE_OPEN_READONLY already enforces
        // read-only, while URI parsing would misread a literal ?, # or %HH in a
        // path passed to --db. Never opens read-write: a corrupted Messages
        // database is not a recoverable mistake.
        let rc = sqlite3_open_v2(path, &db, SQLITE_OPEN_READONLY, nil)
        guard rc == SQLITE_OK else {
            let msg = String(cString: sqlite3_errmsg(db))
            sqlite3_close(db)
            db = nil
            throw Fail(msg.contains("authorization denied") ? "FDA_DENIED" : "sqlite: \(msg)")
        }
        // Messages.app writes this database continuously. A WAL reader can still
        // meet SQLITE_BUSY, so wait rather than fail the command.
        sqlite3_busy_timeout(db, 2_000)
    }

    /// Only SQLITE_DONE means the statement finished. Treating every non-ROW
    /// result as success turns SQLITE_BUSY, I/O errors, and corruption into
    /// short results with exit code 0.
    private func finish(_ rc: Int32) throws {
        guard rc == SQLITE_DONE else {
            throw Fail("sqlite step: \(String(cString: sqlite3_errmsg(db)))")
        }
    }

    deinit { if db != nil { sqlite3_close(db) } }

    func query(_ sql: String, _ binds: [String] = [], limit: Int) throws -> [Row] {
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else {
            throw Fail("sqlite prepare: \(String(cString: sqlite3_errmsg(db)))")
        }
        defer { sqlite3_finalize(stmt) }
        for (i, v) in binds.enumerated() {
            sqlite3_bind_text(stmt, Int32(i + 1), v, -1, SQLITE_TRANSIENT)
        }
        sqlite3_bind_int(stmt, Int32(binds.count + 1), Int32(limit))

        var out: [Row] = []
        var rc = sqlite3_step(stmt)
        while rc == SQLITE_ROW {
            var body = messageBody(text(stmt, 4), bytes(stmt, 5))
            if body.isEmpty { body = "[no text — attachment or undecodable]" }
            out.append(Row(date: appleDate(sqlite3_column_int64(stmt, 0)),
                           fromMe: sqlite3_column_int(stmt, 1) == 1,
                           who: text(stmt, 2) ?? "unknown",
                           chat: text(stmt, 3) ?? "",
                           body: body))
            rc = sqlite3_step(stmt)
        }
        try finish(rc)
        return out
    }

    /// Attachments — images, screenshots, video, files. `filename` is stored
    /// with a literal `~` prefix, so it needs expanding before the path is real.
    func attachments(imagesOnly: Bool, who: String?, limit: Int) throws -> [Attach] {
        var sql = """
        select a.created_date, coalesce(h.id, 'me'), m.is_from_me,
               coalesce(a.mime_type, a.uti, 'unknown'),
               coalesce(a.transfer_name, ''), a.total_bytes, a.filename
        from attachment a
        join message_attachment_join maj on maj.attachment_id = a.ROWID
        join message m on m.ROWID = maj.message_id
        left join handle h on h.ROWID = m.handle_id
        where a.filename is not null
        """
        var binds: [String] = []
        if imagesOnly { sql += " and (a.mime_type like 'image/%' or a.uti like '%image%')" }
        if let w = who, !w.isEmpty {
            sql += " and h.id like ? escape '\\'"
            binds.append(likeContains(w))
        }
        sql += " order by a.created_date desc limit ?"

        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else {
            throw Fail("sqlite prepare: \(String(cString: sqlite3_errmsg(db)))")
        }
        defer { sqlite3_finalize(stmt) }
        for (i, v) in binds.enumerated() {
            sqlite3_bind_text(stmt, Int32(i + 1), v, -1, SQLITE_TRANSIENT)
        }
        sqlite3_bind_int(stmt, Int32(binds.count + 1), Int32(limit))

        var out: [Attach] = []
        var rc = sqlite3_step(stmt)
        while rc == SQLITE_ROW {
            let path = NSString(string: text(stmt, 6) ?? "").expandingTildeInPath
            out.append(Attach(date: appleDate(sqlite3_column_int64(stmt, 0)),
                              who: text(stmt, 1) ?? "unknown",
                              fromMe: sqlite3_column_int(stmt, 2) == 1,
                              mime: text(stmt, 3) ?? "unknown",
                              name: text(stmt, 4) ?? "",
                              bytes: sqlite3_column_int64(stmt, 5),
                              path: path,
                              onDisk: FileManager.default.fileExists(atPath: path)))
            rc = sqlite3_step(stmt)
        }
        try finish(rc)
        return out
    }

    /// Decode-accuracy check: replays `attributedBody` for rows that also carry
    /// a plain `text` value, so the decoder can be scored against ground truth.
    ///
    /// Those rows are not the population that matters — decoding only matters
    /// where `text` is NULL, and there no ground truth exists. So this also
    /// reports a bare decode RATE over that blind set. A high accuracy with a
    /// low blind rate means the decoder is quietly failing where it counts.
    func selftest(sample: Int) throws -> (checked: Int, matched: Int, failed: [String],
                                          blind: Int, blindOK: Int, recovered: Int) {
        var checked = 0, matched = 0, blind = 0, blindOK = 0, recovered = 0
        var failed: [String] = []

        try scan("""
            select text, attributedBody from message
            where text is not null and text != '' and attributedBody is not null
            order by date desc limit ?
            """, sample) { stmt in
            guard let truth = self.text(stmt, 0), let blob = self.bytes(stmt, 1) else { return }
            checked += 1
            if decodeAttributedBody(blob) == truth { matched += 1 }
            else if failed.count < 3 { failed.append(String(truth.prefix(60))) }
        }

        try scan("""
            select attributedBody from message
            where (text is null or text = '') and attributedBody is not null
            order by date desc limit ?
            """, sample) { stmt in
            guard let blob = self.bytes(stmt, 0) else { return }
            blind += 1
            if let s = decodeAttributedBody(blob), !s.isEmpty { blindOK += 1 }
            else if longestPrintableRun(blob) != nil { recovered += 1 }
        }

        return (checked, matched, failed, blind, blindOK, recovered)
    }

    private func scan(_ sql: String, _ limit: Int, _ each: (OpaquePointer?) -> Void) throws {
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else {
            throw Fail("sqlite prepare: \(String(cString: sqlite3_errmsg(db)))")
        }
        defer { sqlite3_finalize(stmt) }
        sqlite3_bind_int(stmt, 1, Int32(limit))
        var rc = sqlite3_step(stmt)
        while rc == SQLITE_ROW { each(stmt); rc = sqlite3_step(stmt) }
        try finish(rc)
    }

    private func text(_ s: OpaquePointer?, _ i: Int32) -> String? {
        guard let c = sqlite3_column_text(s, i) else { return nil }
        return String(cString: c)
    }

    private func bytes(_ s: OpaquePointer?, _ i: Int32) -> [UInt8]? {
        guard let p = sqlite3_column_blob(s, i) else { return nil }
        let n = Int(sqlite3_column_bytes(s, i))
        guard n > 0 else { return nil }
        return Array(UnsafeRawBufferPointer(start: p, count: n))
    }
}

/// `handle.id` is a phone number or email; `chat.display_name` is set only for
/// named group chats, so fall back to `chat_identifier`.
let baseSelect = """
select m.date, m.is_from_me,
       coalesce(h.id, 'me'),
       coalesce(nullif(c.display_name, ''), c.chat_identifier, ''),
       m.text, m.attributedBody
from message m
left join handle h on h.ROWID = m.handle_id
left join chat_message_join cmj on cmj.message_id = m.ROWID
left join chat c on c.ROWID = cmj.chat_id
"""

// MARK: - options

/// Every limit reaches SQLite through `sqlite3_bind_int`, which takes an Int32.
/// An out-of-range `-n` used to overflow that conversion and trap the process —
/// and since the daemon runs the same code, one client request killed it.
let maxLimit = 100_000

struct Opts {
    var json = false, pathsOnly = false, onlyImages = false, makePreview = false
    var limit = 0
    var dbPath = NSString(string: "~/Library/Messages/chat.db").expandingTildeInPath
    var socket = defaultSocket
    var noDaemon = false
    /// Reported when the command runs, so a bad flag is an error and not a trap.
    var argError: String?
}

func parseArgs(_ argv: [String]) -> (String, String, Opts) {
    var o = Opts()
    var pos: [String] = []
    var i = 0
    while i < argv.count {
        switch argv[i] {
        case "--json": o.json = true
        case "--paths": o.pathsOnly = true
        case "--images": o.onlyImages = true
        case "--preview": o.makePreview = true; o.pathsOnly = true
        case "--no-daemon": o.noDaemon = true
        case "-n", "--limit":
            i += 1
            let raw = i < argv.count ? argv[i] : ""
            if let v = Int(raw), v > 0, v <= maxLimit {
                o.limit = v
            } else {
                o.argError = "-n takes a whole number from 1 to \(maxLimit) (got \"\(raw)\")"
            }
        case "--db": i += 1; if i < argv.count { o.dbPath = argv[i] }
        case "--socket": i += 1; if i < argv.count { o.socket = argv[i] }
        default: pos.append(argv[i])
        }
        i += 1
    }
    return (pos.first ?? "", pos.dropFirst().joined(separator: " "), o)
}

/// `%` and `_` are LIKE wildcards. Searching for "50%" must mean the literal
/// text, so escape them and pair every pattern with `ESCAPE '\'`.
func likeContains(_ value: String) -> String {
    var s = value.replacingOccurrences(of: "\\", with: "\\\\")
    s = s.replacingOccurrences(of: "%", with: "\\%")
    s = s.replacingOccurrences(of: "_", with: "\\_")
    return "%\(s)%"
}

// MARK: - command dispatch
//
// Returns text instead of printing, so the same code path serves a local
// invocation and a socket request.

func runCommand(_ cmd: String, _ arg: String, _ o: Opts) throws -> String {
    if let bad = o.argError { throw Fail(bad) }
    let db = try ChatDB(path: o.dbPath)
    var out = ""

    func renderRows(_ rows: [Row]) {
        if o.json {
            let objs = rows.map { ["date": iso.string(from: $0.date), "from_me": $0.fromMe,
                                   "who": $0.who, "chat": $0.chat, "text": $0.body] as [String: Any] }
            let d = try! JSONSerialization.data(withJSONObject: objs, options: [.prettyPrinted])
            out = String(data: d, encoding: .utf8)!
            return
        }
        if rows.isEmpty { out = "no messages"; return }
        for r in rows.reversed() {
            let who = r.fromMe ? "me" : r.who
            let flat = r.body.replacingOccurrences(of: "\n", with: " ⏎ ")
            out += "\(iso.string(from: r.date))  \(r.fromMe ? "→" : "←") \(who.padding(toLength: 20, withPad: " ", startingAt: 0))  \(flat)\n"
        }
    }

    switch cmd {
    case "recent":
        renderRows(try db.query(baseSelect + " order by m.date desc limit ?",
                                limit: o.limit == 0 ? 20 : o.limit))

    case "thread":
        guard !arg.isEmpty else { throw Fail("thread needs a name, number, email, or contacts.json alias") }
        let p = likeContains(resolveHandle(arg))
        renderRows(try db.query(baseSelect + """
             where h.id like ? escape '\\' or c.display_name like ? escape '\\'
                or c.chat_identifier like ? escape '\\'
             order by m.date desc limit ?
            """, [p, p, p], limit: o.limit == 0 ? 40 : o.limit))

    case "search":
        guard !arg.isEmpty else { throw Fail("search needs text") }
        // attributedBody is a blob; LIKE against it catches the UTF-8 payload
        // inline, which keeps body-only messages findable.
        let q = likeContains(arg)
        renderRows(try db.query(baseSelect + """
             where m.text like ? escape '\\'
                or cast(m.attributedBody as text) like ? escape '\\'
             order by m.date desc limit ?
            """, [q, q], limit: o.limit == 0 ? 20 : o.limit))

    case "who":
        // Native rather than delegated to the helper, so it reaches the daemon and
        // works from tmux and cron like every other read.
        let rows = try db.query("""
            select max(m.date), 0, h.id, cast(count(*) as text) || ' messages', '', null
            from message m join handle h on h.ROWID = m.handle_id
            group by h.id order by count(*) desc limit ?
            """, limit: o.limit == 0 ? 30 : o.limit)
        if o.json {
            let objs = rows.map { ["handle": $0.who, "summary": $0.chat,
                                   "last": iso.string(from: $0.date)] as [String: Any] }
            let d = try! JSONSerialization.data(withJSONObject: objs, options: [.prettyPrinted])
            out = String(data: d, encoding: .utf8)!
        } else {
            for r in rows {
                out += "\(r.who.padding(toLength: 30, withPad: " ", startingAt: 0)) \(r.chat.padding(toLength: 16, withPad: " ", startingAt: 0)) last \(iso.string(from: r.date))\n"
            }
        }

    case "contacts":
        let c = loadContacts()
        if c.isEmpty {
            out = "no aliases. create \(contactsPath):\n  {\"wife\": \"+15551234567\"}\n"
        } else {
            for (k, v) in c.sorted(by: { $0.key < $1.key }) {
                out += "\(k.padding(toLength: 16, withPad: " ", startingAt: 0)) \(v)\n"
            }
        }

    case "chats":
        let rows = try db.query("""
            select max(m.date), 0,
                   coalesce(nullif(c.display_name,''), c.chat_identifier),
                   cast(count(m.ROWID) as text) || ' messages', '', null
            from chat c
            join chat_message_join cmj on cmj.chat_id = c.ROWID
            join message m on m.ROWID = cmj.message_id
            group by c.ROWID order by max(m.date) desc limit ?
            """, limit: o.limit == 0 ? 20 : o.limit)
        for r in rows.reversed() {
            out += "\(iso.string(from: r.date))  \(r.who.padding(toLength: 34, withPad: " ", startingAt: 0))  \(r.chat)\n"
        }

    case "attachments", "images":
        let rows = try db.attachments(imagesOnly: cmd == "images" || o.onlyImages,
                                      who: arg.isEmpty ? nil : resolveHandle(arg),
                                      limit: o.limit == 0 ? 20 : o.limit)
        if o.pathsOnly {
            for r in rows.reversed() where r.onDisk {
                out += (o.makePreview ? (preview(r.path) ?? r.path) : r.path) + "\n"
            }
        } else if o.json {
            let objs = rows.map { ["date": iso.string(from: $0.date), "who": $0.who,
                                   "from_me": $0.fromMe, "mime": $0.mime, "name": $0.name,
                                   "bytes": $0.bytes, "path": $0.path,
                                   "on_disk": $0.onDisk] as [String: Any] }
            let d = try! JSONSerialization.data(withJSONObject: objs, options: [.prettyPrinted])
            out = String(data: d, encoding: .utf8)!
        } else if rows.isEmpty {
            out = "no attachments"
        } else {
            for r in rows.reversed() {
                let who = r.fromMe ? "me" : r.who
                out += "\(iso.string(from: r.date)) \(r.onDisk ? " " : "!") \(who.padding(toLength: 20, withPad: " ", startingAt: 0)) \(r.mime.padding(toLength: 16, withPad: " ", startingAt: 0)) \(humanBytes(r.bytes).padding(toLength: 8, withPad: " ", startingAt: 0)) \(r.path)\n"
            }
            let missing = rows.filter { !$0.onDisk }.count
            if missing > 0 { out += "\n! = \(missing) pruned from disk (row survives, file does not)\n" }
        }

    case "selftest":
        let r = try db.selftest(sample: o.limit == 0 ? 500 : o.limit)
        let acc = r.checked == 0 ? 0 : Double(r.matched) / Double(r.checked) * 100
        let rate = r.blind == 0 ? 0 : Double(r.blindOK) / Double(r.blind) * 100
        out = """
        accuracy   : \(r.matched)/\(r.checked) exact (\(String(format: "%.1f", acc))%) \
        — rows with a plain `text` to compare against
        decode rate: \(r.blindOK)/\(r.blind) (\(String(format: "%.1f", rate))%) \
        — rows where `text` is NULL and the decoder is the only path
        recovered  : \(r.recovered) more via the byte-scan fallback \
        — a layout change degrades output, it never fakes an empty message

        """
        for f in r.failed { out += "  missed: \(f)…\n" }
        // Accuracy is the only assertable number; the blind set has no ground
        // truth, so a low rate there is a warning to a human, not a failure.
        if r.matched != r.checked { throw Fail(out) }
        if rate < 95 { out += "\nWARNING: decode rate below 95% on the blind set\n" }

    default:
        throw Fail("unknown command: \(cmd)")
    }
    return out
}

// MARK: - unix socket

func makeSockaddr(_ path: String) throws -> sockaddr_un {
    var addr = sockaddr_un()
    addr.sun_family = sa_family_t(AF_UNIX)
    let b = Array(path.utf8)
    guard b.count < MemoryLayout.size(ofValue: addr.sun_path) else {
        throw Fail("socket path too long: \(path)")
    }
    withUnsafeMutablePointer(to: &addr.sun_path) {
        $0.withMemoryRebound(to: CChar.self, capacity: b.count + 1) { c in
            for (i, byte) in b.enumerated() { c[i] = CChar(bitPattern: byte) }
            c[b.count] = 0
        }
    }
    return addr
}

/// A request is one JSON line. `maxRequest` bounds it so a client cannot make
/// the daemon allocate without limit.
let maxRequest = 64 * 1024

func readAll(_ fd: Int32, untilNewline: Bool, cap: Int = 8 * 1024 * 1024) -> Data {
    var data = Data()
    var buf = [UInt8](repeating: 0, count: 8192)
    while data.count < cap {
        let n = read(fd, &buf, min(buf.count, cap - data.count))
        if n <= 0 { break }  // EOF, or a timeout set via SO_RCVTIMEO
        data.append(contentsOf: buf[0 ..< n])
        if untilNewline, let nl = data.firstIndex(of: 0x0A) {
            return data.prefix(upTo: nl)  // discard anything after the frame
        }
    }
    return data
}

func writeAll(_ fd: Int32, _ data: Data) {
    var off = 0
    data.withUnsafeBytes { (raw: UnsafeRawBufferPointer) in
        while off < data.count {
            let n = write(fd, raw.baseAddress!.advanced(by: off), data.count - off)
            if n <= 0 { break }
            off += n
        }
    }
}

/// Daemon mode. launchd starts this directly, so this process is its own
/// responsible process and its FDA grant applies. Clients send argv as a JSON
/// array and get back `{code, out}`.
func serve(_ o: Opts) throws {
    // A client that hangs up mid-response used to kill the daemon outright:
    // write() raised SIGPIPE, whose default action is termination. Measured
    // 2026-08-12 — one disconnecting client took the process down. Ignore it and
    // let write() return EPIPE instead.
    signal(SIGPIPE, SIG_IGN)

    let dir = (o.socket as NSString).deletingLastPathComponent
    try? FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true,
                                             attributes: [.posixPermissions: 0o700])

    // Hold an advisory lock for the daemon's lifetime, so only the owner ever
    // unlinks the socket. Without it a second daemon removes a live pathname and
    // the first is left running but unreachable.
    let lockFD = open(o.socket + ".lock", O_CREAT | O_RDWR, mode_t(0o600))
    guard lockFD >= 0 else { throw Fail("open lock: \(String(cString: strerror(errno)))") }
    guard flock(lockFD, LOCK_EX | LOCK_NB) == 0 else {
        close(lockFD)
        throw Fail("another imsg daemon already holds \(o.socket)")
    }
    guard unlink(o.socket) == 0 || errno == ENOENT else {
        throw Fail("unlink(): \(String(cString: strerror(errno)))")
    }

    let fd = socket(AF_UNIX, SOCK_STREAM, 0)
    guard fd >= 0 else { throw Fail("socket(): \(String(cString: strerror(errno)))") }
    var addr = try makeSockaddr(o.socket)
    let ok = withUnsafePointer(to: &addr) {
        $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
            bind(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
        }
    }
    guard ok == 0 else { throw Fail("bind(): \(String(cString: strerror(errno)))") }
    // Owner-only. Any process running as this user can query the daemon, which
    // is the same boundary as the user's own shell already having access.
    chmod(o.socket, 0o600)
    guard listen(fd, 16) == 0 else { throw Fail("listen(): \(String(cString: strerror(errno)))") }

    FileHandle.standardError.write("imsgd listening on \(o.socket)\n".data(using: .utf8)!)

    while true {
        let cfd = accept(fd, nil, nil)
        if cfd < 0 { continue }

        // The loop is single-threaded, so one silent client must not be able to
        // stall it forever. A timeout makes read() and write() return instead.
        var tv = timeval(tv_sec: 5, tv_usec: 0)
        setsockopt(cfd, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
        setsockopt(cfd, SOL_SOCKET, SO_SNDTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))

        let req = readAll(cfd, untilNewline: true, cap: maxRequest)
        var code = 0
        var body = ""
        if let argv = (try? JSONSerialization.jsonObject(with: req)) as? [String] {
            // The client's --socket/--no-daemon flags are irrelevant here; the
            // daemon always reads the database directly.
            let (cmd, arg, copts) = parseArgs(argv)
            do { body = try runCommand(cmd, arg, copts) }
            catch let e as Fail { code = 1; body = e.msg }
            catch { code = 1; body = "\(error)" }
        } else {
            code = 2; body = "malformed request"
        }
        let resp = try? JSONSerialization.data(withJSONObject: ["code": code, "out": body])
        writeAll(cfd, resp ?? Data())
        close(cfd)
    }
}

/// Client fallback. Returns nil when no daemon is reachable.
func askDaemon(_ argv: [String], socketPath: String) -> (Int, String)? {
    guard FileManager.default.fileExists(atPath: socketPath) else { return nil }
    let fd = socket(AF_UNIX, SOCK_STREAM, 0)
    guard fd >= 0 else { return nil }
    defer { close(fd) }
    guard var addr = try? makeSockaddr(socketPath) else { return nil }
    let ok = withUnsafePointer(to: &addr) {
        $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
            connect(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
        }
    }
    guard ok == 0 else { return nil }

    guard var req = try? JSONSerialization.data(withJSONObject: argv) else { return nil }
    req.append(0x0A)
    writeAll(fd, req)
    shutdown(fd, SHUT_WR)

    let resp = readAll(fd, untilNewline: false)
    guard let obj = (try? JSONSerialization.jsonObject(with: resp)) as? [String: Any],
          let code = obj["code"] as? Int, let out = obj["out"] as? String else { return nil }
    return (code, out)
}

// MARK: - LaunchAgent

func agentPlistPath() -> String {
    NSString(string: "~/Library/LaunchAgents/\(agentLabel).plist").expandingTildeInPath
}

func installAgent(_ o: Opts) throws {
    let exe = selfPath
    try? FileManager.default.createDirectory(atPath: daemonLogDir, withIntermediateDirectories: true,
                                             attributes: [.posixPermissions: 0o700])
    let plist: [String: Any] = [
        "Label": agentLabel,
        "ProgramArguments": [exe, "serve", "--socket", o.socket],
        "RunAtLoad": true,
        "KeepAlive": true,
        "StandardErrorPath": daemonLogPath,
        "StandardOutPath": daemonLogPath,
    ]
    let dir = (agentPlistPath() as NSString).deletingLastPathComponent
    try? FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
    let data = try PropertyListSerialization.data(fromPropertyList: plist, format: .xml, options: 0)
    try data.write(to: URL(fileURLWithPath: agentPlistPath()))

    let uid = getuid()
    _ = shell(["/bin/launchctl", "bootout", "gui/\(uid)/\(agentLabel)"])
    let r = shell(["/bin/launchctl", "bootstrap", "gui/\(uid)", agentPlistPath()])
    guard r.code == 0 else {
        throw Fail("launchctl bootstrap failed: \(r.out)\nplist: \(agentPlistPath())")
    }
    print("installed \(agentLabel)")
    print("  plist  : \(agentPlistPath())")
    print("  binary : \(exe)")
    print("  socket : \(o.socket)")
    print("  log    : \(daemonLogPath)")
    print("\nGrant Full Disk Access to the binary above, then: imsg doctor")
}

func uninstallAgent() {
    _ = shell(["/bin/launchctl", "bootout", "gui/\(getuid())/\(agentLabel)"])
    try? FileManager.default.removeItem(atPath: agentPlistPath())
    print("removed \(agentLabel)")
}

@discardableResult
func shell(_ argv: [String]) -> (code: Int32, out: String) {
    let p = Process()
    p.executableURL = URL(fileURLWithPath: argv[0])
    p.arguments = Array(argv.dropFirst())
    let pipe = Pipe()
    p.standardOutput = pipe
    p.standardError = pipe
    do { try p.run() } catch { return (1, "\(error)") }
    let d = pipe.fileHandleForReading.readDataToEndOfFile()
    p.waitUntilExit()
    return (p.terminationStatus, String(data: d, encoding: .utf8) ?? "")
}

/// Reports which access path is live, so a failure says why rather than just
/// failing. Direct and daemon are checked independently.
/// Parses macOS `ps -o etime=`, which is [[dd-]hh:]mm:ss. There is no `etimes`
/// on this platform.
func elapsedSeconds(_ raw: String) -> Double? {
    var s = raw.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !s.isEmpty else { return nil }
    var days = 0.0
    if let dash = s.firstIndex(of: "-") {
        days = Double(s[s.startIndex ..< dash]) ?? 0
        s = String(s[s.index(after: dash)...])
    }
    let parts = s.split(separator: ":").compactMap { Double($0) }
    guard !parts.isEmpty else { return nil }
    let hms = parts.reduce(0.0) { $0 * 60 + $1 }
    return days * 86400 + hms
}

func doctor(_ o: Opts) {
    print("binary  : \(selfPath)")
    print("database: \(o.dbPath)")

    var direct = false
    do { _ = try ChatDB(path: o.dbPath); direct = true } catch {}
    print("direct  : \(direct ? "OK — this process may read chat.db" : "denied — no FDA for the responsible process")")

    if let (code, _) = askDaemon(["recent", "-n", "1"], socketPath: o.socket) {
        print("daemon  : \(code == 0 ? "OK" : "reachable but erroring") at \(o.socket)")
    } else {
        print("daemon  : not reachable at \(o.socket)")
    }

    let loaded = shell(["/bin/launchctl", "print", "gui/\(getuid())/\(agentLabel)"]).code == 0
    print("agent   : \(loaded ? "loaded" : "not loaded")  (\(agentPlistPath()))")

    // The plist stores an absolute path. Moving the repo, renaming it, or
    // rebuilding elsewhere leaves the agent pointing at a binary that is stale
    // or gone — and the symptom is a daemon that answers with old behaviour, or
    // not at all. Compare rather than assume.
    var plistStale = false
    if let d = FileManager.default.contents(atPath: agentPlistPath()),
       let pl = try? PropertyListSerialization.propertyList(from: d, format: nil) as? [String: Any],
       let argv = pl["ProgramArguments"] as? [String], let want = argv.first {
        if want != selfPath {
            plistStale = true
            print("        ! agent points at \(want)")
            print("          but this binary is \(selfPath)")
        }
    } else if loaded {
        print("        ! plist unreadable")
    }

    // A rebuild in place leaves the plist path correct while the RUNNING daemon
    // still holds the previous binary — the most common staleness and the one a
    // path comparison cannot see. Compare the daemon's uptime against how long
    // ago the binary was written instead.
    var daemonStale = false
    let info = shell(["/bin/launchctl", "print", "gui/\(getuid())/\(agentLabel)"]).out
    if let pidLine = info.split(separator: "\n").first(where: { $0.contains("pid = ") }),
       let pid = pidLine.split(separator: "=").last.map({ $0.trimmingCharacters(in: .whitespaces) }),
       let uptime = elapsedSeconds(shell(["/bin/ps", "-o", "etime=", "-p", pid]).out),
       let attrs = try? FileManager.default.attributesOfItem(atPath: selfPath),
       let mtime = attrs[.modificationDate] as? Date {
        let binaryAge = Date().timeIntervalSince(mtime)
        if binaryAge < uptime - 5 {
            daemonStale = true
            print("        ! daemon started \(Int(uptime))s ago but the binary was rebuilt \(Int(binaryAge))s ago")
            print("          the running daemon is the OLD build")
        }
    }

    print("aliases : \(loadContacts().isEmpty ? "none (\(contactsPath))" : "\(loadContacts().count) in contacts.json")")

    let daemonUp = askDaemon(["recent", "-n", "1"], socketPath: o.socket) != nil
    if plistStale || daemonStale || (loaded && !daemonUp) {
        print("\nRun: imsg install-agent   — re-points the agent at this binary and restarts it.")
        print("Needed after a reboot that did not restore it, after moving or renaming")
        print("this directory, and after every rebuild of imsg.")
    }
    if !direct && !daemonUp {
        print("\nNo working path at all. Grant Full Disk Access to:")
        print("  \(selfPath)")
        print("then: imsg install-agent")
        print("\nIf this appeared with no change on your side, a device-management")
        print("policy may have revoked the grant — re-granting is the fix.")
    }
}

// MARK: - main

let usage = """
imsg — read-only iMessage reader

  imsg recent [-n 20]            most recent messages
  imsg thread <who> [-n 40]      messages with a handle, contact, or chat name
  imsg search <text> [-n 20]     substring search across all messages
  imsg chats [-n 20]             conversations by most recent activity
  imsg attachments [who]         images, screenshots, video, files
  imsg images [who]              attachments, images only
  imsg selftest [-n 500]         score the attributedBody decoder

  imsg send --to <handle> "text"     send 1:1   (dry-run without --yes)
  imsg send --chat <name> "text"     send group (dry-run without --yes)
  imsg who [--min N]                 handles by message volume
  imsg wa <export.txt> [term]        search a WhatsApp export

  imsg contacts                  aliases from contacts.json (gitignored)
  imsg doctor                    which access path works, and why
  imsg install-agent             install the LaunchAgent (needed for tmux/cron)
  imsg uninstall-agent           remove it
  imsg serve                     run the daemon in the foreground

  --json      machine-readable        --paths     bare file paths
  --preview   downscaled JPEGs        --images    images only
  -n N        limit                   --db PATH   another database
  --no-daemon never fall back to the daemon (for testing)

Reads go direct when this process may open chat.db, and fall back to the
LaunchAgent otherwise. `imsg doctor` says which is in play.
"""

let (cmd, arg, opts) = parseArgs(Array(CommandLine.arguments.dropFirst()))

switch cmd {
case "", "-h", "--help", "help":
    print(usage)
    exit(cmd.isEmpty ? 2 : 0)

case "serve":
    do { try serve(opts) }
    catch let e as Fail { FileHandle.standardError.write("imsgd: \(e.msg)\n".data(using: .utf8)!); exit(1) }
    catch { exit(1) }

case "install-agent":
    do { try installAgent(opts) } catch let e as Fail {
        FileHandle.standardError.write("imsg: \(e.msg)\n".data(using: .utf8)!); exit(1)
    } catch { exit(1) }

case "uninstall-agent":
    uninstallAgent()

case "doctor":
    doctor(opts)

case "send", "wa":
    // Handed to imsg-helper (Go, go/ beside this file), which
    // owns these. `send` in particular carries three guardrails worth more than a Swift
    // rewrite: the mandatory (from ai) stamp at a single chokepoint, dry-run by default,
    // and a read-back from chat.db afterwards because AppleScript reports success on silent
    // delivery failures.
    let py = selfDir + "/imsg-helper"
    guard FileManager.default.fileExists(atPath: py) else {
        FileHandle.standardError.write("imsg: \(cmd) needs imsg-helper beside the binary (looked in \(selfDir))\n".data(using: .utf8)!)
        exit(1)
    }
    // Expand a contacts.json alias in --to / --chat before handing off, so
    // `imsg send --to wife` works even though the helper knows nothing about it.
    var fwd = Array(CommandLine.arguments.dropFirst())
    for i in fwd.indices where (fwd[i] == "--to" || fwd[i] == "--chat") && i + 1 < fwd.count {
        fwd[i + 1] = resolveHandle(fwd[i + 1])
    }
    let p = Process()
    p.executableURL = URL(fileURLWithPath: py)
    p.arguments = fwd
    do { try p.run() } catch {
        FileHandle.standardError.write("imsg: cannot run \(py): \(error)\n".data(using: .utf8)!)
        exit(1)
    }
    p.waitUntilExit()
    exit(p.terminationStatus)

default:
    // Direct read first. On an FDA refusal, hand the same argv to the daemon —
    // it is launchd-spawned, so its own grant applies where ours does not.
    do {
        let out = try runCommand(cmd, arg, opts)
        print(out, terminator: out.hasSuffix("\n") || out.isEmpty ? "" : "\n")
    } catch let e as Fail where e.msg == "FDA_DENIED" && !opts.noDaemon {
        guard let (code, body) = askDaemon(Array(CommandLine.arguments.dropFirst()),
                                           socketPath: opts.socket) else {
            FileHandle.standardError.write("""
            imsg: cannot read \(opts.dbPath) — no Full Disk Access, and no daemon at \(opts.socket)

            Run `imsg doctor` for the details, or `imsg install-agent` to set up
            the LaunchAgent that makes this work from tmux and cron.

            """.data(using: .utf8)!)
            exit(1)
        }
        if code == 0 {
            print(body, terminator: body.hasSuffix("\n") || body.isEmpty ? "" : "\n")
        } else {
            FileHandle.standardError.write("imsg: \(body)\n".data(using: .utf8)!)
            exit(Int32(code))
        }
    } catch let e as Fail {
        // FDA_DENIED is an internal sentinel; never show it to a person.
        let msg = e.msg == "FDA_DENIED"
            ? "no Full Disk Access for the responsible process, and --no-daemon was set"
            : e.msg
        FileHandle.standardError.write("imsg: \(msg)\n".data(using: .utf8)!)
        exit(1)
    } catch {
        FileHandle.standardError.write("imsg: \(error)\n".data(using: .utf8)!)
        exit(1)
    }
}
