# Dictionary Learning Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** Teach the dictionary from mishearings, from the owner's own edits (Wispr-style toast), and from a Control+Option+D quick-add box, with a visible boot spinner covering the reload each save causes.

**Architecture:** One pure-Lua store module owns every dictionary write (insert-in-place, backup, validate, restore). Pure helpers in `dictate_core.lua` own prompt text, edit diffing, classification and quick-add parsing (unit-tested). Hammerspoon-side modules (`dictate_learn.lua`, `dictate_quickadd.lua`) and new overlay states are thin glue; `dictate.lua` only gains hooks.

**Tech Stack:** Lua 5.4 under Hammerspoon (`hs.axuielement`, `hs.canvas`, `hs.webview`, `hs.eventtap`), Homebrew `lua` for tests.

**Spec:** `docs/superpowers/specs/2026-12-01-dictionary-learning-design.md`

## Global Constraints

- Dictionary file: `~/.hammerspoon/dictate_dictionary.lua` (never committed; repo is public). Never print, log or commit its contents or any field text; log counts and the single added word only.
- Saving the dictionary reloads Hammerspoon via the existing `configWatcher` in `~/.hammerspoon/init.lua`. Do not add another watcher or a hot-reload path.
- New files stay under 1,000 lines, functions under 150. `hammerspoon/dictate.lua` (1,553 lines) only gets hooks: keep its net growth under ~60 lines.
- No native dialogs (`hs.dialog`, `hs.alert` for input). In-page UI only.
- Secure input enabled or `AXSecureTextField` → never read a field.
- Run tests with `tests/run.sh` (foreground). Any background run: `~/.claude/bin/with-timeout 3600 tests/run.sh`.
- Never run `pgrep -f`/`ps` printing `claude -p` argv (it contains the dictionary).
- Live verification uses `hs -c '<lua>'`; Hammerspoon runs this branch via symlinks, so a saved repo `.lua` file reloads it.
- Commit after each task with the session's attribution trailer; `git push origin hammerspoon-rewrite` only (never bare `git push`).

## Review Focus

1. **A dictionary save while recording or processing** — the reload would kill the dictation. Every save is deferred until `phase == "idle"` (Task 3 test: queued change applies after idle).
2. **Non-ASCII text** (é, ’, emoji) in the edited field — diffing must work on bytes consistently and still return whole UTF-8 words (Task 4 test with "café" and curly quotes).
3. **The owner edits a different part of the field** during the watch window (types a new sentence after, fixes an earlier line) — no proposal (Task 4 tests: change outside span → nil; pure append → nil).
4. **Huge fields** (code editors, long docs) — never fetch an AXValue over 200,000 chars; never stall the event loop (element timeout 0.25 s, as `paste.context` does).
5. **Common-word corrections** ("their" → "there") — must not be proposed as new terms (Task 4 classify test).

---

### Task 0: Stop the whisper-server wedging every ~40 requests

Root cause (reproduced 2026-12-01 on a throwaway server): `start_server` at `hammerspoon/dictate.lua:567` creates the server with `hs.task.new(bin, exitcb, args)`, so nobody reads its stderr pipe. The server writes ~1.6 KB per `/inference`; after ~64 KB (request 40) it blocks in `write(2)` mid-request, `/` still answers and `/inference` hangs, SIGTERM is ignored. That is the 30–40/day health-check failure since logging began, and the 10:46 failed dictation today.

**Files:**
- Modify: `hammerspoon/dictate.lua:567-568` (start_server), comments at `dictate.lua:1282-1297`
- Modify: `hammerspoon/dictate_config.lua:67-78` (comment still says 30 s probe)

- [ ] **Step 1:** Launch via `/bin/sh -c 'exec <bin> <quoted args> >>"$HOME/.local/share/dictate/logs/whisper-server.err" 2>&1'` (`exec` keeps the pid, so the `comm` check at `dictate.lua:497` still holds; quote every arg). Truncate that file to its last 256 KB at each Hammerspoon start so it cannot grow forever. The exit log line prints the file's last ~300 bytes instead of the empty stderr argument. (Rejected: a streaming callback — it depends on `hs.task` pipe-draining semantics we have not verified.)
- [ ] **Step 2:** Glance at the recorder `hs.task` (`dictate.lua:1146`) for the same unread-pipe risk; fix the same way only if it writes per-run output that can accumulate.
- [ ] **Step 3:** Correct the two stale comments (the "pages evicted" theory is wrong; the probe interval is 60 s).
- [ ] **Step 4: Verify:** after reload, fire 60 `/inference` requests at the live port with the probe clip (`curl -s -o /dev/null -w '%{time_total}\n' -F file=@<probe wav> http://127.0.0.1:<port>/inference`) — all under 1 s; `whisper-server.err` grows; no "failed its inference health check" line in `dictate.log` over the next 2 hours.
- [ ] **Step 5:** `tests/run.sh` PASS; commit `Drain whisper-server's stderr so it stops wedging every 40 requests`.

### Task 1: Dictionary store

**Files:**
- Create: `hammerspoon/dictate_dictionary_store.lua`
- Create: `tests/test_store.lua`
- Modify: `tests/run.sh` (run `test_core.lua` then `test_store.lua`; fail if either fails)
- Modify: `hammerspoon/dictate_dictionary.example.lua` (add an example `mishearings` table with neutral content, e.g. `["Hammerspoon"] = { "hammer spoon" }`)
- Modify: `setup.sh` only if it symlinks an explicit file list (add the new modules from Tasks 1, 4, 5 there)

**Interfaces:**
- Produces (pure Lua, uses only `io`, `os`, `loadfile`; no `hs`):
  - `store.load(path) -> { terms = {..}, replacements = {..}, mishearings = { [term] = {heard,..} } }` (missing tables → `{}`; unreadable file → all empty)
  - `store.add_term(path, term) -> ok:boolean, why:string|nil` — `why` is `"exists"` (case-insensitive match) or an error message
  - `store.add_mishearing(path, term, heard) -> ok, why` — adds `term` to `terms` too if absent; `heard` stored lowercased; `why = "exists"` if already listed
  - `store.find_term(dict, word) -> canonical_term|nil` (case-insensitive)

- [ ] **Step 1: Write failing tests** in `tests/test_store.lua` (same tiny harness style as `test_core.lua`, using `os.tmpname()` copies of a fixture string that includes comments and a `replacements` table):
  - `add_term inserts and the file still loads` → `load().terms` contains `"Gawlas"`; comment lines from the fixture still present in file text
  - `add_term is case-insensitive idempotent` → second `add_term(p, "gawlas")` returns `false, "exists"`
  - `add_mishearing creates the table when missing` → `load().mishearings.Claude[1] == "flawed"`
  - `add_mishearing appends to an existing entry` → `{ "flawed", "clawed" }`
  - `add_mishearing adds the term when absent` → `find_term(load(p), "zed") == "Zed"`
  - `strings with quotes and backslashes round-trip` → term `He said "hi"\` loads back identical
  - `a write that breaks the file is restored` → monkeypatch (e.g. term containing `]]` plus a forced invalid insert via a test hook `store._raw_insert`) leaves the original bytes and returns `false, <msg>`
- [ ] **Step 2:** `tests/run.sh` → FAIL (`module 'dictate_dictionary_store' not found`).
- [ ] **Step 3: Implement.** Insert entries textually (as `~/.claude/skills/dictation-dictionary/add_term.py` does) right after `terms = {` / inside `["Term"] = {`; create `mishearings = {\n  },` before the file's final `}` when absent. Quote with `%q`-style escaping. Write `path .. ".bak"` first, write new text, `loadfile` + call it, restore `.bak` on any error.
- [ ] **Step 4:** `tests/run.sh` → all PASS.
- [ ] **Step 5:** Commit `Add a dictionary store that edits the file in place and validates every write`.

### Task 2: Mishearings in the cleanup prompt, and the Claude fix

**Files:**
- Modify: `hammerspoon/dictate_core.lua:209-220` (`build_system_prompt`)
- Modify: `hammerspoon/dictate.lua:147-154` (load via `store.load`, keep `dictionary.mishearings`)
- Test: `tests/test_core.lua`

**Interfaces:**
- Consumes: `store.load(path)` (Task 1)
- Produces: `core.build_system_prompt(base, dictionary)` now also reads `dictionary.mishearings`

- [ ] **Step 1: Failing tests:**
  - `system prompt lists mishearings` → prompt contains `Claude` and `flawed` and the phrase `when the term makes sense`
  - `system prompt omits the mishearing section when empty` → no `often mishears` text
- [ ] **Step 2:** run → FAIL.
- [ ] **Step 3:** Add a section after the terms list. Exact copy:
  `Speech recognition often mishears some of these terms as ordinary words. When one of the words below appears where the term makes sense in context (a tool, a product, a name being used, asked or talked about), write the term instead. When the ordinary word fits the sentence on its own meaning, keep it.` then one line per term: `- "flawed", "clawed" → Claude`. Iterate terms in sorted order so the prompt is deterministic.
- [ ] **Step 4:** run → PASS.
- [ ] **Step 5: Apply the real fix** with the store: `lua -e 'package.path="hammerspoon/?.lua;"..package.path; local s=require("dictate_dictionary_store"); local p=os.getenv("HOME").."/.hammerspoon/dictate_dictionary.lua"; for _,h in ipairs({"flawed","clawed","cloud"}) do print(h, s.add_mishearing(p,"Claude",h)) end'` (prints only booleans).
- [ ] **Step 6: Verify live.** After the reload, run through the cleanup path (`hs -c 'dictate.clean("I am using flawed to write code", function(ok, r) print(ok, r) end)'` — if `clean` output does not reach stdout, log it and read the tail of `~/.local/share/dictate/logs/dictate.log`) for three sentences, 3 runs each: "I'm using flawed to write code" → Claude; "the plan is flawed" → flawed; "deploy it to the cloud" → cloud. Report the 9 results.
- [ ] **Step 7:** Commit `Teach cleanup the words Whisper mishears dictionary terms as`.

### Task 3: Boot spinner, record lockout, deferred saves, "Added X" notice

**Files:**
- Modify: `hammerspoon/dictate_overlay.lua` (add `M.booting()`, `M.notice(msg, secs)`)
- Modify: `hammerspoon/dictate.lua` (boot flag in `adopt()` ~line 523; gate at top of `start_recording` ~line 1135; `M.save_dictionary_change`)

**Interfaces:**
- Consumes: `store.add_term`, `store.add_mishearing` (Task 1)
- Produces:
  - `overlay.booting()` — pill with a distinct spinner (not the processing ripple), shown from module load until boot completes; `overlay.notice(msg, secs)` — a neutral (not red) panel in the failure panel's position, auto-hides after `secs`
  - `dictate.save_dictionary_change(change)` where `change = { kind = "term", term = s }` or `{ kind = "mishearing", term = s, heard = s }`. If `phase ~= "idle"`, queue it and apply on the next transition to idle. Before writing, write the added word to `~/.local/share/dictate/just-added` (one line). Returns nothing; failures show `overlay.notice("Could not save: <why>", 4)` and log the reason (`"exists"` shows `"<term> is already in your dictionary"`).
  - `M._booted` — false at load, true on the first `adopt()` this Lua state. Distinct from `whisper.ready`, which also drops during health restarts; the lockout keys on `_booted` only so health restarts keep today's wait-for-replacement behaviour.

- [ ] **Step 1:** Implement `overlay.booting()` / `overlay.notice()` reusing `new_overlay_canvas` (`dictate_overlay.lua:66`) and the rebuild-every-time rule from the file header.
- [ ] **Step 2:** In `dictate.lua`: call `overlay.booting()` at load; in `adopt()` on first adoption set `M._booted = true`, hide the spinner, and if `just-added` exists read it, delete it, `overlay.notice("Added " .. word, 2.5)`. In `start_recording`, if not `M._booted`: `play_sound("error")`, keep the spinner, return (no recording).
- [ ] **Step 3:** Implement `save_dictionary_change` with the idle queue (hook the idle transition in `set_phase`).
- [ ] **Step 4: Verify live:** `hs -c 'dictate.save_dictionary_change({kind="term", term="Zzyzx"})'` → spinner appears, holding Control+Option during the spinner plays the error sound and records nothing (log has no `transcribed` line), then "Added Zzyzx" shows. Then remove `Zzyzx` by hand-editing the file (it is a test word) and confirm the spinner shows again on that reload. Also queue a change while `phase` is `processing` (call it from inside a `dictate.debug_text` run or set a 3 s `hs.timer` while dictating) and confirm the reload waits until the paste lands.
- [ ] **Step 5:** `tests/run.sh` PASS; commit `Show a spinner while dictation boots and refuse to record until it is ready`.

### Task 4: Learn from edits

**Files:**
- Modify: `hammerspoon/dictate_core.lua` (add `find_edit`, `classify_edit`)
- Create: `hammerspoon/dictate_learn.lua`
- Modify: `hammerspoon/dictate_overlay.lua` (add `M.offer`)
- Modify: `hammerspoon/dictate.lua` (`deliver()` ~line 728: after a successful paste call `learn.watch(final)`; `start_recording`: call `learn.stop()`)
- Modify: `hammerspoon/dictate_config.lua` (`learn = { enabled = true, watch_s = 60, poll_s = 1, settle_s = 2, offer_s = 5 }`)
- Test: `tests/test_core.lua`

**Interfaces:**
- Consumes: `dictate.save_dictionary_change` (Task 3), `store.find_term` (Task 1), `dictionary` table in `dictate.lua`
- Produces:
  - `core.find_edit(before, after, span_start, span_end) -> { old = s, new = s } | nil` — byte offsets of the dictated span in `before`. Common prefix/suffix diff, widened to whole words (word chars = UTF-8 letters/digits/`.`/`-`/`_`/`'`), returns nil unless the changed region lies inside the span, `old` and `new` are each 1–3 words, non-empty, ≤ 40 bytes, and differ.
  - `core.classify_edit(edit, dictionary) -> change | nil` (same `change` shape as Task 3). Strip edge punctuation. If `new` matches a term (case-insensitive): nil when `old` equals the term case-insensitively or is already listed; else `{kind="mishearing", term=<canonical>, heard=lower(old)}`. Otherwise propose `{kind="term", term=new}` only when `new` has an uppercase letter or a non-letter word char (digit, `.`, `-`, `_`); all-lowercase plain words → nil.
  - `overlay.offer(msg, secs, on_commit)` — panel above the pill with the message, a visible countdown, and an X; expiry calls `on_commit`; X or a new `offer`/`dismiss_offer` cancels. `overlay.dismiss_offer()`.
  - `learn.watch(pasted_text)`, `learn.stop()`, `learn.configure(cfg.learn, { on_change = fn })`

- [ ] **Step 1: Failing tests** (`find_edit` / `classify_edit`):
  - one-word swap: before `"I use flawed daily."`, span covers whole string, after `"I use Claude daily."` → `{old="flawed", new="Claude"}`
  - two-word name: `"call Gallus Family"` → `"call Gawlas Family"` → `old="Gallus", new="Gawlas"`
  - change outside span → nil (span covers only the second sentence; edit in the first)
  - pure append after span → nil
  - more than 3 words replaced → nil
  - UTF-8: `"the café uses flawed"` → `"the café uses Claude"` → `new="Claude"`; curly apostrophe word `"Joel’s"` survives as one word
  - classify: existing term `Claude`, edit flawed→Claude → mishearing `heard="flawed"`; same again with `flawed` already listed → nil
  - classify: `their`→`there` → nil; `gallus`→`Gawlas` → term `Gawlas`; `whisper cpp`→`whisper.cpp` → term
- [ ] **Step 2:** run → FAIL.
- [ ] **Step 3:** Implement the two core functions.
- [ ] **Step 4:** run → PASS.
- [ ] **Step 5:** Implement `dictate_learn.lua`: on `watch`, after 0.3 s grab the focused element (same lookup and 0.25 s timeout as `paste.context`, `paste.lua:48-95`; bail on secure input / `AXSecureTextField` / `AXNumberOfCharacters` > 200,000), snapshot `AXValue`, locate the span as the last plain occurrence of the trimmed pasted text. Poll every `poll_s`; once the value has changed and then held still for `settle_s`, run `find_edit` + `classify_edit`; if a change results, `overlay.offer(<"Add Gawlas?" | "Learn: flawed → Claude?">, offer_s, function() on_change(change) end)` and stop. Stop after `watch_s`, on element errors, or on `learn.stop()`. Hold timers in module locals (see `dictate.lua`'s `later()` note). Log only `"learn: proposed term"` / `"learn: proposed mishearing"` / `"learn: no field"`.
- [ ] **Step 6: Verify live in TextEdit:** open a new TextEdit doc, `hs -c` paste a sentence via `paste.insert` then `dictate._learn.watch(<same text>)` (expose for debugging), replace one word by `AXValue` set or by typing → toast appears; X cancels with no write; letting it expire triggers the Task 3 reload and "Added …". Also confirm typing a new sentence after it produces no toast.
- [ ] **Step 7:** `tests/run.sh` PASS; commit `Offer to learn a word when the owner corrects a dictation by hand`.

### Task 5: Control+Option+D quick-add box

**Files:**
- Modify: `hammerspoon/dictate_core.lua` (add `parse_quickadd`)
- Create: `hammerspoon/dictate_quickadd.lua`
- Modify: `hammerspoon/dictate.lua:1240-1275` (generalise the R handling into a small `chord_keys = { [retry_code] = M.retry_now, [quickadd_code] = quickadd.open }` table using the same `retry_when_settled` wait; the `cfg.hotkey.key` branch at ~1211 gets a matching `hs.hotkey.bind`)
- Modify: `hammerspoon/dictate_config.lua` (`quickadd_key = "d"`)
- Test: `tests/test_core.lua`

**Interfaces:**
- Consumes: `dictate.save_dictionary_change` (Task 3)
- Produces: `core.parse_quickadd(s) -> change | nil, err` — trims; `"Gawlas"` → term; `"flawed > Claude"`, `"flawed -> Claude"`, `"flawed → Claude"` → mishearing `{term="Claude", heard="flawed"}`; empty, separator with an empty side, or > 60 chars → `nil, "<short reason>"`. `quickadd.open()`, `quickadd.close()`.

- [ ] **Step 1: Failing tests** for each `parse_quickadd` case above.
- [ ] **Step 2:** run → FAIL. **Step 3:** implement. **Step 4:** run → PASS.
- [ ] **Step 5:** Implement the box as a borderless `hs.webview` (~280×40) centred where the pill sits, dark rounded style matching the pill, one `<input>` with placeholder `Add a word — or  heard > Word`, autofocus; remember the frontmost app, focus the webview, and restore that app on close. Enter → `parse_quickadd`; invalid → show the reason in red inside the box, keep it open; valid → close, `save_dictionary_change`. Esc or losing focus closes. JS → Lua via `hs.webview.usercontent` message port.
- [ ] **Step 6: Verify live:** press Control+Option+D in TextEdit → box opens with the caret in it and no "d" typed into TextEdit and no recording logged; `Zzyzx` + Enter → reload spinner → "Added Zzyzx"; `bad >` shows an inline error; Esc returns focus to TextEdit. Remove the test word by hand afterwards.
- [ ] **Step 7:** `tests/run.sh` PASS; commit `Add Control+Option+D to type a word straight into the dictionary`.

### Task 6: One writer, docs

**Files:**
- Modify: `~/.claude/skills/dictation-dictionary/add_term.py` (outside the repo: keep its CLI and output format, add `--mishear "heard" "Term"`, and do the write by shelling to `lua` with `dictate_dictionary_store` instead of its own regex insert)
- Modify: `~/.claude/skills/dictation-dictionary/SKILL.md` (document `--mishear`, and that a save causes a ~2 s reload with a spinner)
- Modify: `README.md` (hotkeys table: Control+Option+D; a short "Dictionary" section: terms, mishearings, learning toast)

- [ ] **Step 1:** Update `add_term.py`; run `add_term.py "Zzyzx"` then `--mishear "zizix" "Zzyzx"` → prints counts only; remove the test entries by hand.
- [ ] **Step 2:** Docs edits. **Step 3:** Commit (repo files only) `Document the quick-add box and learning toast`.
