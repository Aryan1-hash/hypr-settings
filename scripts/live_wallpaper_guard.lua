-- live_wallpaper_guard.lua — pause the mpvpaper live wallpaper when you can't
-- see it, inside Hyprland, with no polling.
--
-- Replaces mpvpaper-powersave.sh, which ran hyprctl twice and jq every second
-- for as long as the wallpaper was on (~240 processes a minute). This module
-- re-checks only when something changes (workspace switch, window opened,
-- closed, moved, fullscreened, retitled to a new class) and spawns one socat
-- only when the pause state actually flips.
--
-- Policy (same as the old script):
--   * On battery and PAUSE_ON_BATTERY=1 (default) -> paused (frozen frame).
--   * INZX or Spotify visible on the focused workspace (or pinned) -> playing
--     (they are see-through by design).
--   * Empty workspace -> playing.
--   * Any visible window whose class is not a see-through app -> paused.
--     See-through apps: ~/.config/hypr-settings/transparent-apps.conf.
--
-- Settings: ~/.config/hypr-settings/live-wallpaper.conf
--   PAUSE_ON_BATTERY=0  keep animating on battery too
-- live-wallpaper.sh writes $XDG_RUNTIME_DIR/hypr-settings-live.running while
-- mpvpaper is up and pokes refresh() through hyprctl eval:
--   hyprctl eval 'local ok,m=pcall(require,"live_wallpaper_guard") if ok then m.refresh() end'
-- Note: unplugging the charger is noticed at the next window/workspace change.

local M = {}

local HOME = os.getenv("HOME") or ""
local CFG = (os.getenv("XDG_CONFIG_HOME") or (HOME .. "/.config")) .. "/hypr-settings"
local RUN = os.getenv("XDG_RUNTIME_DIR") or "/tmp"
local RUNNING = RUN .. "/hypr-settings-live.running"
local SOCK = RUN .. "/mpvpaper.sock"
local AC = "/sys/class/power_supply/AC/online"

local DEFAULT_SEE_THROUGH = {
  "kitty", "alacritty", "foot", "wezterm", "org.hyde.hyprsettings", "dolphin",
  "thunar", "nautilus", "pcmanfm", "nemo", "com.inzx.inzx", "spotify",
}
local MEDIA = { ["com.inzx.inzx"] = true, ["spotify"] = true, ["com.spotify.client"] = true }

local state = nil      -- last pause value sent (true/false), nil = unknown
local pending = false  -- a debounced re-check is queued

local function read_file(p)
  local f = io.open(p, "r")
  if not f then return nil end
  local s = f:read("a"); f:close(); return s
end

local function see_through_patterns()
  local s = read_file(CFG .. "/transparent-apps.conf")
  if not s then return DEFAULT_SEE_THROUGH end
  local out = {}
  for raw in s:gmatch("[^\n]+") do
    local line = raw:gsub("^%s+", ""):gsub("%s+$", "")   -- Lua 5.5: loop vars are const
    if line ~= "" and not line:match("^#") then out[#out + 1] = line:lower() end
  end
  return #out > 0 and out or DEFAULT_SEE_THROUGH
end

local function pause_on_battery()
  local s = read_file(CFG .. "/live-wallpaper.conf") or ""
  return not s:match("PAUSE_ON_BATTERY%s*=%s*0")
end

local function on_battery()
  local s = read_file(AC)
  return s ~= nil and s:match("^0") ~= nil
end

local function is_see_through(class, pats)
  for _, p in ipairs(pats) do
    if class:find(p, 1, true) then return true end
  end
  return false
end

local function want_pause()
  if pause_on_battery() and on_battery() then return true end
  local ws = hl.get_active_workspace()
  local wins = (ws and ws:get_windows()) or {}
  local pats = see_through_patterns()
  for _, w in ipairs(hl.get_windows() or {}) do  -- pinned media floats over every workspace
    if w.pinned and w.mapped ~= false and not w.hidden and MEDIA[(w.class or ""):lower()] then
      return false
    end
  end
  local any_opaque = false
  for _, w in ipairs(wins) do
    if w.mapped ~= false and not w.hidden then
      local c = (w.class or ""):lower()
      if MEDIA[c] then return false end
      if not is_see_through(c, pats) then any_opaque = true end
    end
  end
  return any_opaque
end

local function send(pause)
  local v = pause and "true" or "false"
  hl.exec_cmd(string.format(
    "printf '%%s\\n' '{\"command\":[\"set_property\",\"pause\",%s]}' | socat - '%s'", v, SOCK))
  state = pause
end

M.want_pause = want_pause   -- for debugging via hyprctl eval

function M.check()
  pending = false
  local f = io.open(RUNNING, "r")
  if not f then state = nil; return end
  f:close()
  local ok, p = pcall(want_pause)
  if ok and p ~= state then send(p) end
end

-- coalesce bursts (a window open fires several events, class arrives late)
local function queue()
  if pending then return end
  pending = true
  hl.timer(function() pcall(M.check) end, { timeout = 200, type = "oneshot" })
end

function M.refresh()   -- called by live-wallpaper.sh after start/stop
  state = nil
  queue()
end

function M.setup()
  -- Bring the saved live wallpaper back at login (fires once per session, not
  -- on config reloads). The script exits at once if live wallpaper is off.
  pcall(hl.on, "hyprland.start", function()
    hl.exec_cmd("bash '" .. (os.getenv("XDG_DATA_HOME") or (HOME .. "/.local/share"))
      .. "/hypr-settings/live-wallpaper.sh' restore")
  end)
  for _, ev in ipairs({ "workspace.active", "window.open", "window.close", "window.destroy",
                        "window.move_to_workspace", "window.fullscreen", "window.class",
                        "window.pin", "window.minimize", "monitor.focused" }) do
    pcall(hl.on, ev, queue)
  end
  queue()
end

return M
