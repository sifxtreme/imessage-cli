package main

import (
	"fmt"
	"strings"
	"time"
)

type writer = interface{ Write([]byte) (int, error) }

// verifyTries and verifyPause are variables so a test does not wait six seconds.
var (
	verifyTries = 6
	verifyPause = time.Second
)

func runSend(a args, positional []string, stdout, stderr writer) error {
	to, chat := a.all("--to"), a.all("--chat")
	if (len(to) > 0) == (len(chat) > 0) || len(positional) == 0 {
		return fail{`usage: imsg-helper send (--to <handle> | --chat <name|guid>) "message"`}
	}
	kind := "participant"
	var target, label string
	if len(chat) > 0 {
		kind = "chat"
		db, err := connect()
		if err != nil {
			return fail{err.Error()}
		}
		matches, err := resolveChat(db, chat[0])
		db.Close()
		if err != nil {
			return err
		}
		if len(matches) == 0 {
			return fail{fmt.Sprintf("no chat matched --chat %s", pyStrRepr(chat[0]))}
		}
		if len(matches) > 1 {
			fmt.Fprintf(stderr, "ambiguous --chat %s:\n", pyStrRepr(chat[0]))
			for _, m := range matches[:min(10, len(matches))] {
				fmt.Fprintf(stderr, "  %s  %d people, %d msgs  %s\n", pyStrRepr(m.Label), m.NP, m.NM, m.GUID)
			}
			return fail{"re-run with an exact guid"}
		}
		m := matches[0]
		target = m.GUID
		label = fmt.Sprintf("%s (%d people, %d msgs) %s", pyStrRepr(m.Label), m.NP, m.NM, target)
	} else {
		target, label = to[0], to[0]
	}
	body := stamp(strings.Join(positional, " "))
	fmt.Fprintf(stdout, "to:   %s\ntext: %s\n", label, body)
	if !a.has("--yes") {
		return fail{"refusing to send without --yes (dry run)"}
	}
	if ok, serr := sendMessage(target, body, kind); !ok {
		return fail{"osascript failed: " + serr}
	}
	// AppleScript success is a claim, not proof. Read it back off disk.
	for i := 0; i < verifyTries; i++ {
		time.Sleep(verifyPause)
		db, err := connect()
		if err != nil {
			return fail{err.Error()}
		}
		ok, err := verifySent(db, target, body, 90*time.Second, kind)
		db.Close()
		if err != nil {
			return err
		}
		if ok {
			fmt.Fprintln(stdout, "✓ verified in chat.db")
			return nil
		}
	}
	return fail{"SENT but NOT verified in chat.db — check Messages.app"}
}
