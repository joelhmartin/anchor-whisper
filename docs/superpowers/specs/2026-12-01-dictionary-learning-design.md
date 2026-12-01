# Dictionary learning: mishearings, learn-from-edits, quick-add box, reload spinner

Date: 2026-12-01 · Status: approved by the owner in conversation

## Why

Whisper hears "Claude" as "flawed" even though Claude is in the dictionary. Two causes,
both verified: the Whisper spelling hint is only a soft bias, and the cleanup prompt
(`hammerspoon/dictate_core.lua:215`) forbids replacing a word that is already a
plausible phrase, which "flawed" is. Phonetic matching (Soundex/Metaphone) would not
catch it either: F-L vs K-L. The owner also misses Wispr Flow's learn-from-my-edit
toast and wants a fast way to add words without opening a file.

## Goals

1. **Mishearings.** Optional `mishearings = { Claude = { "flawed", "clawed", "cloud" } }`
   in `~/.hammerspoon/dictate_dictionary.lua`. The cleanup prompt gets a narrow rule:
   when a listed mishearing appears where the term makes sense in context, write the
   term; when the ordinary word fits, keep it. The existing "do not over-replace" rule
   stays for everything else.
2. **Learn from edits.** After a dictation pastes, re-read the same focused field via
   the accessibility API for ~60 s. Once the text has been stable for ~2 s, diff the
   dictated span: if exactly one word or short phrase (≤3 words) was replaced, show a
   toast by the pill with a 5 s countdown.
   - Replacement is already a term → "Learn: flawed → Claude?" → save as mishearing.
   - Otherwise → "Add *Gawlas*?" → save as a term.
   - Countdown expiry saves; clicking X cancels.
3. **Control+Option+D quick-add box.** Small text box where the pill sits.
   `Gawlas` adds a term; `flawed > Claude` adds a mishearing. Enter saves, Esc closes.
4. **Reload spinner + lockout.** Saving the dictionary reloads Hammerspoon (owner's
   choice over in-memory hot-reload). On every Hammerspoon start the pill shows a
   spinner until the whisper-server answers (~2 s per the log); pressing the record
   chord during that time is refused with a short "not yet" sound. If the reload came
   from an add, the pill then briefly shows "Added *X*" (a small marker file carries
   the word across the reload).

## Non-goals / anti-goals

- No keystroke logging (event-tap typing capture). Field reading only.
- Never print or log dictionary contents or field text; log counts and the added word only.
- No PHI: the learner only proposes words the owner typed over dictated words, and the
  toast is the owner's veto. Nothing is sent anywhere.
- Don't grow `dictate.lua` (already 1,553 lines). New logic lives in new modules; it
  only gets hooks.
- The public repo holds no personal words; the dictionary stays at `~/.hammerspoon`.

## Constraints

- Edit detection only works where the app exposes the field via AX (most native apps
  and browsers; the terminal likely not). The quick-add box covers the rest.
- Control+Option is the hold-to-record chord, and Control+Option+R is already handled
  through the event tap, not `hs.hotkey` (`dictate.lua:1240`); D must follow the same
  route. Control+Option+Command+D is the date hotkey in `init.lua`; don't collide.
- Writes must keep the file loadable: back up, write, validate with `loadfile`,
  restore on failure (same contract as the `dictation-dictionary` skill's
  `add_term.py`). Preserve the owner's hand formatting and comments: insert entries,
  don't re-serialize the whole file.
- Secure input on → never read fields.

## Approaches considered

- **Edit detection:** (a) poll the pasted field's AXValue (chosen; read-only, works in
  most apps); (b) event-tap keystroke capture (rejected: keylogger-shaped and fragile);
  (c) clipboard diffing (rejected: only sees copies, not edits).
- **Applying a new word:** (a) reload Hammerspoon with spinner + lockout (owner's pick;
  also fixes the silent 2 s gap after any hand edit); (b) in-memory hot-reload without
  restart (faster, but owner preferred the visible reload).

## Module layout (builder's call within this shape)

- `dictate_dictionary_store.lua` — load, add term, add mishearing, validated write.
- `dictate_learn.lua` — post-paste field watch, diff, decision term-vs-mishearing.
- `dictate_quickadd.lua` — Control+Option+D box and `>` parsing.
- Toast, spinner and "Added X" states in `dictate_overlay.lua`.
- Prompt builders in `dictate_core.lua` (pure, unit-tested in `tests/test_core.lua`);
  diff and parsing logic also pure and tested there.

## Left to the builder

Exact poll interval, toast/box visuals (match the existing pill), how the
"not yet" sound is chosen, diff algorithm details, and the marker-file location.
