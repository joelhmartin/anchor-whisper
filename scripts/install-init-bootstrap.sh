#!/bin/bash
# Usage: install-init-bootstrap.sh <init.lua path> [bootstrap block file]
# Idempotently makes <init.lua> end with the marked bootstrap block: removes any existing
# block, bare `require("dictate")` and `paste = require("paste")` lines (the block does both),
# appends the block, and writes only if the content changed (a write reloads Hammerspoon).
set -euo pipefail
TARGET="$1"
BLOCK="${2:-$(cd "$(dirname "$0")" && pwd)/init-bootstrap.lua.txt}"
TMP="$(mktemp)"
trap 'rm -f "$TMP"' EXIT
[ -f "$TARGET" ] || : > "$TARGET"
awk '
  /^-- >>> anchor-whisper bootstrap/ { skip = 1 }
  skip { if ($0 ~ /^-- <<< anchor-whisper bootstrap/) skip = 0; next }
  /^[ \t]*require\("dictate"\)[ \t]*$/ { next }
  /^[ \t]*paste[ \t]*=[ \t]*require\("paste"\)[ \t]*$/ { next }
  /^-- Hold Control\+Option to dictate\. See anchor-whisper repo\.$/ { next }
  { print }
' "$TARGET" > "$TMP"
# Trim trailing blank lines, then append the block after one blank line.
{ sed -e :a -e '/^[[:space:]]*$/{$d;N;ba' -e '}' "$TMP"; printf '\n'; cat "$BLOCK"; } > "$TMP.new"
mv "$TMP.new" "$TMP"
if cmp -s "$TMP" "$TARGET"; then echo "init.lua bootstrap already current"; else cat "$TMP" > "$TARGET"; echo "init.lua bootstrap installed"; fi
