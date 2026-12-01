-- Control+Option+D: a one-line box for typing a word straight into the
-- dictionary. Sits where the pill sits, takes keyboard focus, and hands the
-- focus back to the app it came from when it closes. This module is a view: it
-- parses the line with dictate_core and reports the change through on_change,
-- so it knows nothing about how the dictionary is saved.
local core = require("dictate_core")

local M = {}

local cfg = { width = 280, height = 40, bottom_margin = 10 } -- bottom_margin follows the pill
local on_change = nil
local wv = nil           -- the webview, nil while closed
local uc = nil           -- its usercontent controller (message port from JS)
local prev_app = nil     -- frontmost app when the box opened
local closing = false

local HTML = [[
<!doctype html><html><head><meta charset="utf-8"><style>
html,body{margin:0;height:100%;background:transparent;overflow:hidden;font:13px -apple-system,sans-serif}
.box{box-sizing:border-box;height:100%;background:#050505;border-radius:14px;padding:0 14px;
 display:flex;flex-direction:column;justify-content:center}
input{all:unset;color:#fff;font-size:14px;width:100%;caret-color:#fff}
input::placeholder{color:#8a8a8a}
.err{color:#ff5a5a;font-size:11px;line-height:12px;height:0;overflow:hidden}
.err.on{height:12px;margin-top:2px}
</style></head><body><div class="box"><input id="i" autofocus autocomplete="off" spellcheck="false"
 placeholder="Add a word &mdash; or  heard > Word"><div class="err" id="e"></div></div>
<script>
var i=document.getElementById('i'),e=document.getElementById('e');
function post(m){window.webkit.messageHandlers.quickadd.postMessage(m)}
i.addEventListener('keydown',function(k){
 if(k.key==='Enter'){k.preventDefault();post({submit:i.value})}
 else if(k.key==='Escape'){k.preventDefault();post({close:true})}
 else{e.className='err'}
});
function showError(t){e.textContent=t;e.className='err on'}
i.focus();
</script></body></html>]]

function M.configure(overlay_cfg, opts)
  if type(overlay_cfg) == "table" and overlay_cfg.bottom_margin then cfg.bottom_margin = overlay_cfg.bottom_margin end
  on_change = opts and opts.on_change
end

function M.is_open() return wv ~= nil and not closing end

-- Timers are held here: Hammerspoon collects an unreferenced hs.timer, which
-- would silently drop a focus-loss check and strand the box on screen.
local held = {}
local function hold(delay, fn)
  local t
  t = hs.timer.doAfter(delay, function() held[t] = nil; fn() end)
  held[t] = true
end

-- Deferred by a tick: close() is reached from inside the webview's own script
-- message callback, and deleting a WKWebView mid-dispatch can crash.
function M.close()
  if not wv or closing then return end
  closing = true
  hold(0, function()
    local w, back = wv, prev_app
    wv, prev_app, uc, closing = nil, nil, nil, false
    if w then w:delete() end
    if back and back:isRunning() then back:activate() end
  end)
end

local function hammerspoon_frontmost()
  local front = hs.application.frontmostApplication()
  return front and front:pid() == hs.processInfo.processID
end

-- Where the pill sits: bottom-centre of the screen the mouse is on, over the Dock.
local function box_frame()
  local screen = hs.mouse.getCurrentScreen() or hs.screen.mainScreen()
  local full = screen:fullFrame()
  return {
    x = full.x + (full.w - cfg.width) / 2,
    y = full.y + full.h - cfg.height - cfg.bottom_margin,
    w = cfg.width, h = cfg.height,
  }
end

local function submit(text)
  local change, err = core.parse_quickadd(text)
  if not change then
    if wv then wv:evaluateJavaScript("showError(" .. hs.json.encode({ err }):sub(2, -2) .. ")") end
    return
  end
  M.close()
  if on_change then on_change(change) end
end

function M.open()
  if wv then return end
  prev_app = hs.application.frontmostApplication()
  uc = hs.webview.usercontent.new("quickadd")
  uc:setCallback(function(msg)
    local b = msg.body
    if type(b) ~= "table" then return end
    if b.close then M.close() elseif type(b.submit) == "string" then submit(b.submit) end
  end)
  wv = hs.webview.new(box_frame(), {}, uc)
  wv:windowStyle({ "borderless" })
  wv:transparent(true)
  wv:allowTextEntry(true)
  wv:level(hs.canvas.windowLevels.overlay)
  local wb = hs.canvas.windowBehaviors
  wv:behavior(wb.canJoinAllSpaces | wb.stationary)
  wv:shadow(false)
  -- Losing focus closes, but not back to the old app: whatever took focus has
  -- it. Checked after a beat because focus is briefly unsettled while opening.
  wv:windowCallback(function(action)
    if action ~= "focusChange" then return end
    local mine = wv
    hold(0.2, function()
      if wv ~= mine or not mine then return end
      -- Frontmost-app test, not hs.window.focusedWindow(): that asks another
      -- app over the accessibility API and can stall Hammerspoon for seconds.
      if not hammerspoon_frontmost() then prev_app = nil; M.close() end
    end)
  end)
  wv:html(HTML)
  wv:show()
  local w = wv:hswindow()
  if w then w:focus() end
  -- If activation failed no focusChange will ever fire; do not leave an
  -- unfocused, unclosable box up.
  local mine = wv
  hold(0.5, function()
    if wv == mine and mine and not hammerspoon_frontmost() then prev_app = nil; M.close() end
  end)
end

return M
