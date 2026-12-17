-- waybar_autohide.lua — Windows-style auto-hide for Waybar, inside Hyprland.
--
-- Replaces the old waybar-autohide.sh loop (hyprctl cursorpos + sleep every
-- 60 ms, hyprctl monitors | jq once a second: ~2000 forks a minute). This runs
-- in Hyprland's own Lua state (required from hyprland.lua): one repeating
-- hl.timer reads the cursor and the bar's reserved area in-process, so a tick
-- spawns nothing. A process is spawned only when the bar has to change
-- (pkill -USR1 waybar), and when the bars disagree across monitors
-- (pkill -USR2 waybar reloads them all shown, back in lockstep).
--
-- While ENABLED=0 no timer exists at all.
--
-- Tunables: ~/.config/hypr-settings/autohide.conf (written by Hyprland Settings)
--   ENABLED     1 to auto-hide, 0 to leave the bar alone       (default 0)
--   REVEAL_AT   px from the top that reveals the bar           (default 3)
--   HIDE_BELOW  px below which the bar may hide                (default 45)
--   HIDE_DELAY  seconds to wait after leaving before hiding    (default 0.5)
--   POLL        seconds between cursor checks                  (default 0.06)
--
-- Live control (what the settings app runs after writing the conf):
--   hyprctl eval 'local ok,m=pcall(require,"waybar_autohide") if ok then m.apply(true) end'
-- A config reload also re-applies it (a reload starts a fresh Lua state).
-- Log: ~/.local/share/hypr-settings/logs/autohide.log
-- Status for the app: $XDG_RUNTIME_DIR/waybar-autohide.state ("running"/"stopped")

local M = {}

local HOME = os.getenv("HOME") or ""
local CONF = (os.getenv("XDG_CONFIG_HOME") or (HOME .. "/.config")) .. "/hypr-settings/autohide.conf"
local LOG = (os.getenv("XDG_DATA_HOME") or (HOME .. "/.local/share")) .. "/hypr-settings/logs/autohide.log"
local STATE = (os.getenv("XDG_RUNTIME_DIR") or "/tmp") .. "/waybar-autohide.state"

local TOGGLE_SETTLE_MS = 700    -- after SIGUSR1, give Waybar time before trusting reserved
local RELOAD_SETTLE_MS = 2500   -- after SIGUSR2, Waybar recreates its bars
local RESYNC_MS = 1000          -- compare our idea of the bar with reality this often

local function log(msg)
  local f = io.open(LOG, "a")
  if f then f:write(os.date("%Y-%m-%d %H:%M:%S"), "  [lua] ", msg, "\n"); f:close() end
end

local function write_state(s)
  local f = io.open(STATE, "w")
  if f then f:write(s, "\n"); f:close() end
end

local function read_conf()
  local c = { ENABLED = 0, REVEAL_AT = 3, HIDE_BELOW = 45, HIDE_DELAY = 0.5, POLL = 0.06 }
  local f = io.open(CONF, "r")
  if f then
    for line in f:lines() do
      local k, v = line:match("^%s*(%u[%u_]*)%s*=%s*([%d.]+)")
      if k and c[k] ~= nil and tonumber(v) then c[k] = tonumber(v) end
    end
    f:close()
  end
  return c
end

-- ---------------------------------------------------------------- reality
local function top_reserved(m)
  local r = m.reserved
  if type(r) == "table" then return tonumber(r.top or r[2]) or 0 end
  return tonumber(r) or 0
end

-- 1 = bar shown on every monitor, 0 = hidden everywhere, "m" = mixed
local function bar_state()
  local shown, total = 0, 0
  for _, m in ipairs(hl.get_monitors() or {}) do
    total = total + 1
    if top_reserved(m) > 0 then shown = shown + 1 end
  end
  if total > 0 and shown == total then return 1 end
  if shown > 0 then return "m" end
  return 0
end

local function waybar_up()
  for _, l in ipairs(hl.get_layers() or {}) do
    if l.namespace == "waybar" then return true end
  end
  return false
end

-- ---------------------------------------------------------------- state
local timer          -- HL.Timer while running, nil otherwise
local cfg            -- tunables in effect
local tick_ms = 60
local visible = 1    -- what we believe the bar is
local leave_left = -1 -- ticks left before hiding; -1 = no hide pending
local hold_left = 0  -- ticks to wait before the next resync (a signal is in flight)
local resync_left = 0
local errors = 0

local function ticks(ms) return math.max(1, math.ceil(ms / tick_ms)) end

-- Flip every bar. Returns false (and changes nothing) if Waybar is not up.
local function toggle()
  if not waybar_up() then return false end
  hl.exec_cmd("pkill -USR1 -x waybar")
  hold_left = ticks(TOGGLE_SETTLE_MS)
  return true
end

-- SIGUSR1 flips every bar at once, so a mixed state (a monitor hot-plugged
-- while hidden gets a fresh, shown bar) can never be fixed by toggling.
-- SIGUSR2 reloads Waybar, recreating every bar shown.
local function resync_bars()
  if not waybar_up() then return end
  hl.exec_cmd("pkill -USR2 -x waybar")
  hold_left = ticks(RELOAD_SETTLE_MS)
  log("bars were out of sync across monitors; reloaded waybar")
end

local function tick()
  local p = hl.get_cursor_pos()
  if p then
    local m = hl.get_monitor_at_cursor()
    local y = p.y - ((m and m.y) or 0)
    if y <= cfg.REVEAL_AT then
      if visible == 0 and toggle() then visible = 1 end
      leave_left = -1
    elseif y <= cfg.HIDE_BELOW then
      leave_left = -1          -- over the revealed bar: keep it
    elseif visible == 1 then
      if leave_left < 0 then
        leave_left = ticks(cfg.HIDE_DELAY * 1000)
      else
        leave_left = leave_left - 1
        if leave_left <= 0 then
          if toggle() then visible = 0 end
          leave_left = -1
        end
      end
    end
  end

  if hold_left > 0 then hold_left = hold_left - 1; return end
  resync_left = resync_left - 1
  if resync_left > 0 then return end
  resync_left = ticks(RESYNC_MS)
  local actual = bar_state()
  if actual == "m" then
    resync_bars(); visible = 1; leave_left = -1
  elseif actual ~= visible then
    -- Reality drifted (Waybar restarted shown, or not up yet): adopt it,
    -- the cursor logic re-hides on the next pass if needed.
    visible = actual
  end
end

local function safe_tick()
  local ok, err = pcall(tick)
  if not ok then
    errors = errors + 1
    log("error: " .. tostring(err))
    if errors >= 5 then
      log("too many errors; auto-hide stopped (bar left as is)")
      M.stop(false)
    end
  end
end

-- ---------------------------------------------------------------- control
function M.start()
  if timer then return end
  cfg = read_conf()
  tick_ms = math.max(16, math.floor((cfg.POLL or 0.06) * 1000 + 0.5))
  local s = bar_state()
  visible = (s == 0) and 0 or 1
  leave_left, hold_left, resync_left, errors = -1, 0, 1, 0
  timer = hl.timer(safe_tick, { timeout = tick_ms, type = "repeat" })
  write_state("running")
  log(string.format("started in Hyprland (reveal<=%s hide>%s delay=%ss poll=%dms)",
    cfg.REVEAL_AT, cfg.HIDE_BELOW, cfg.HIDE_DELAY, tick_ms))
end

-- show = put the bar back on every monitor
function M.stop(show)
  local was = timer ~= nil
  if timer then pcall(timer.set_enabled, timer, false); timer = nil end
  write_state("stopped")
  if show then
    local s = bar_state()
    -- A toggle still in flight: trust what we asked for, not the old reserved.
    if was and hold_left > 0 then s = visible end
    if s == 0 then toggle() elseif s == "m" then resync_bars() end
  end
  if was then log("stopped" .. (show and "; bar shown" or "")) end
end

-- Re-read the conf and start, restart (new tunables) or stop.
-- show_if_off: when disabled, also make sure the bar is visible.
function M.apply(show_if_off)
  local ok, err = pcall(function()
    local c = read_conf()
    if c.ENABLED == 1 then
      if timer then M.stop(false) end
      M.start()
    else
      M.stop(show_if_off)
    end
  end)
  if not ok then log("error in apply: " .. tostring(err)) end
end

function M.running() return timer ~= nil end

-- From hyprland.lua, at login and on every reload. Disabled = no timer and
-- no signals (at login Waybar is not up yet, so nothing to fix).
function M.setup() M.apply(false) end

return M
