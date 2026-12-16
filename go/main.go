// imsg-helper: send and WhatsApp-export search for the imsg Swift binary.
// The Swift binary hands `send` and `wa` to this binary beside it; who/search/thread
// stay here too.
package main

import (
	"fmt"
	"os"
	"path/filepath"
	"strconv"
	"strings"
	"time"
)

const usage = `imsg — search local iMessage history (~/Library/Messages/chat.db).

Go helper. Why this exists: on macOS Ventura+ the message body is NOT in message.text —
it is a typedstream blob in message.attributedBody. Every search here decodes
attributedBody AND falls back to a raw-byte scan so a decode failure can never
masquerade as an absence of results.

WhatsApp is NOT in chat.db. Export the chat from the phone (chat > Export Chat >
Without Media) and read the .txt with ` + "`imsg-helper wa`" + `.

Usage:
  imsg-helper who [--min N]                      list handles by message volume
  imsg-helper search <term>... [opts]            search message bodies (OR across terms)
  imsg-helper thread --with <handle> [opts]      dump a conversation
  imsg-helper wa <export.txt> [<term>...] [opts] search a WhatsApp chat export
  imsg-helper send (--to <handle> | --chat <name|guid>) "message" [--yes]

Options:
  --with <handle>     phone/email or handle ROWID (repeatable)
  --since YYYY-MM-DD  inclusive
  --until YYYY-MM-DD  exclusive
  --limit N           default 50
  --all               ignore --limit
  --json              JSON Lines output
`

type fail struct{ msg string }

func (f fail) Error() string { return f.msg }

func main() {
	if err := run(os.Args[1:], os.Stdout, os.Stderr); err != nil {
		if f, ok := err.(fail); ok && f.msg == "" {
			os.Exit(0)
		}
		fmt.Fprintln(os.Stderr, err.Error())
		os.Exit(1)
	}
}

type args struct{ rest []string }

func (a args) has(name string) bool {
	for _, x := range a.rest {
		if x == name {
			return true
		}
	}
	return false
}

// opt is the value after the first occurrence of name, or def. A flag with no value is an error
// (the Python raised IndexError there).
func (a args) opt(name, def string) (string, error) {
	for i, x := range a.rest {
		if x == name {
			if i+1 >= len(a.rest) {
				return "", fail{fmt.Sprintf("%s needs a value", name)}
			}
			return a.rest[i+1], nil
		}
	}
	return def, nil
}

func (a args) all(name string) []string {
	var out []string
	for i, x := range a.rest {
		if x == name && i+1 < len(a.rest) {
			out = append(out, a.rest[i+1])
		}
	}
	return out
}

func run(argv []string, stdout, stderr interface{ Write([]byte) (int, error) }) error {
	if len(argv) == 0 || argv[0] == "-h" || argv[0] == "--help" {
		fmt.Fprint(stdout, usage+"\n")
		return nil
	}
	cmd, a := argv[0], args{argv[1:]}
	since, err := a.opt("--since", "")
	if err != nil {
		return err
	}
	until, err := a.opt("--until", "")
	if err != nil {
		return err
	}
	limit := 50
	if lv, err := a.opt("--limit", "50"); err != nil {
		return err
	} else if limit, err = strconv.Atoi(lv); err != nil {
		return fail{fmt.Sprintf("invalid literal for int() with base 10: %s", pyStrRepr(lv))}
	}
	noLimit := a.has("--all")
	asJSON := a.has("--json")

	// Positional args, minus anything consumed as a flag value.
	consumed := map[string]bool{}
	for _, f := range []string{"--since", "--until", "--limit", "--min"} {
		if v, _ := a.opt(f, ""); v != "" && a.has(f) {
			consumed[v] = true
		}
	}
	for _, f := range []string{"--with", "--to", "--chat"} {
		for _, v := range a.all(f) {
			consumed[v] = true
		}
	}
	var positional []string
	for _, x := range a.rest {
		if !strings.HasPrefix(x, "--") && !consumed[x] {
			positional = append(positional, x)
		}
	}
	tail := func(rows []msg) []msg {
		if noLimit || limit == 0 || limit >= len(rows) {
			return rows
		}
		if limit < 0 {
			return rows[min(len(rows), -limit):]
		}
		return rows[len(rows)-limit:]
	}

	switch cmd {
	case "send":
		return runSend(a, positional, stdout, stderr)
	case "wa":
		if len(positional) == 0 {
			return fail{"usage: imsg-helper wa <export.txt> [<term>...]"}
		}
		path, terms := positional[0], positional[1:]
		if _, err := os.Stat(path); err != nil {
			return fail{"no such export: " + path}
		}
		rows, err := parseWhatsApp(path)
		if err != nil {
			return err
		}
		if since != "" {
			lo, err := parseISO(since, time.UTC)
			if err != nil {
				return err
			}
			rows = filterRows(rows, func(r msg) bool { return r.TS != nil && !r.TS.Before(lo) })
		}
		if until != "" {
			hi, err := parseISO(until, time.UTC)
			if err != nil {
				return err
			}
			rows = filterRows(rows, func(r msg) bool { return r.TS != nil && r.TS.Before(hi) })
		}
		if len(terms) > 0 {
			rows = filterRows(rows, func(r msg) bool { return matchesAny(strings.ToLower(r.Body), terms) })
		}
		hdr := fmt.Sprintf("# %d message(s)", len(rows))
		if len(terms) > 0 {
			hdr += " matching " + pyListRepr(terms)
		}
		fmt.Fprintf(stderr, "%s in %s\n", hdr, filepath.Base(path))
		emit(stdout, tail(rows), asJSON, true)
		return nil
	}

	db, err := connect()
	if err != nil {
		return fail{err.Error()}
	}
	defer db.Close()

	if cmd == "who" {
		floor := 100
		if v, err := a.opt("--min", "100"); err != nil {
			return err
		} else if floor, err = strconv.Atoi(v); err != nil {
			return fail{fmt.Sprintf("invalid literal for int() with base 10: %s", pyStrRepr(v))}
		}
		rows, err := db.Query("select h.id, count(m.ROWID) c from handle h "+
			"left join message m on m.handle_id = h.ROWID "+
			"group by h.ROWID having c >= ? order by c desc", floor)
		if err != nil {
			return err
		}
		defer rows.Close()
		for rows.Next() {
			var hid string
			var c int
			if err := rows.Scan(&hid, &c); err != nil {
				return err
			}
			fmt.Fprintf(stdout, "%7d  %s\n", c, hid)
		}
		return rows.Err()
	}

	withs := a.all("--with")
	handles, err := resolveHandles(db, withs)
	if err != nil {
		return err
	}
	if len(withs) > 0 && len(handles) == 0 {
		return fail{"no handle matched --with"}
	}

	switch cmd {
	case "search":
		if len(positional) == 0 {
			return fail{"search needs at least one term"}
		}
		all, err := fetch(db, handles, since, until)
		if err != nil {
			return err
		}
		var hits []msg
		for _, r := range all {
			// Safety net: also scan the raw blob, so a decode miss can't hide a hit.
			raw := strings.ToLower(strings.ToValidUTF8(string(r.Blob), ""))
			if matchesAny(strings.ToLower(r.Body), positional) || matchesAny(raw, positional) {
				hits = append(hits, r)
			}
		}
		hdr := fmt.Sprintf("# %d hit(s) for %s", len(hits), pyListRepr(positional))
		if since != "" {
			hdr += " since " + since
		}
		if until != "" {
			hdr += " until " + until
		}
		fmt.Fprintln(stderr, hdr)
		emit(stdout, tail(hits), asJSON, false)
		return nil
	case "thread":
		rows, err := fetch(db, handles, since, until)
		if err != nil {
			return err
		}
		emit(stdout, tail(rows), asJSON, false)
		return nil
	}
	return fail{"unknown command: " + cmd}
}

func filterRows(rows []msg, keep func(msg) bool) []msg {
	var out []msg
	for _, r := range rows {
		if keep(r) {
			out = append(out, r)
		}
	}
	return out
}

func matchesAny(hay string, terms []string) bool {
	for _, t := range terms {
		if strings.Contains(hay, strings.ToLower(t)) {
			return true
		}
	}
	return false
}

// emit prints rows. naive marks WhatsApp rows, whose times carry no zone and print as parsed.
func emit(w interface{ Write([]byte) (int, error) }, rows []msg, asJSON, naive bool) {
	for _, r := range rows {
		ts := "?"
		if r.TS != nil {
			ts = r.TS.Format("2006-01-02 15:04")
		}
		if asJSON {
			fmt.Fprintf(w, "{\"id\": %d, \"ts\": %s, \"from\": %s, \"body\": %s}\n",
				r.ID, pyJSONString(ts), pyJSONString(r.From), pyJSONString(r.Body))
			continue
		}
		fmt.Fprintf(w, "%s  %s  %s\n", ts, padLeft(r.From, 16), r.Body)
	}
}

func padLeft(s string, n int) string {
	if k := len([]rune(s)); k < n {
		return strings.Repeat(" ", n-k) + s
	}
	return s
}
