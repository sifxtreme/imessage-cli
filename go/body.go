package main

import (
	"bytes"
	"strings"
)

// decodeBody returns the message body, preferring text, else decoding attributedBody (a typedstream
// blob). On macOS Ventura+ the body is NOT in message.text: a decode miss must never read as "no such
// message", so the last resort is the longest printable run in the blob.
func decodeBody(text string, blob []byte) string {
	if text != "" {
		return text
	}
	if len(blob) == 0 {
		return ""
	}
	// typedstream: ... NSString ... '+' <len> <utf8 bytes>
	if i := bytes.Index(blob, []byte("NSString")); i != -1 {
		if rel := bytes.IndexByte(blob[i:], '+'); rel != -1 {
			k := i + rel + 1
			if k < len(blob) {
				n := int(blob[k])
				if blob[k] == 0x81 { // 2-byte little-endian length follows
					n = 0
					for x := 1; x >= 0; x-- { // Python slicing is tolerant of a short blob
						if k+1+x < len(blob) {
							n = n<<8 | int(blob[k+1+x])
						}
					}
					k += 3
				} else {
					k++
				}
				lo, hi := min(k, len(blob)), min(k+n, len(blob))
				if out := pyStrip(decodeReplace(blob[lo:hi])); out != "" {
					return out
				}
			}
		}
	}
	return longestRun(blob)
}

var dropMarkers = []string{"NSString", "NSAttributedString", "NSDictionary", "NSObject",
	"NSNumber", "NSValue", "streamtyped", "__kIM"}

func isLead(b byte) bool { return (b >= 0x20 && b <= 0x7e) || (b >= 0xc2 && b <= 0xf4) }
func isTail(b byte) bool { return (b >= 0x20 && b <= 0x7e) || (b >= 0x80 && b <= 0xbf) }

// longestRun mirrors re.findall(rb"[\x20-\x7e\xc2-\xf4][\x20-\x7e\x80-\xbf]{3,}") then the longest
// candidate that holds no archive class name. The first of equal-length candidates wins, as max() does.
func longestRun(blob []byte) string {
	var best []byte
	for p := 0; p < len(blob); {
		if !isLead(blob[p]) {
			p++
			continue
		}
		q := p + 1
		for q < len(blob) && isTail(blob[q]) {
			q++
		}
		if q-p-1 < 3 {
			p++
			continue
		}
		run := blob[p:q]
		p = q
		skip := false
		for _, d := range dropMarkers {
			if bytes.Contains(run, []byte(d)) {
				skip = true
				break
			}
		}
		if !skip && len(run) > len(best) {
			best = run
		}
	}
	if best == nil {
		return ""
	}
	return strings.TrimFunc(decodeReplace(best), isPySpace)
}
