package main

import (
	"os"
	"regexp"
	"strconv"
	"strings"
	"time"
)

// WhatsApp export line headers: iOS bracket-style and Android dash-style.
var (
	waIOS = regexp.MustCompile(`^\[(\d{1,2}/\d{1,2}/\d{2,4}),?\s+(\d{1,2}:\d{2}(?::\d{2})?)\s*([AaPp]\.?[Mm]\.?)?\]\s*([^:]{1,60}):\s?(.*)$`)
	waAnd = regexp.MustCompile(`^(\d{1,2}/\d{1,2}/\d{2,4}),?\s+(\d{1,2}:\d{2}(?::\d{2})?)\s*([AaPp]\.?[Mm]\.?)?\s*-\s*([^:]{1,60}):\s?(.*)$`)
)

// parseWhatsApp reads a WhatsApp "Export Chat" .txt. A line with no timestamp header continues the
// previous message: dropping it would truncate exactly the long messages most worth finding.
func parseWhatsApp(path string) ([]msg, error) {
	raw, err := os.ReadFile(path)
	if err != nil {
		return nil, err
	}
	// Python text mode: universal newlines (\r\n and a lone \r both end a line), bad UTF-8 replaced.
	text := decodeReplace(raw)
	text = strings.ReplaceAll(text, "\r\n", "\n")
	text = strings.ReplaceAll(text, "\r", "\n")
	lines := strings.Split(text, "\n")
	if n := len(lines); n > 0 && lines[n-1] == "" {
		lines = lines[:n-1]
	}
	var rows []msg
	for _, line := range lines {
		// U+200E (LTR mark) is sprinkled through iOS exports and breaks naive regexes; U+202F is the
		// narrow no-break space iOS puts before AM/PM.
		line = strings.ReplaceAll(line, "‎", "")
		line = strings.ReplaceAll(line, " ", " ")
		m := waIOS.FindStringSubmatch(line)
		if m == nil {
			m = waAnd.FindStringSubmatch(line)
		}
		if m == nil {
			if len(rows) > 0 && pyStrip(line) != "" {
				rows[len(rows)-1].Body += "\n" + pyStrip(line)
			}
			continue
		}
		ts := parseWATime(m[1], m[2], m[3])
		rows = append(rows, msg{ID: int64(len(rows) + 1), TS: ts, From: pyStrip(m[4]), Body: m[5]})
	}
	return rows, nil
}

// parseWATime follows the strptime formats the Python tried: US month/day, 2- or 4-digit year,
// 12-hour clock when AM/PM is present (else 24-hour). A date that does not exist gives nil.
// The result is a naive time, held in UTC so it compares with --since/--until parsed the same way.
func parseWATime(dateS, timeS, ampm string) *time.Time {
	d := strings.Split(dateS, "/")
	if len(d) != 3 {
		return nil
	}
	mo, e1 := strconv.Atoi(d[0])
	dy, e2 := strconv.Atoi(d[1])
	yr, e3 := strconv.Atoi(d[2])
	if e1 != nil || e2 != nil || e3 != nil {
		return nil
	}
	switch len(d[2]) {
	case 4:
	case 2: // %y: 69-99 -> 19xx, 00-68 -> 20xx
		if yr >= 69 {
			yr += 1900
		} else {
			yr += 2000
		}
	default:
		return nil
	}
	tp := strings.Split(timeS, ":")
	hh, _ := strconv.Atoi(tp[0])
	mm, _ := strconv.Atoi(tp[1])
	ss := 0
	if len(tp) == 3 {
		ss, _ = strconv.Atoi(tp[2])
	}
	if mm > 59 || ss > 59 || mo < 1 || mo > 12 || dy < 1 {
		return nil
	}
	ap := strings.ToUpper(strings.ReplaceAll(ampm, ".", ""))
	if ap != "" {
		if hh < 1 || hh > 12 {
			return nil
		}
		hh %= 12
		if ap == "PM" {
			hh += 12
		}
	} else if hh > 23 {
		return nil
	}
	t := time.Date(yr, time.Month(mo), dy, hh, mm, ss, 0, time.UTC)
	if t.Day() != dy { // Feb 30 and friends
		return nil
	}
	return &t
}
