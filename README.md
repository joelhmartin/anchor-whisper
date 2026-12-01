# anchor-whisper

Hold **Control+Option**, talk, release. About a second and a half later the cleaned-up
text is pasted into whatever app you were in. Runs on this Mac through
Hammerspoon, with no app to update.

**Where your words go.** Speech-to-text is local: Whisper runs on this machine
and the audio never leaves it. Cleanup is not. The transcript is sent to
whichever backend `DICTATE_BACKEND` names — a Claude Code worker on your Claude
subscription, or the Anthropic, OpenAI or Gemini API — along with the cursor
context (`context.enabled`) and your dictionary terms, which travel in the
prompt. Only the `local` backend needs no API key, and it still leaves the Mac.
Set `context = { enabled = false }` to stop sending surrounding text.

## Install

```bash
./setup.sh
```

That installs `whisper-cpp`, `sox`, and `lua` from Homebrew, downloads the
Whisper model once (1.6GB to `~/.local/share/whisper/`), symlinks the module
into `~/.hammerspoon/`, imports your Wispr Flow dictionary, and reloads
Hammerspoon. macOS asks for microphone access the first time you record.

The trigger is the two modifiers held with no other key. Pressing a letter
while they are held (for example the Ctrl+Option+Command+D date hotkey) cancels the
recording, so those shortcuts keep working. If Wispr Flow is still running on
Control+Option, it may start its own recording as you press the chord; change
its shortcut or quit it. To use a normal key chord instead, add `key = "space"`
to `hotkey` in `hammerspoon/dictate_config.lua`.

The module lives in this repo at `~/Developer/anchor-whisper` and is symlinked
into `~/.hammerspoon`. `setup.sh` creates those symlinks (`dictate.lua`,
`paste.lua`, and the dictionary store the dictation skill uses); `dictate.lua`
adds the repo's `hammerspoon/` directory to `package.path`, so its sibling
modules load even if a symlink is missing. Re-run `setup.sh` after moving the repo.

Hotkeys:

| Keys | Action |
| --- | --- |
| Hold Control+Option | Record; release to transcribe and paste |
| Control+Option+R | Retry the last transcription |
| Control+Option+D | Quick-add box: type `Word` or `heard > Word`, Enter saves, Esc closes |
| Ctrl+Option+Command+D / +Shift / +T | Date hotkeys (in `init.lua`) |

## Always on

Hammerspoon launches at login (`hs.autoLaunch(true)` in `~/.hammerspoon/init.lua`).
The dictation modules are symlinks into this repo, and the repo is on the boot
volume, so they always resolve — nothing has to be plugged in. Date hotkeys
(`Ctrl+Option+Command+D`/`+Shift`/`+T`) live in `init.lua` itself and use
`paste.lua` from here.

Keep it that way. The repo sat on an external SSD until 2026-09-16, and because
that drive could mount *after* Hammerspoon had already started, `init.lua`
needed a wait-for-mount guard — a one-time alert, an `hs.fs.volume` watcher and
a 30s retry timer that reloaded once the symlinks resolved. Moving to the
internal drive deleted all of it. Putting the repo back on removable storage,
or anywhere that can go away (an iCloud-synced folder counts: files there can be
evicted to the cloud), means bringing that guard back.

## Cancelling a dictation

Press **Esc** while a dictation is recording or processing and it stops: the
pill flashes red, nothing is pasted, and the hotkey works again immediately.
The menubar has a **Cancel dictation** entry that does the same thing. Esc is
bound only while a dictation is actually running, so it keeps its normal
meaning in every app the rest of the time.

Cancelling is not just a UI convenience. A transcript that was already in
flight must not land in the document a few seconds after you gave up on it, so
each run carries a generation number that is bumped on cancel (and on starting
the next dictation); a transcribe or cleanup callback whose generation no
longer matches is dropped instead of pasted.

`stuck_timeout_s` (default 180s, in `dictate_config.lua`) is the backstop for a
run that will never finish on its own -- before it existed, a hung `processing`
phase blocked the hotkey until Hammerspoon was reloaded, because
`start_recording` refuses to start unless the phase is `idle`. It is slack on
purpose: the legitimate worst case chains the timeouts beneath it, a
whisper-server request burning `whisper_request_timeout_s`, the whisper-cli
fallback burning `transcribe_timeout_s`, then `cleanup.timeout_s` -- about 130s
with the shipped values. A tighter watchdog would abort healthy long jobs,
which is the failure it exists to prevent. Esc is the answer to "this is taking
too long"; the watchdog only catches "this is never coming back". Recording
needs no watchdog: `record_max_s` already caps it.

## Cancelling frees the server, not just the client

`whisper-server` handles one request at a time and has no way to abort one.
Measured: a 5-second clip sent one second behind a five-minute one took 5.1s
instead of 0.5s -- it simply waited. Killing our `curl` tells the server
nothing, so a cancelled dictation keeps being transcribed and the *next*
dictation queues behind it. That looks like a stall, invites another cancel,
and the queue grows -- cancelling makes the next attempt worse, which is the
opposite of what it appears to do.

So a cancel that interrupts a server request replaces the server:
`restart_whisper()` boots a fresh one on the other port and SIGKILLs the old one
once it is ready, which is the only way to throw the abandoned work away.
whisper-cli covers dictations during the couple of seconds the replacement takes
to load, so cancelling never leaves you worse off than not cancelling.

## Logs, and what happens when transcription fails

Everything is written to `~/.local/share/dictate/logs/dictate.log`, rotated at
5 MB. `hs.logger` alone only reaches the Hammerspoon console, which is an
in-memory buffer wiped by every reload -- a week of "it was failing earlier"
could not be answered because of that. Each finished dictation also gets one
structured line:

```
RUN outcome=delivered audio_s=39.4 transcribe_s=1.37 cleanup_s=0.82 chars=290 app=Google Chrome
```

so `grep RUN` shows timings and outcomes instead of prose to reconstruct.

**There is no whisper-cli fallback.** There used to be, and it was the problem:
when the resident server broke, the fallback absorbed it silently, nothing
logged an error, and dictation ran for days on a path that reloads a 1.6 GB
model per utterance while feeling merely "slow and flaky". A backup that hides
the failure it is backing up is worse than no backup. A failure is now loud --
an alert, an `ERROR` line, and an immediate server restart.

Removing the fallback is only safe because **audio is no longer disposable**. A
cancel or a failed transcription moves the WAV to
`~/.local/share/dictate/unsent/` instead of deleting it. `dictate.retry_last()`
(also in the menubar) re-runs the newest one against the current server, and
`dictate.unsent()` lists what is waiting. The file is consumed once it becomes
text, and re-filed if it fails again. Giving up on a recording no longer costs
you the recording.

If cleanup returns an empty answer for a transcript that had speech, the raw
transcript is pasted instead of nothing -- the audio is already gone by then,
so an empty result would silently destroy words that were definitely said.

A failure puts a small panel above the pill: **Transcription failed** with a
**Retry?** button that re-runs the kept recording. Clicking anywhere else on the
panel dismisses it and it auto-hides after `fail_panel_s` (15s). This is the
only place the overlay shows words -- everywhere else an `hs.alert` carries them
-- because a failure is when the option needs to be visible rather than found in
a menu.

The kept recordings are capped three ways, pruned when one is filed, before
every retry and once a minute: `unsent_max_files` (10), `unsent_max_age_min`
(10) and `unsent_max_mb` (250), whichever bites first. Retry is only ever wanted
for the failure that just happened -- with a 7-day limit, repeated
Control+Option+R walked back through days-old dictations and pasted them.

## When the Whisper server wedges

`whisper-server` can lock up in a way that is invisible to an ordinary check:
on 2026-09-17 one kept answering `/` with HTTP 200 while `/inference` blocked
forever, and it ignored `SIGTERM` when it was finally replaced. Readiness is
probed against `/`, so it looked healthy the whole time while every dictation
hung. Two things keep that from being a dead tool:

* **The request budget is scaled to the audio.** Transcription runs far faster
  than realtime (a 59s clip returns in about 1.4s), so a flat 60s timeout meant
  a wedged server held each dictation for a full minute before the whisper-cli
  fallback ran -- long enough that the fallback never got used, because people
  cancel first. The budget is now `whisper_request_base_s + whisper_request_per_s
  * seconds-of-audio`, capped by `whisper_request_timeout_s`: 2.5s + 0.06s per
  second of audio (~4.7s for a 36s clip), sized from the log to keep ~4x
  headroom over the slowest real transcription.
* **Control+Option+R retries now.** Mid-transcription it drops the request,
  replaces the server and re-sends the same audio instead of waiting out the
  budget; otherwise it re-runs the newest unsent recording. A request made
  while a replacement server is booting waits for it rather than hitting the
  one about to be killed.
* **A health probe checks the path that matters.** Every
  `whisper_health_every_s` (30s; 0 disables) the server is asked to transcribe
  200ms of silence. With VAD that round-trips in ~0.05s and returns an empty
  transcript, which counts as a pass -- what is being tested is whether the
  endpoint answers at all. A server that cannot is restarted without waiting for
  a dictation to fail against it. Measured recovery: one second from detection to
  a working replacement.

The probe never runs while a dictation is in progress, or while a replacement
server is already booting, so it cannot queue ahead of real work.

## Visualizer and sounds

A tiny opaque black capsule (`hammerspoon/dictate_overlay.lua`, built on
`hs.canvas`) sits flush with the very bottom edge of whichever screen has the
mouse while you dictate, Wispr Flow style — no dot, no text, just a row of
white bars. It never takes keyboard focus. While recording the bars track
your actual microphone level in real time (dictate.lua reads the RMS of the
last 50ms of the WAV `rec` is writing, a few times a second); at silence they
rest flat. While cleanup is running the bars dim and ripple gently on their
own. A brief green flash marks success, a brief red flash marks an error (the
existing `hs.alert` popup still carries the words; the pill itself never
shows text). The pill and the start chirp are both delayed by `min_hold_ms`,
so a quick date-hotkey tap never flickers or plays a sound. Subtle system
sounds (`/System/Library/Sounds`) mark start, stop, and errors.

Config, in `hammerspoon/dictate_config.lua`:

```lua
overlay = { enabled = true, width = 60, height = 26, bottom_margin = 10, bars = 12, fps = 20 },
sounds  = { start = "Tink", stop = "Pop", error = "Basso", volume = 0.25 },
```

`bottom_margin` is the gap, in pixels, between the pill and the very bottom
edge of the display (measured from the screen's full frame, so it floats
over the Dock area rather than above it).

Set `overlay.enabled = false` to disable the pill, or any `sounds` name to
`false` to silence that cue. From the Hammerspoon console, `dictate.overlay_demo()`
cycles the pill through recording -> processing -> done for a manual check.

## Choosing the cleanup backend

The transcript-cleanup step is a config choice among four backends:

| Backend    | What it calls                          | Key needed        |
|------------|-----------------------------------------|--------------------|
| `local`    | The headless Claude Code CLI worker, on your Claude subscription | none |
| `anthropic`| Anthropic Messages API                  | `ANTHROPIC_API_KEY`|
| `openai`   | OpenAI Chat Completions API             | `OPENAI_API_KEY`   |
| `gemini`   | Gemini `generateContent` API            | `GEMINI_API_KEY`   |

`local` is the default and also the automatic fallback: if an API backend
fails or times out, that dictation falls back to the local worker (set
`cleanup.local_fallback = false` to disable this).

Defaults, from `hammerspoon/dictate_config.lua`:

```lua
cleanup = { backend = "local", model = nil, timeout_s = 10, local_fallback = true },
cleanup_models = {
  anthropic = "claude-haiku-4-5",
  openai = "gpt-5-nano",
  gemini = "gemini-3.5-flash-lite",
},
```

Backend, models, and keys all live in one place: **`.env` at the repo
root** (`setup.sh` creates it from `scripts/env.example`, `chmod 600`,
and it is gitignored — never commit it). It is plain `KEY=VALUE` lines,
`#` comments, and quoted values:

```
DICTATE_BACKEND=local        # local | anthropic | openai | gemini
DICTATE_LOCAL_MODEL=sonnet   # local worker's model: sonnet | haiku | opus
DICTATE_MODEL=               # API model; blank = provider default
ANTHROPIC_API_KEY=
OPENAI_API_KEY=
GEMINI_API_KEY=
```

Saving `.env` reloads Hammerspoon automatically. `~/.hammerspoon/dictate_local.lua`
still works as a lower-priority override (any `dictate_config.lua` key,
plus `anthropic_api_key` / `openai_api_key` / `gemini_api_key` and a
`cleanup = { backend = "...", model = "..." }` table — see
`hammerspoon/dictate_local.example.lua`), and `dictate_config.lua`'s
defaults are the last resort. Precedence, highest first: `.env` >
`dictate_local.lua` > `dictate_config.lua`.

Process environment variables are a fallback for **API keys only**, and only
after both files: `.env` > `dictate_local.lua` > `ANTHROPIC_API_KEY` /
`OPENAI_API_KEY` / `GEMINI_API_KEY` in the environment. The backend and model
are never read from the environment — set those in `.env`. (Keeping keys out of
the shell is the point of `.env`; the fallback exists for one-off tests.)

To compare backends side by side on the same transcript, from the
Hammerspoon console:

```lua
dictate.compare("some dictated text")
```

This races every backend with a key, regardless of `DICTATE_BACKEND` (plus
`local`), and writes timings and outputs to `/tmp/dictate-compare.txt`.

## Dictionary

`~/.hammerspoon/dictate_dictionary.lua` is a hand-edited Lua table (template:
`hammerspoon/dictate_dictionary.example.lua`; `setup.sh` copies it there if
missing). Saving it reloads Hammerspoon. `terms` are given to Whisper as a
spelling hint and to the cleanup model as a vocabulary list for phonetic
near-misses. Entries under `replacements` are applied verbatim after cleanup.
The file is never committed.

`mishearings` map a term to what Whisper tends to hear instead, for example
`mishearings = { Claude = { "flawed", "clawed" } }` (lowercase). Cleanup swaps
a heard phrase for the term only where the term fits the sentence.

**Learning toast.** After a dictation, if you hand-replace a word, a toast offers
"Add X?" (a new term) or "Learn: heard → Term?" (a mishearing) with a 5 second
countdown. Letting it run out saves; the X cancels. Only words with a capital,
digit, `.`, `-` or `_` are offered as new terms. It works where the app exposes
the field to accessibility, and never reads secure fields.

**Quick add.** Control+Option+D opens a small box: type `Word`, or `heard > Word`,
Enter saves, Esc closes. The Claude `dictation-dictionary` skill writes through
the same store module.

Any dictionary save reloads Hammerspoon. A spinner shows for about 2 seconds,
recording is refused meanwhile, then the app shows "Added X".

## Debugging

Open the Hammerspoon console (menubar icon > Show console). Useful calls:

```lua
dictate.debug_text("um so send the the report to bob")   -- cleanup + paste only
dictate.debug_run("/path/to/16k-mono.wav")                -- transcribe + cleanup + paste
dictate.restart_worker()
dictate.debug_context(os.getenv("HOME") .. "/ctx.txt")                     -- what the focused field exposes around the caret
```

A stuck recording is stopped automatically after two minutes, and a stuck
transcription is killed after one.

Tests for the pure logic: `tests/run.sh`.

## How it works

`hammerspoon/dictate.lua` keeps one `claude -p` process alive in stream-json
mode with tools, MCP servers, hooks, and session persistence all disabled.
Each dictation is one message on its stdin. The worker is recycled every 20
requests or after 30 idle minutes, with the replacement booted first. If the
worker fails, the raw Whisper text is pasted and an alert says so.

Whisper runs with Silero voice-activity detection (`setup.sh` downloads the
small VAD model next to the Whisper model). Non-speech audio is skipped, so
a hold with nothing said comes back empty in a few milliseconds instead of
as a hallucinated "Thank you." Transcripts with no letters or digits never
reach the cleanup model, and an empty answer from the cleanup model counts
as "nothing to paste" rather than as a failure.

Before the transcript goes to cleanup, the text around the caret in the
focused field (up to 200 characters each side, read through the
accessibility API) is attached as context so a dictation that continues a
sentence is cased and punctuated as a continuation. The leading/trailing
space is decided in code, not by the model. Fields that do not expose their
text (some web and Electron views) simply get no context. That context goes
to the configured cleanup backend; set `context = { enabled = false }` in
`dictate_local.lua` to turn it off.

A `whisper-server` process keeps the Whisper model loaded and answers
transcription requests over loopback on port 18081, skipping the ~0.66s model
load that `whisper-cli` pays on every dictation. If it is down, `whisper-cli`
is used automatically and a console line says which path ran. A restart boots
a replacement server on the alternate port (18081/18082) and only retires the
old one once the replacement answers, so there is never a window with no
server.
