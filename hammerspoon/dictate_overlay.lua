-- Wispr Flow-style floating pill: a tiny opaque capsule flush with the
-- bottom edge of whichever screen has the mouse, that shows recording (real
-- microphone level), processing, done, and error without ever taking
-- keyboard focus.
--
-- The canvas is rebuilt at the start of each dictation rather than reused for
-- the process lifetime. A long-lived hs.canvas can stop being composited while
-- still insisting it is visible: on 2026-09-17 and again on 2026-09-18 the
-- object reported isShowing() true, at the right frame, with the right
-- elements, and a screen capture of that exact rectangle showed nothing there.
-- Nothing in Lua can detect the state -- isShowing() is the thing that lies --
-- but deleting the canvas and building a new one restores it immediately,
-- which was confirmed against a live occurrence. Recreating costs one small
-- canvas per dictation and removes the only known cause of the pill silently
-- never appearing.
-- Every timer (the processing-state ripple ticker and a pending done()/
-- error() hide) is held in a module local so Hammerspoon's timer GC cannot
-- silently stop it (see dictate.lua's `later()` for the same concern).
--
-- Recording-state bars are NOT self-animated: they move only when
-- dictate.lua calls M.level(l) with a real reading off the WAV sox is
-- writing (see read_level() there). If no level() call ever arrives, the
-- bars simply stay at rest (min height) -- there is no synthetic fallback
-- animation.
local M = {}

local cfg = { enabled = true, width = 60, height = 26, bottom_margin = 10, bars = 12, fps = 20 }

local canvas = nil
local animTimer = nil    -- processing-state ripple ticker only
local flashTimer = nil   -- pending done()/error() auto-hide
local flashing = false   -- true while a done/error flash is in progress
local barHeights = {}    -- smoothed per-bar heights, carried across level() calls
local demoTimers = {}    -- timers used only by demo()
local hovering = false   -- pointer is over the pill: show the cancel affordance
local cancel_cb = nil    -- set by M.on_cancel; the overlay knows nothing else about it
local lastHeights = nil  -- last drawn bars, so a hover can re-render without new data
local lastColor = nil
local state = nil        -- "recording" | "processing" | nil; gates M.level()
local pendingState = nil -- "processing" deferred until an in-progress flash ends

local BAR_W, BAR_GAP = 1.5, 1.5 -- pixels

function M.configure(overlay_cfg)
  if type(overlay_cfg) ~= "table" then return end
  for k, v in pairs(overlay_cfg) do cfg[k] = v end
end

-- Registers what a click on the pill means. Kept as a callback so this module
-- stays a view: it knows a click happened, not what a dictation is.
function M.on_cancel(fn)
  cancel_cb = fn
end

-- Drops the canvas so the next ensure_canvas() builds a fresh window. See the
-- staleness note at the top of the file.
local function discard_canvas()
  if canvas then canvas:delete() end
  canvas = nil
end

-- Every canvas this module puts on screen is built here: same window level,
-- behaviour, alpha and click plumbing for the pill and the failure panel, so a
-- fix to one cannot silently miss the other. on_click receives canvas-relative
-- coordinates for hit-testing.
local function new_overlay_canvas(w, h, on_click)
  local c = hs.canvas.new({ x = 0, y = 0, w = w, h = h })
  c:level(hs.canvas.windowLevels.overlay) -- draws above the Dock
  c:behavior({ "canJoinAllSpaces", "stationary" })
  c:clickActivating(false) -- a click must not pull focus out of the user's app
  c:alpha(0.95)
  c:canvasMouseEvents(true, false, false, false)
  c:mouseCallback(function(_, message, _, x, y)
    if message == "mouseDown" and on_click then on_click(x, y) end
  end)
  return c
end

local function ensure_canvas()
  if canvas then return canvas end
  canvas = new_overlay_canvas(cfg.width, cfg.height, function()
    -- Only while a dictation is actually running: during a done/error flash
    -- state is nil and there is nothing left to cancel.
    if state and cancel_cb then cancel_cb() end
  end)
  -- Whole-canvas events rather than per-element tracking: the pill is 60x26, so
  -- a literal 10px glyph would be a poor target. Hovering anywhere over it shows
  -- the X and clicking anywhere cancels. Hover is decided by testing the pointer
  -- against the frame on each redraw rather than by an enterExit tracking area:
  -- the tracking area does not fire for synthetic moves, which makes it
  -- untestable, and a missed mouseExit would strand the X on screen. The pill
  -- already redraws at cfg.fps, so polling costs one comparison per frame.
  return canvas
end

local function pointer_over_pill()
  if not canvas then return false end
  local p = hs.mouse.absolutePosition()
  local f = canvas:frame()
  return p.x >= f.x and p.x <= f.x + f.w and p.y >= f.y and p.y <= f.y + f.h
end

-- Bottom-center of whichever screen currently has the mouse, floating
-- `bottom_margin` px above the very bottom edge of the display (fullFrame,
-- not frame, so it sits over the Dock rather than above it -- Wispr Flow's
-- own placement). Recomputed on every state change since the user may
-- switch screens mid-session.
local function reposition()
  local c = ensure_canvas()
  local screen = hs.mouse.getCurrentScreen() or hs.screen.mainScreen()
  if not screen then return end
  local full = screen:fullFrame()
  c:topLeft({
    x = full.x + (full.w - cfg.width) / 2,
    y = full.y + full.h - cfg.height - cfg.bottom_margin,
  })
end

local function stop_anim()
  if animTimer then animTimer:stop(); animTimer = nil end
end

-- Cancels a pending done()/error() auto-hide, if any, and clears the flag
-- that makes hide() a no-op, plus any deferred processing() (see
-- M.processing()). Called by recording()/done()/error(), which -- unlike
-- processing() -- always cancel-and-take-over rather than defer.
local function stop_flash()
  if flashTimer then flashTimer:stop(); flashTimer = nil end
  flashing = false
  pendingState = nil
end

local function min_h() return 2 end
local function max_h() return cfg.height - 10 end

-- Symmetric envelope: 1.0 at the middle bar, tapering to 0.25 at the edges,
-- so the pill looks like a little waveform instead of a flat block.
local function bar_weight(i, n)
  local center = (n + 1) / 2
  local ratio = math.abs(i - center) / center
  if ratio > 1 then ratio = 1 end
  return 0.25 + 0.75 * (1 - ratio) ^ 1.5
end

local function bars_left()
  local total = cfg.bars * BAR_W + (cfg.bars - 1) * BAR_GAP
  return (cfg.width - total) / 2
end

local function bar_x(i)
  return bars_left() + (i - 1) * (BAR_W + BAR_GAP)
end

local function pill_element()
  return {
    type = "rectangle", action = "fill",
    frame = { x = 0, y = 0, w = cfg.width, h = cfg.height },
    roundedRectRadii = { xRadius = cfg.height / 2, yRadius = cfg.height / 2 },
    fillColor = { red = 0.02, green = 0.02, blue = 0.02, alpha = 1.0 },
  }
end

local function bar_element(i, h, color)
  return {
    type = "rectangle", action = "fill",
    frame = { x = bar_x(i), y = (cfg.height - h) / 2, w = BAR_W, h = h },
    roundedRectRadii = { xRadius = BAR_W / 2, yRadius = BAR_W / 2 },
    fillColor = color,
  }
end

-- Replaces the bars entirely while hovering rather than dimming them: at this
-- size a crossed-out waveform reads as noise, where a bare X reads as a button.
local function cancel_element()
  return {
    type = "text", text = "✕",
    textSize = cfg.height - 12, textColor = { white = 1.0 }, textAlignment = "center",
    frame = { x = 0, y = 2, w = cfg.width, h = cfg.height - 4 },
  }
end

local function redraw(heights, color)
  lastHeights, lastColor = heights, color
  hovering = (state ~= nil) and pointer_over_pill()
  local c = ensure_canvas()
  local els = { pill_element() }
  if hovering and state then
    els[#els + 1] = cancel_element()
  else
    for i = 1, cfg.bars do
      els[#els + 1] = bar_element(i, heights[i] or min_h(), color)
    end
  end
  c:replaceElements(els)
end

-- Re-renders the last frame, for a hover that arrives between animation ticks.
function M.refresh()
  if lastHeights then redraw(lastHeights, lastColor) end
end

-- Hides the pill. No-op while a done()/error() flash is in progress (that
-- flash's own timer is responsible for hiding), except that it cancels any
-- deferred processing() (see M.processing()) -- the most recent intent
-- wins, so a hide() that arrives during a flash must not have a stale
-- processing() take over once the flash ends. Otherwise idempotent: safe
-- to call on an already-hidden or never-shown canvas.
function M.hide()
  if not cfg.enabled then return end
  pendingState = nil
  if flashing then return end
  state = nil
  hovering = false -- the pointer may still be here when the pill returns
  stop_anim()
  if canvas then canvas:hide() end
end

-- Used internally by the done()/error() timers, which must hide even though
-- `flashing` is still true at the moment they fire (they clear it first).
local function force_hide()
  state = nil
  hovering = false
  stop_anim()
  if canvas then canvas:hide() end
end

-- Called by the done()/error() flash timers once flashing has been cleared.
-- If processing() was deferred while the flash was in progress (see
-- M.processing()), enter it now instead of hiding -- the capped-recording
-- bug this closes: a cap or an API failure marks the pill red for a full
-- second, and the cleanup work that follows must not cut that short just
-- because it also wants the pill.
local function end_flash()
  if pendingState == "processing" then
    pendingState = nil
    M.processing()
  else
    force_hide()
  end
end

-- Returns the current state string ("recording"/"processing") or nil, for
-- calibration/tests from the console (e.g. confirming a deferred
-- processing() actually took over once a flash finished).
function M.state()
  return state
end

local function reset_bars()
  for i = 1, cfg.bars do barHeights[i] = min_h() end
end

function M.recording()
  if not cfg.enabled then return end
  stop_flash()
  stop_anim()
  discard_canvas() -- a new dictation always gets a new window; see the top of the file
  reposition()
  state = "recording"
  reset_bars() -- rest at min height until a real level() reading arrives
  redraw(barHeights, { white = 1.0 })
  ensure_canvas():show()
end

-- Real microphone level, 0..1, fed by dictate.lua's WAV-tail reader at
-- cfg.fps. Ignored outside the recording state (e.g. a late/stale reading
-- that arrives after processing() has already taken over).
function M.level(l)
  if not cfg.enabled or state ~= "recording" then return end
  l = l or 0
  if l < 0 then l = 0 elseif l > 1 then l = 1 end
  local lo, hi = min_h(), max_h()
  for i = 1, cfg.bars do
    local w = bar_weight(i, cfg.bars)
    -- The (0.9 + 0.2 * math.random()) factor is +/-10% jitter texture on
    -- top of the real level, not a substitute for it -- it is not the
    -- random bar-height animation that was removed from the recording
    -- state; every bar still tracks `l`, just not perfectly identically.
    local target = lo + (hi - lo) * l * w * (0.9 + 0.2 * math.random())
    local prev = barHeights[i] or lo
    barHeights[i] = prev + (target - prev) * 0.6
  end
  redraw(barHeights, { white = 1.0 })
end

-- Unlike recording()/done()/error(), processing() does NOT cancel an
-- in-progress done()/error() flash: a cap ("Recording stopped: too long")
-- or an API failure that still delivers text is not itself an error, but
-- showing one already is, and it must run its full hold before cleanup's
-- own bars take over. Deferred here; entered by end_flash() once the
-- flash's own timer fires.
function M.processing()
  if not cfg.enabled then return end
  if flashing then
    pendingState = "processing"
    return
  end
  stop_anim()
  reposition()
  state = "processing"
  local color = { white = 0.55 }
  local lo, hi = min_h(), max_h()
  local function tick()
    local heights = {}
    for i = 1, cfg.bars do
      local w = bar_weight(i, cfg.bars)
      local ripple = 0.5 + 0.5 * math.sin(hs.timer.secondsSinceEpoch() * 5 + i * 0.9)
      heights[i] = lo + (hi - lo) * 0.3 * w * ripple
    end
    redraw(heights, color)
  end
  tick()
  ensure_canvas():show()
  animTimer = hs.timer.doEvery(1 / cfg.fps, tick)
end

-- A static envelope (no motion, no randomness) at a fixed level, used by
-- both done() and error() -- they differ only in color and hold time.
local function envelope_heights(level)
  local lo, hi = min_h(), max_h()
  local heights = {}
  for i = 1, cfg.bars do
    heights[i] = lo + (hi - lo) * level * bar_weight(i, cfg.bars)
  end
  return heights
end

function M.done()
  if not cfg.enabled then return end
  stop_flash()
  stop_anim()
  reposition()
  state = nil
  redraw(envelope_heights(0.6), { red = 0.35, green = 0.85, blue = 0.45 })
  ensure_canvas():show()
  flashing = true
  flashTimer = hs.timer.doAfter(0.25, function()
    flashing = false
    flashTimer = nil
    end_flash()
  end)
end

-- `msg` is accepted for API compatibility but not drawn -- the pill never
-- shows text; the existing hs.alert calls already carry the words.
function M.error(_msg)
  if not cfg.enabled then return end
  stop_flash()
  stop_anim()
  reposition()
  state = nil
  redraw(envelope_heights(0.6), { red = 0.95, green = 0.3, blue = 0.3 })
  ensure_canvas():show()
  flashing = true
  flashTimer = hs.timer.doAfter(1.0, function()
    flashing = false
    flashTimer = nil
    end_flash()
  end)
end

-- Failure panel ---------------------------------------------------------------
-- The one place this overlay shows words. Everywhere else an hs.alert carries
-- them, but a failed transcription is exactly when the option has to be visible
-- rather than discovered in a menu: the recording is sitting on disk and one
-- click re-runs it. Sits above the pill and never covers it.
local FAIL_W, FAIL_H, FAIL_GAP = 220, 52, 6
local failCanvas = nil
local failTimer = nil
local retry_cb = nil

-- Registers what "Retry?" does. Same shape as M.on_cancel: this module reports
-- the click and knows nothing about transcription.
function M.on_retry(fn)
  retry_cb = fn
end

function M.dismiss_failure()
  if failTimer then failTimer:stop(); failTimer = nil end
  if failCanvas then failCanvas:delete(); failCanvas = nil end
end

-- msg is the headline; retryable false drops the "Retry?" line, for a failure
-- with no recording worth re-running.
function M.failed(msg, retryable)
  if not cfg.enabled then return end
  M.dismiss_failure() -- rebuild every time: a long-lived canvas can go stale
  local screen = hs.mouse.getCurrentScreen() or hs.screen.mainScreen()
  if not screen then return end
  local full = screen:fullFrame()
  local pill_top = full.y + full.h - cfg.height - cfg.bottom_margin

  failCanvas = new_overlay_canvas(FAIL_W, FAIL_H, function(_, y)
    -- Bottom half is the button, top half dismisses. Halves rather than a
    -- tight glyph box, for the same reason the whole pill is the cancel target.
    if retryable and y > FAIL_H / 2 and retry_cb then
      M.dismiss_failure()
      retry_cb()
    else
      M.dismiss_failure()
    end
  end)
  failCanvas:topLeft({ x = full.x + (full.w - FAIL_W) / 2, y = pill_top - FAIL_H - FAIL_GAP })

  local els = {
    { type = "rectangle", action = "fill",
      frame = { x = 0, y = 0, w = FAIL_W, h = FAIL_H },
      roundedRectRadii = { xRadius = 10, yRadius = 10 },
      fillColor = { red = 0.02, green = 0.02, blue = 0.02, alpha = 1.0 } },
    { type = "text", text = msg or "Transcription failed",
      textSize = 13, textColor = { red = 0.95, green = 0.35, blue = 0.35 },
      textAlignment = "center",
      frame = { x = 0, y = 8, w = FAIL_W, h = 18 } },
  }
  if retryable then
    els[#els + 1] = { type = "rectangle", action = "fill",
      frame = { x = FAIL_W / 2 - 52, y = FAIL_H - 24, w = 104, h = 19 },
      roundedRectRadii = { xRadius = 9, yRadius = 9 },
      fillColor = { white = 0.22, alpha = 1.0 } }
    els[#els + 1] = { type = "text", text = "Retry  ⌃⌥R",
      textSize = 12, textColor = { white = 1.0 }, textAlignment = "center",
      frame = { x = 0, y = FAIL_H - 22, w = FAIL_W, h = 16 } }
  end
  failCanvas:replaceElements(els)
  failCanvas:show()

  -- Never left sitting on screen. Long enough to read and reach for.
  failTimer = hs.timer.doAfter(cfg.fail_panel_s or 15, function()
    failTimer = nil
    M.dismiss_failure()
  end)
end

-- Boot spinner and notice ---------------------------------------------------
-- booting(): the pill's footprint, but a rotating ring of dots instead of bars
-- or the processing ripple, so "starting up" never looks like a dictation.
-- Its own canvas (rebuilt on every show, per the header) so the recording pill
-- is untouched. notice(): a neutral panel where the failure panel sits.
local bootCanvas, bootTimer = nil, nil
local noticeCanvas, noticeTimer = nil, nil

function M.boot_done()
  if bootTimer then bootTimer:stop(); bootTimer = nil end
  if bootCanvas then bootCanvas:delete(); bootCanvas = nil end
end

function M.booting()
  if not cfg.enabled then return end
  M.boot_done()
  local screen = hs.mouse.getCurrentScreen() or hs.screen.mainScreen()
  if not screen then return end
  local full = screen:fullFrame()
  bootCanvas = new_overlay_canvas(cfg.width, cfg.height)
  bootCanvas:topLeft({
    x = full.x + (full.w - cfg.width) / 2,
    y = full.y + full.h - cfg.height - cfg.bottom_margin,
  })
  local dots, radius, t0 = 8, 7, hs.timer.secondsSinceEpoch()
  local function frame()
    local head = ((hs.timer.secondsSinceEpoch() - t0) * 9) % dots
    local els = { pill_element() }
    for i = 0, dots - 1 do
      local a = 2 * math.pi * i / dots
      local fade = 1 - (((head - i) % dots) / dots) * 0.8
      els[#els + 1] = { type = "circle", action = "fill",
        center = { x = cfg.width / 2 + radius * math.cos(a), y = cfg.height / 2 + radius * math.sin(a) },
        radius = 1.6, fillColor = { white = 1.0, alpha = fade } }
    end
    bootCanvas:replaceElements(els)
  end
  frame()
  bootCanvas:show()
  bootTimer = hs.timer.doEvery(0.06, function() if bootCanvas then frame() end end)
end

function M.notice(msg, secs)
  if not cfg.enabled then return end
  if noticeTimer then noticeTimer:stop(); noticeTimer = nil end
  if noticeCanvas then noticeCanvas:delete(); noticeCanvas = nil end
  local screen = hs.mouse.getCurrentScreen() or hs.screen.mainScreen()
  if not screen then return end
  local full = screen:fullFrame()
  local pill_top = full.y + full.h - cfg.height - cfg.bottom_margin
  local h = 34
  noticeCanvas = new_overlay_canvas(FAIL_W, h)
  noticeCanvas:topLeft({ x = full.x + (full.w - FAIL_W) / 2, y = pill_top - h - FAIL_GAP })
  noticeCanvas:replaceElements({
    { type = "rectangle", action = "fill", frame = { x = 0, y = 0, w = FAIL_W, h = h },
      roundedRectRadii = { xRadius = 10, yRadius = 10 },
      fillColor = { red = 0.02, green = 0.02, blue = 0.02, alpha = 1.0 } },
    { type = "text", text = msg, textSize = 13, textColor = { white = 0.95 },
      textAlignment = "center", frame = { x = 6, y = 8, w = FAIL_W - 12, h = 18 } },
  })
  noticeCanvas:show()
  noticeTimer = hs.timer.doAfter(secs or 2.5, function()
    noticeTimer = nil
    if noticeCanvas then noticeCanvas:delete(); noticeCanvas = nil end
  end)
end

-- Offer panel -----------------------------------------------------------------
-- "Add Gawlas?" with a countdown and an X, above the pill (where the failure
-- panel sits). Expiry commits -- doing nothing means yes -- and the X cancels.
-- Rebuilt on every offer; its ticker is a module local (see the header).
local OFFER_W, OFFER_H = 250, 34
local offerCanvas, offerTimer = nil, nil

function M.dismiss_offer()
  if offerTimer then offerTimer:stop(); offerTimer = nil end
  if offerCanvas then offerCanvas:delete(); offerCanvas = nil end
end

function M.offer(msg, secs, on_commit)
  if not cfg.enabled then return end
  M.dismiss_offer() -- a new offer replaces the old one without committing it
  local screen = hs.mouse.getCurrentScreen() or hs.screen.mainScreen()
  if not screen then return end
  local full = screen:fullFrame()
  local pill_top = full.y + full.h - cfg.height - cfg.bottom_margin
  offerCanvas = new_overlay_canvas(OFFER_W, OFFER_H, function(x)
    if x > OFFER_W - 44 then M.dismiss_offer() end -- the X; the rest of the panel is inert
  end)
  offerCanvas:topLeft({ x = full.x + (full.w - OFFER_W) / 2, y = pill_top - OFFER_H - FAIL_GAP })
  local deadline = hs.timer.secondsSinceEpoch() + (secs or 5)
  local function frame()
    local left = math.max(0, math.ceil(deadline - hs.timer.secondsSinceEpoch()))
    offerCanvas:replaceElements({
      { type = "rectangle", action = "fill", frame = { x = 0, y = 0, w = OFFER_W, h = OFFER_H },
        roundedRectRadii = { xRadius = 10, yRadius = 10 },
        fillColor = { red = 0.02, green = 0.02, blue = 0.02, alpha = 1.0 } },
      { type = "text", text = msg, textSize = 13, textColor = { white = 0.95 },
        textAlignment = "left", textLineBreak = "truncateTail",
        frame = { x = 12, y = 8, w = OFFER_W - 84, h = 18 } },
      { type = "text", text = tostring(left) .. "s", textSize = 12, textColor = { white = 0.55 },
        textAlignment = "right", frame = { x = OFFER_W - 72, y = 9, w = 30, h = 16 } },
      { type = "text", text = "✕", textSize = 15, textColor = { white = 1.0 },
        textAlignment = "center", frame = { x = OFFER_W - 38, y = 6, w = 30, h = 22 } },
    })
  end
  frame()
  offerCanvas:show()
  offerTimer = hs.timer.doEvery(0.25, function()
    if not offerCanvas then return end
    if hs.timer.secondsSinceEpoch() >= deadline then
      M.dismiss_offer()
      if on_commit then on_commit() end
    else
      frame()
    end
  end)
end

-- Cycles recording (fed a synthetic level ramp) -> processing -> done, for
-- manual checks from the console.
function M.demo()
  if not cfg.enabled then return end
  M.recording()
  local t0 = hs.timer.secondsSinceEpoch()
  demoTimers[1] = hs.timer.doEvery(1 / cfg.fps, function()
    local t = hs.timer.secondsSinceEpoch() - t0
    if t > 1.5 then
      if demoTimers[1] then demoTimers[1]:stop(); demoTimers[1] = nil end
      return
    end
    M.level(0.5 + 0.5 * math.sin(t * 6))
  end)
  demoTimers[2] = hs.timer.doAfter(1.5, function() M.processing() end)
  demoTimers[3] = hs.timer.doAfter(3.0, function() M.done() end)
end

return M
