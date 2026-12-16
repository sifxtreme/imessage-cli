#!/usr/bin/env bash
# Builds imsg (Swift) and imsg-helper (Go) beside this script, then signs imsg.
# Private settings come from local/env.sh (gitignored), or from your environment:
#   IMSG_SIGN_IDENTITY  codesign identity, e.g. "Developer ID Application: Your Name (TEAMID)"
#                       default "-" (ad-hoc: works, but the Full Disk Access grant then
#                       keys to the binary's hash and is lost on every rebuild)
#   IMSG_BUNDLE_ID      code-signing identifier, default com.example.imsg
set -euo pipefail
cd "$(dirname "${BASH_SOURCE[0]}")"
[ -f local/env.sh ] && . local/env.sh
ID="${IMSG_SIGN_IDENTITY:--}"
BID="${IMSG_BUNDLE_ID:-com.example.imsg}"
swiftc -O imsg.swift -o imsg.new
codesign -s "$ID" --force --options runtime --identifier "$BID" imsg.new
mv imsg.new imsg
(cd go && go build -o ../imsg-helper .)
echo "built imsg (identifier $BID, identity ${ID%%(*}) and imsg-helper"
if [ "$ID" = "-" ]; then
  echo "warning: ad-hoc signed. macOS drops the Full Disk Access grant on every rebuild; re-grant it, or set IMSG_SIGN_IDENTITY." >&2
fi
