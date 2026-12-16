#!/usr/bin/env bash
# Fails (exit 1) when a file that would be published holds something that looks private.
# Published files = everything git tracks or would track (untracked, not ignored), except LICENSE
# (author name) and this script (it holds the patterns).
# Generic patterns live here. Your own private words (names, hosts, team IDs) go one ERE per line in
# local/publish-deny.txt, which is gitignored; if it exists, each line is checked too (case-insensitive).
# Run before every publish: docs/PUBLISH-CHECK.sh
set -uo pipefail
cd "$(dirname "${BASH_SOURCE[0]}")/.."
EMAIL='[A-Za-z0-9._%+-]+@[A-Za-z0-9.-]+\.[A-Za-z]{2,}'
TOKENS='ghp_|github_pat_|sk-|xox[bp]-|AKIA'
HOSTS='\.ts\.net|/Users/'
IPS='(^|[^0-9.])(10\.[0-9]{1,3}|172\.(1[6-9]|2[0-9]|3[01])|192\.168|100\.(6[4-9]|[7-9][0-9]|1[01][0-9]|12[0-7]))\.[0-9]{1,3}\.[0-9]{1,3}([^0-9]|$)'
TEAMID='\([A-Z0-9]{10}\)'
PHONE='\+?1?[ .-]?\(?[0-9]{3}\)?[ .-]?[0-9]{3}[ .-]?[0-9]{4}'
fail=0
hit() { echo "  ^ $1 in $2"; fail=1; }
while IFS= read -r f; do
  case "$f" in LICENSE|docs/PUBLISH-CHECK.sh) continue ;; esac
  [ -f "$f" ] || continue
  grep -I -n -E "$EMAIL" "$f" | grep -v -E '@example\.(com|org)' && hit "email address" "$f"
  grep -I -n -E "$TOKENS|$HOSTS|$TEAMID" "$f" && hit "token, host path or team ID" "$f"
  grep -I -n -E "$IPS" "$f" && hit "private IP" "$f"
  if [ -f local/publish-deny.txt ] && grep -I -n -i -E -f local/publish-deny.txt "$f"; then hit "private word (local/publish-deny.txt)" "$f"; fi
  # a real-looking phone number: 10 digits that are not a 555 exchange
  if grep -I -n -E "$PHONE" "$f" | grep -v -E '[ (.-]?555[ ).-]?[0-9]{4}|\+?1?555[0-9]{7}|[0-9]{3}555[0-9]{4}' | grep -v -E '[0-9]{11,}'; then hit "phone-like number" "$f"; fi
done < <(git ls-files -co --exclude-standard)
if [ "$fail" -ne 0 ]; then echo "PUBLISH-CHECK FAILED"; exit 1; fi
echo "PUBLISH-CHECK passed: $(git ls-files -co --exclude-standard | wc -l | tr -d ' ') files"
