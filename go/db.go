package main

import (
	"database/sql"
	"fmt"
	"net/url"
	"os"
	"path/filepath"
	"regexp"
	"strings"
	"time"

	_ "github.com/mattn/go-sqlite3"
)

const appleEpoch = 978307200 // 2001-01-01 UTC

// dbPath is a variable so tests can point it at a fixture.
var dbPath = filepath.Join(os.Getenv("HOME"), "Library/Messages/chat.db")

type msg struct {
	ID   int64
	TS   *time.Time // nil: no usable date (prints "?")
	From string
	Body string
	Blob []byte
	Text string
}

// appleTime: message.date is ns since 2001-01-01 (older rows: seconds).
func appleTime(ts int64) *time.Time {
	if ts == 0 {
		return nil
	}
	secs := float64(ts)
	if ts > 1e11 {
		secs = float64(ts) / 1e9
	}
	whole := int64(secs)
	t := time.Unix(whole+appleEpoch, int64((secs-float64(whole))*1e9)).In(time.Local)
	return &t
}

func toApple(t time.Time) int64 {
	return int64((float64(t.UnixNano())/1e9 - appleEpoch) * 1e9)
}

func connect() (*sql.DB, error) {
	if _, err := os.Stat(dbPath); err != nil {
		return nil, fmt.Errorf("chat.db not found at %s", dbPath)
	}
	// Read-only, 5 s busy wait, one connection (no lock contention between pool conns).
	u := url.URL{Scheme: "file", Opaque: (&url.URL{Path: dbPath}).EscapedPath(), RawQuery: "mode=ro&_busy_timeout=5000"}
	db, err := sql.Open("sqlite3", u.String())
	if err == nil {
		db.SetMaxOpenConns(1)
		if err = db.Ping(); err != nil {
			db.Close()
		}
	}
	if err != nil {
		return nil, fmt.Errorf("cannot open chat.db (%v).\nGrant your terminal Full Disk Access in System Settings > Privacy & Security.", err)
	}
	return db, nil
}

var nonDigit = regexp.MustCompile(`\D`)

func allDigits(s string) bool {
	if s == "" {
		return false
	}
	for _, r := range s {
		if r < '0' || r > '9' {
			return false
		}
	}
	return true
}

// resolveHandles maps phone/email/ROWID strings to handle ROWIDs.
func resolveHandles(db *sql.DB, wanted []string) ([]int64, error) {
	seen := map[int64]bool{}
	var ids []int64
	add := func(i int64) {
		if !seen[i] {
			seen[i] = true
			ids = append(ids, i)
		}
	}
	for _, w := range wanted {
		if allDigits(w) && len(w) < 7 {
			var n int64
			if _, err := fmt.Sscan(w, &n); err != nil {
				return nil, fmt.Errorf("resolveHandles: %w", err)
			}
			add(n)
			continue
		}
		digits := nonDigit.ReplaceAllString(w, "")
		like := w
		if digits != "" {
			like = "%" + digits + "%"
		}
		rows, err := db.Query("select ROWID from handle where id = ? or replace(replace(replace(replace("+
			"id,'+',''),'-',''),' ',''),'()','') like ?", w, like)
		if err != nil {
			return nil, err
		}
		for rows.Next() {
			var id int64
			if err := rows.Scan(&id); err != nil {
				rows.Close()
				return nil, err
			}
			add(id)
		}
		if err := rows.Err(); err != nil {
			rows.Close()
			return nil, err
		}
		rows.Close()
	}
	return ids, nil
}

// fetch returns messages ordered by date. since/until are ISO dates, local time.
func fetch(db *sql.DB, handles []int64, since, until string) ([]msg, error) {
	q := "select m.ROWID, m.date, m.is_from_me, m.text, m.attributedBody, h.id " +
		"from message m left join handle h on h.ROWID = m.handle_id where 1=1"
	var args []any
	if len(handles) > 0 {
		q += " and m.handle_id in (" + strings.TrimSuffix(strings.Repeat("?,", len(handles)), ",") + ")"
		for _, h := range handles {
			args = append(args, h)
		}
	}
	if since != "" {
		t, err := parseISO(since, time.Local)
		if err != nil {
			return nil, err
		}
		q += " and m.date >= ?"
		args = append(args, toApple(t))
	}
	if until != "" {
		t, err := parseISO(until, time.Local)
		if err != nil {
			return nil, err
		}
		q += " and m.date < ?"
		args = append(args, toApple(t))
	}
	q += " order by m.date"
	rows, err := db.Query(q, args...)
	if err != nil {
		return nil, err
	}
	defer rows.Close()
	var out []msg
	for rows.Next() {
		var (
			id   int64
			date sql.NullInt64
			mine sql.NullInt64
			text sql.NullString
			blob []byte
			hid  sql.NullString
		)
		if err := rows.Scan(&id, &date, &mine, &text, &blob, &hid); err != nil {
			return nil, err
		}
		from := "?"
		if mine.Int64 != 0 {
			from = "me"
		} else if hid.String != "" {
			from = hid.String
		}
		out = append(out, msg{ID: id, TS: appleTime(date.Int64), From: from,
			Body: decodeBody(text.String, blob), Blob: blob, Text: text.String})
	}
	return out, rows.Err()
}

var isoLayouts = []string{"2006-01-02", "2006-01-02T15:04", "2006-01-02 15:04", "2006-01-02T15:04:05",
	"2006-01-02 15:04:05", "2006-01-02T15", "2006-01-02 15"}

// parseISO is datetime.fromisoformat for the shapes a person types: a date, optionally with a time.
func parseISO(s string, loc *time.Location) (time.Time, error) {
	for _, l := range isoLayouts {
		if t, err := time.ParseInLocation(l, s, loc); err == nil {
			return t, nil
		}
	}
	return time.Time{}, fmt.Errorf("invalid isoformat string: %s", pyStrRepr(s))
}
