#!/bin/bash
# Runs the pure-Lua tests (dictate_core, dictate_dictionary_store).
# Requires Homebrew lua: brew install lua
set -uo pipefail
cd "$(dirname "$0")/.."
LUA="${LUA:-$(command -v lua || true)}"
if [ -z "$LUA" ]; then echo "lua not found; run: brew install lua" >&2; exit 2; fi
rc=0
for t in tests/test_core.lua tests/test_store.lua tests/test_saver.lua tests/test_requires.lua; do
  "$LUA" -e 'package.path = "hammerspoon/?.lua;" .. package.path' "$t" || rc=1
done
tests/test_bootstrap.sh || rc=1
exit $rc
