package main

import (
	"database/sql"
	"fmt"
	"os/exec"
	"sort"
	"strings"
	"time"
)

// Every message this tool sends is machine-sent and MUST say so. Enforced HERE, at the single
// chokepoint, not at the call sites: a disclosure a caller has to remember eventually ships without it.
const aiMarker = "(from ai)"

// stamp appends the AI disclosure. Idempotent.
func stamp(text string) string {
	t := pyRstrip(text)
	if strings.HasSuffix(t, aiMarker) {
		return t
	}
	return t + " " + aiMarker
}

// runOsascript is a variable so tests can record the script and arguments instead of sending.
var runOsascript = func(script string, args ...string) (bool, string) {
	cmd := exec.Command("osascript", append([]string{"-e", script}, args...)...)
	var stderr strings.Builder
	cmd.Stderr = &stderr
	err := cmd.Run()
	return err == nil, strings.TrimSpace(stderr.String())
}

// sendMessage sends via Messages.app. AppleScript returns success even when delivery silently fails,
// so the caller MUST verify by reading chat.db back. kind "participant" targets one handle; kind
// "chat" targets a chat GUID, which is how a GROUP thread is addressed: sending a group message to a
// participant would silently start a new 1:1 instead (a wrong-recipient failure, not a visible error).
func sendMessage(to, text, kind string) (bool, string) {
	body := stamp(text) // never send unstamped
	// Body and target go in via argv, NEVER interpolated into the script source, so nothing in the
	// message (quotes, emoji) can break the script.
	inner := "set svc to 1st account whose service type = iMessage\n" +
		"            send (item 1 of argv) to participant (item 2 of argv) of svc"
	if kind == "chat" {
		inner = "send (item 1 of argv) to chat id (item 2 of argv)"
	}
	script := fmt.Sprintf(`
    on run argv
        tell application "Messages"
            %s
        end tell
    end run
    `, inner)
	return runOsascript(script, body, to)
}

// verifySent reads the message back out of chat.db, the only real proof it went. For a group send the
// recipient check is "landed in THAT chat", not "went to a handle": otherwise a message delivered to the
// wrong thread verifies clean.
var now = time.Now

func verifySent(db *sql.DB, to, text string, window time.Duration, kind string) (bool, error) {
	cutoff := toApple(now()) - int64(window)
	needle := pyStrip(text)
	if kind == "chat" {
		rows, err := db.Query("select m.text, m.attributedBody from message m "+
			"join chat_message_join cmj on cmj.message_id = m.ROWID "+
			"join chat c on c.ROWID = cmj.chat_id "+
			"where m.date >= ? and m.is_from_me = 1 and c.guid = ? "+
			"order by m.date desc", cutoff, to)
		if err != nil {
			return false, err
		}
		defer rows.Close()
		for rows.Next() {
			var t sql.NullString
			var blob []byte
			if err := rows.Scan(&t, &blob); err != nil {
				return false, err
			}
			if strings.Contains(decodeBody(t.String, blob), needle) {
				return true, nil
			}
		}
		return false, rows.Err()
	}
	digits := nonDigit.ReplaceAllString(to, "")
	rows, err := db.Query("select m.ROWID, m.date, m.is_from_me, m.text, m.attributedBody, h.id "+
		"from message m left join handle h on h.ROWID = m.handle_id "+
		"where m.date >= ? and m.is_from_me = 1 order by m.date desc", cutoff)
	if err != nil {
		return false, err
	}
	defer rows.Close()
	for rows.Next() {
		var (
			id, date, mine sql.NullInt64
			t              sql.NullString
			blob           []byte
			hid            sql.NullString
		)
		if err := rows.Scan(&id, &date, &mine, &t, &blob, &hid); err != nil {
			return false, err
		}
		if !strings.Contains(decodeBody(t.String, blob), needle) {
			continue
		}
		hd := nonDigit.ReplaceAllString(hid.String, "")
		last10 := digits
		if len(last10) > 10 {
			last10 = last10[len(last10)-10:]
		}
		if digits == "" || strings.Contains(hd, last10) {
			return true, nil
		}
	}
	return false, rows.Err()
}

type chatMatch struct {
	GUID  string
	Label string
	NP    int
	NM    int
}

// resolveChat finds a chat by GUID, chat_identifier, or (fuzzy) display name. Ambiguity is returned,
// never guessed at: picking the wrong thread here texts the wrong people.
func resolveChat(db *sql.DB, needle string) ([]chatMatch, error) {
	rows, err := db.Query("select ROWID, guid, chat_identifier, display_name from chat")
	if err != nil {
		return nil, err
	}
	type chatRow struct {
		rid               int64
		guid, ident, name string
	}
	var all []chatRow
	for rows.Next() {
		var r chatRow
		var ident, name sql.NullString
		if err := rows.Scan(&r.rid, &r.guid, &ident, &name); err != nil {
			rows.Close()
			return nil, err
		}
		r.ident, r.name = ident.String, name.String
		all = append(all, r)
	}
	rows.Close()
	var out []chatMatch
	for _, r := range all {
		label := pyStrip(r.name)
		if label == "" {
			label = r.ident
		}
		if !strings.Contains(strings.ToLower(r.guid+" "+r.ident+" "+r.name), strings.ToLower(needle)) {
			continue
		}
		var np, nm int
		if err := db.QueryRow("select count(*) from chat_handle_join where chat_id = ?", r.rid).Scan(&np); err != nil {
			return nil, err
		}
		if err := db.QueryRow("select count(*) from chat_message_join where chat_id = ?", r.rid).Scan(&nm); err != nil {
			return nil, err
		}
		out = append(out, chatMatch{r.guid, label, np, nm})
	}
	sort.SliceStable(out, func(i, j int) bool { return out[i].NM > out[j].NM })
	return out, nil
}
