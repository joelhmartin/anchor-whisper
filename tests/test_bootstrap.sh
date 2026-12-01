#!/bin/bash
# Tests scripts/install-init-bootstrap.sh against temp files (never the real init.lua).
set -uo pipefail
cd "$(dirname "$0")/.."
INS=scripts/install-init-bootstrap.sh
LUAC="${LUAC:-$(command -v luac || true)}"
D="$(mktemp -d)"; trap 'rm -rf "$D"' EXIT
pass=0; fail=0
check() { if [ "$2" = "$3" ]; then pass=$((pass+1)); else fail=$((fail+1)); echo "FAIL $1: expected [$2] got [$3]"; fi; }
blocks() { grep -c '^-- >>> anchor-whisper bootstrap' "$1"; }

# 1. fresh (missing) file
$INS "$D/a.lua" >/dev/null
check "fresh: one block" 1 "$(blocks "$D/a.lua")"
[ -n "$LUAC" ] && { "$LUAC" -p "$D/a.lua"; check "fresh: parses" 0 $?; }

# 2. bare requires replaced, other content kept
printf 'hs.autoLaunch(true)\npaste = require("paste")\nrequire("mouse-spaces")\n\n-- Hold Control+Option to dictate. See anchor-whisper repo.\nrequire("dictate")\n' > "$D/b.lua"
$INS "$D/b.lua" >/dev/null
check "bare: one block" 1 "$(blocks "$D/b.lua")"
check "bare: no bare dictate require" 0 "$(grep -c '^require("dictate")' "$D/b.lua")"
check "bare: no bare paste require" 0 "$(grep -c '^paste = require("paste")' "$D/b.lua")"
check "bare: other content kept" 1 "$(grep -c 'require("mouse-spaces")' "$D/b.lua")"
[ -n "$LUAC" ] && { "$LUAC" -p "$D/b.lua"; check "bare: parses" 0 $?; }

# 3. already has the block: no duplicate, file untouched (mtime/content)
cp "$D/b.lua" "$D/b.before"
out="$($INS "$D/b.lua")"
check "again: still one block" 1 "$(blocks "$D/b.lua")"
check "again: identical" "" "$(diff "$D/b.before" "$D/b.lua")"
check "again: says current" "init.lua bootstrap already current" "$out"

# 4. stale block content is replaced
sed -i '' 's/0.5, hs.reload/9, hs.reload/' "$D/b.lua"
$INS "$D/b.lua" >/dev/null
check "stale: one block" 1 "$(blocks "$D/b.lua")"
check "stale: refreshed" 0 "$(grep -c '9, hs.reload' "$D/b.lua")"

echo "bootstrap: $pass passed, $fail failed"
[ "$fail" = 0 ]
