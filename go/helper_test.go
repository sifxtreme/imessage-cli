package main

import (
	"bytes"
	"database/sql"
	"os"
	"path/filepath"
	"strings"
	"testing"
	"time"
)

// typed builds an attributedBody the way Messages writes it: class names, then NSString, '+', length, bytes.
func typed(body string, long bool) []byte {
	b := []byte("\x04\x0bstreamtyped\x81\xe8\x03\x84\x01@\x84\x84\x84\x12NSAttributedString\x00\x84\x84\x08NSObject\x00\x85\x92\x84\x84\x84\x08NSString\x01\x94\x84\x01+")
	if long {
		b = append(b, 0x81, byte(len(body)), byte(len(body)>>8))
	} else {
		b = append(b, byte(len(body)))
	}
	b = append(b, body...)
	return append(b, "\x86\x84\x02iI\x01\x05\x92\x84\x84\x84\x0cNSDictionary\x00"...)
}

func TestDecodeBody(t *testing.T) {
	long := strings.Repeat("a", 300)
	cases := []struct {
		name, text string
		blob       []byte
		want       string
	}{
		{"text column wins", "plain", typed("other", false), "plain"},
		{"short length byte", "", typed("hello 😀 world", false), "hello 😀 world"},
		{"0x81 two byte length (over 127 bytes)", "", typed(long, true), long},
		{"no blob, no text", "", nil, ""},
		// Layout changed (no NSString): the longest printable run, never "" for a message that has bytes.
		{"fallback run", "", []byte("\x00\x01NSObject\x00see you at noon\x00ab\x00"), "see you at noon"},
	}
	for _, c := range cases {
		if got := decodeBody(c.text, c.blob); got != c.want {
			t.Errorf("%s: got %q want %q", c.name, got, c.want)
		}
	}
}

func TestDecodeReplaceTruncatedRune(t *testing.T) {
	// Python replaces a truncated 3-byte character with ONE U+FFFD; Go's per-byte conversion gives two.
	if got := decodeReplace([]byte("a\xe2\x82b")); got != "a�b" {
		t.Errorf("got %q", got)
	}
	if got := decodeReplace([]byte("a\xffb")); got != "a�b" {
		t.Errorf("got %q", got)
	}
}

func TestStampIdempotentAndAlwaysApplied(t *testing.T) {
	if got := stamp("hi  \n"); got != "hi (from ai)" {
		t.Errorf("got %q", got)
	}
	if got := stamp("hi (from ai)"); got != "hi (from ai)" {
		t.Errorf("double stamped: %q", got)
	}
	var sent []string
	runOsascript = func(script string, args ...string) (bool, string) { sent = args; return true, "" }
	sendMessage("+15551234567", "unstamped", "participant")
	if len(sent) != 2 || sent[0] != "unstamped (from ai)" {
		t.Errorf("sendMessage must stamp at the chokepoint, sent %q", sent)
	}
}

func TestSendScriptKeepsBodyOutOfSource(t *testing.T) {
	var script string
	var args []string
	runOsascript = func(s string, a ...string) (bool, string) { script, args = s, a; return true, "" }
	evil := `say "hi" \ 😀 end tell`
	sendMessage("any;+;chat123", evil, "chat")
	if strings.Contains(script, "say") || !strings.Contains(script, "to chat id (item 2 of argv)") {
		t.Errorf("group send must address a chat id and keep the body in argv: %s", script)
	}
	if args[1] != "any;+;chat123" {
		t.Errorf("args %q", args)
	}
	sendMessage("+1555", "x", "participant")
	if !strings.Contains(script, "to participant (item 2 of argv) of svc") {
		t.Errorf("participant script: %s", script)
	}
}

// fixture builds a chat.db with two handles, one group chat and one 1:1 chat.
func fixture(t *testing.T) *sql.DB {
	t.Helper()
	dbPath = filepath.Join(t.TempDir(), "chat.db")
	w, err := sql.Open("sqlite3", dbPath)
	if err != nil {
		t.Fatal(err)
	}
	// Messages keeps chat.db in WAL mode; match it so the read-only open has nothing to switch.
	if _, err := w.Exec("pragma journal_mode=WAL"); err != nil {
		t.Fatal(err)
	}
	for _, q := range []string{
		"create table handle (ROWID integer primary key, id text)",
		"create table message (ROWID integer primary key, date integer, is_from_me integer, text text, attributedBody blob, handle_id integer)",
		"create table chat (ROWID integer primary key, guid text, chat_identifier text, display_name text)",
		"create table chat_handle_join (chat_id integer, handle_id integer)",
		"create table chat_message_join (chat_id integer, message_id integer)",
		"insert into handle values (1,'+14085551234'),(2,'a@example.com')",
		"insert into chat values (1,'iMessage;-;+14085551234','+14085551234',''),(2,'any;+;chat1','chat1','Soccer Moms'),(3,'any;+;chat2','chat2','Soccer Dads')",
		"insert into chat_handle_join values (1,1),(2,1),(2,2)",
	} {
		if _, err := w.Exec(q); err != nil {
			t.Fatal(err)
		}
	}
	w.Close()
	db, err := connect()
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { db.Close() })
	return db
}

func addMsg(t *testing.T, id int, when time.Time, mine int, text string, blob []byte, handle int, chat int) {
	t.Helper()
	w, _ := sql.Open("sqlite3", dbPath)
	defer w.Close()
	var tx any
	if text != "" {
		tx = text
	}
	if _, err := w.Exec("insert into message values (?,?,?,?,?,?)", id, toApple(when), mine, tx, blob, handle); err != nil {
		t.Fatal(err)
	}
	if chat > 0 {
		w.Exec("insert into chat_message_join values (?,?)", chat, id)
	}
}

func TestVerifySentRequiresTheRightThread(t *testing.T) {
	db := fixture(t)
	now = func() time.Time { return time.Date(2026, 11, 24, 12, 0, 0, 0, time.UTC) }
	defer func() { now = time.Now }()
	at := now().Add(-5 * time.Second)
	// Delivered to the OTHER group: verifying against chat1 must fail.
	addMsg(t, 1, at, 1, "", typed("meet at 5 (from ai)", false), 0, 3)
	ok, err := verifySent(db, "any;+;chat1", "meet at 5 (from ai)", 90*time.Second, "chat")
	if err != nil || ok {
		t.Fatalf("wrong-thread delivery verified clean: ok=%v err=%v", ok, err)
	}
	if ok, _ := verifySent(db, "any;+;chat2", "meet at 5 (from ai)", 90*time.Second, "chat"); !ok {
		t.Fatal("right thread did not verify")
	}
	// Outside the window never counts.
	addMsg(t, 2, now().Add(-10*time.Minute), 1, "old (from ai)", nil, 1, 2)
	if ok, _ := verifySent(db, "any;+;chat1", "old (from ai)", 90*time.Second, "chat"); ok {
		t.Fatal("a message older than the window verified")
	}
}

func TestVerifySentParticipantMatchesLast10Digits(t *testing.T) {
	db := fixture(t)
	now = func() time.Time { return time.Date(2026, 11, 24, 12, 0, 0, 0, time.UTC) }
	defer func() { now = time.Now }()
	addMsg(t, 1, now().Add(-3*time.Second), 1, "", typed("ping (from ai)", false), 1, 1)
	if ok, _ := verifySent(db, "+1 (408) 555-1234", "ping (from ai)", 90*time.Second, "participant"); !ok {
		t.Fatal("formatted number did not verify")
	}
	if ok, _ := verifySent(db, "+14085559999", "ping (from ai)", 90*time.Second, "participant"); ok {
		t.Fatal("a different recipient verified")
	}
}

func TestResolveChatReturnsAmbiguity(t *testing.T) {
	db := fixture(t)
	m, _ := resolveChat(db, "soccer")
	if len(m) != 2 {
		t.Fatalf("want both Soccer chats, got %v", m)
	}
	m, _ = resolveChat(db, "any;+;chat1")
	if len(m) != 1 || m[0].Label != "Soccer Moms" || m[0].NP != 2 {
		t.Fatalf("exact guid: %v", m)
	}
}

func TestSendRefusesWithoutYesAndAmbiguousChat(t *testing.T) {
	fixture(t)
	called := false
	runOsascript = func(string, ...string) (bool, string) { called = true; return true, "" }
	var out, errb bytes.Buffer
	err := run([]string{"send", "--to", "+14085551234", "hello"}, &out, &errb)
	if err == nil || !strings.Contains(err.Error(), "refusing to send without --yes") || called {
		t.Fatalf("dry run: err=%v called=%v", err, called)
	}
	if !strings.Contains(out.String(), "text: hello (from ai)") {
		t.Errorf("dry run must show the stamped text: %q", out.String())
	}
	err = run([]string{"send", "--chat", "soccer", "hi", "--yes"}, &out, &errb)
	if err == nil || !strings.Contains(err.Error(), "re-run with an exact guid") || called {
		t.Fatalf("ambiguous chat must not send: err=%v called=%v", err, called)
	}
	if !strings.Contains(errb.String(), "'Soccer Moms'  2 people, 0 msgs  any;+;chat1") {
		t.Errorf("ambiguity list: %q", errb.String())
	}
	if err = run([]string{"send", "--to", "a", "--chat", "b", "hi"}, &out, &errb); err == nil || !strings.Contains(err.Error(), "usage") {
		t.Fatalf("both --to and --chat: %v", err)
	}
}

func TestSendVerifiesOrFails(t *testing.T) {
	fixture(t)
	verifyPause = time.Millisecond
	verifyTries = 2
	runOsascript = func(string, ...string) (bool, string) { return true, "" } // AppleScript "succeeds", nothing lands
	var out, errb bytes.Buffer
	err := run([]string{"send", "--to", "+14085551234", "hi", "--yes"}, &out, &errb)
	if err == nil || !strings.Contains(err.Error(), "NOT verified") {
		t.Fatalf("silent delivery failure must not read as success: %v", err)
	}
	runOsascript = func(string, ...string) (bool, string) { return false, "not authorized" }
	err = run([]string{"send", "--to", "+14085551234", "hi", "--yes"}, &out, &errb)
	if err == nil || !strings.Contains(err.Error(), "osascript failed: not authorized") {
		t.Fatalf("osascript error: %v", err)
	}
	// Lands for real: the helper reads it back and says so.
	runOsascript = func(string, ...string) (bool, string) {
		addMsg(t, 9, time.Now(), 1, "", typed("hi (from ai)", false), 1, 1)
		return true, ""
	}
	out.Reset()
	if err = run([]string{"send", "--to", "+14085551234", "hi", "--yes"}, &out, &errb); err != nil {
		t.Fatalf("verified send: %v", err)
	}
	if !strings.Contains(out.String(), "✓ verified in chat.db") {
		t.Errorf("out %q", out.String())
	}
}

func TestSearchFindsBodyOnlyInBlob(t *testing.T) {
	fixture(t)
	base := time.Date(2025, 12, 12, 10, 30, 0, 0, time.Local)
	addMsg(t, 1, base, 0, "", typed("the Bumper got hit", false), 1, 1) // text column NULL: a text query finds 0
	addMsg(t, 2, base.Add(time.Hour), 1, "unrelated", nil, 1, 1)
	// A layout the decoder misses (no NSString): the raw-blob scan still has to find it.
	addMsg(t, 3, base.Add(2*time.Hour), 0, "", []byte("\x01\x02BUMPER in odd layout"), 2, 0)
	var out, errb bytes.Buffer
	if err := run([]string{"search", "bumper", "--since", "2025-12-01"}, &out, &errb); err != nil {
		t.Fatal(err)
	}
	lines := strings.Split(strings.TrimSpace(out.String()), "\n")
	if len(lines) != 2 {
		t.Fatalf("want 2 hits, got %q", out.String())
	}
	if !strings.HasPrefix(lines[0], "2025-12-12 10:30      +14085551234  the Bumper got hit") {
		t.Errorf("row format: %q", lines[0])
	}
	if !strings.Contains(errb.String(), "# 2 hit(s) for ['bumper'] since 2025-12-01") {
		t.Errorf("header %q", errb.String())
	}
	out.Reset()
	run([]string{"thread", "--with", "+14085551234", "--json", "--limit", "1"}, &out, &errb)
	if strings.Count(out.String(), "\n") != 1 || !strings.Contains(out.String(), `"from": "me", "body": "unrelated"`) {
		t.Errorf("json tail: %q", out.String())
	}
	if err := run([]string{"thread", "--with", "+15550000000"}, &out, &errb); err == nil || err.Error() != "no handle matched --with" {
		t.Errorf("unknown handle: %v", err)
	}
}

func TestWhatsAppParse(t *testing.T) {
	// iOS bracket style with the LTR mark and narrow no-break space; Android dash style; a multi-line
	// message; a date that does not exist.
	export := "‎[12/11/2025, 3:07:09 PM] Alex: dinner at 7\n" +
		"second line of dinner\r\n" +
		"12/12/25, 14:05 - Sam: fender repair quote $450\n" +
		"[2/30/2025, 1:00 PM] Ghost: no such day\n" +
		"[12/13/2025, 12:30 AM] Alex: midnight-ish\n"
	p := filepath.Join(t.TempDir(), "_chat.txt")
	os.WriteFile(p, []byte(export), 0o600)
	rows, err := parseWhatsApp(p)
	if err != nil || len(rows) != 4 {
		t.Fatalf("rows=%d err=%v", len(rows), err)
	}
	if rows[0].Body != "dinner at 7\nsecond line of dinner" {
		t.Errorf("continuation lost: %q", rows[0].Body)
	}
	if got := rows[0].TS.Format("2006-01-02 15:04:05"); got != "2025-12-11 15:07:09" {
		t.Errorf("12h PM: %s", got)
	}
	if rows[1].From != "Sam" || rows[1].TS.Format("2006-01-02 15:04") != "2025-12-12 14:05" {
		t.Errorf("android row: %+v", rows[1])
	}
	if rows[2].TS != nil {
		t.Errorf("Feb 30 must have no time, got %v", rows[2].TS)
	}
	if rows[3].TS.Format("15:04") != "00:30" {
		t.Errorf("12:30 AM must be 00:30, got %v", rows[3].TS)
	}

	var out, errb bytes.Buffer
	if err := run([]string{"wa", p, "FENDER", "--since", "2025-12-12"}, &out, &errb); err != nil {
		t.Fatal(err)
	}
	if out.String() != "2025-12-12 14:05               Sam  fender repair quote $450\n" {
		t.Errorf("wa row: %q", out.String())
	}
	if errb.String() != "# 1 message(s) matching ['FENDER'] in _chat.txt\n" {
		t.Errorf("wa header: %q", errb.String())
	}
	// A row with no usable time is dropped by --since, as the Python did, not shown with a wrong date.
	out.Reset()
	run([]string{"wa", p, "--since", "2025-01-01", "--all"}, &out, &errb)
	if strings.Contains(out.String(), "no such day") {
		t.Errorf("row with no time leaked past --since: %q", out.String())
	}
}

func TestJSONMatchesPython(t *testing.T) {
	// json.dumps(..., ensure_ascii=False): non-ASCII raw, controls escaped, no HTML escaping, DEL raw.
	got := pyJSONString("é \"q\" <b>&\x01\t \x7f")
	want := "\"é \\\"q\\\" <b>&\\u0001\\t \x7f\""
	if got != want {
		t.Errorf("got %q want %q", got, want)
	}
}
