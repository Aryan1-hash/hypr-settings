-- laptop_display_guard.lua — never leave the laptop with no lit screen.
--
-- Runs INSIDE Hyprland (required from hyprland.lua): no daemon, no polling, no
-- extra process. It only wakes up on Hyprland's own monitor events, a config
-- reload, and login. When no real external monitor is left on, the built-in
-- panel (eDP/LVDS/DSI) is brought back: enabled, un-mirrored, DPMS on,
-- backlight up, and monitors.lua/.conf are saved with it on.
--
-- While any external monitor is on, the panel is left exactly as you set it.
-- DPMS/brightness are forced on only when a monitor was just removed (or at
-- login / on the panic key), so idle or lid screen-off is never fought.
--
-- Panic key: SUPER + CTRL + ALT + P, or the Fn "display" key (works when locked).
-- Log (only written when it acts): ~/.local/share/hypr-settings/logs/display-guard.log

local M = {}

local HOME = os.getenv("HOME") or ""
local HYPR = (os.getenv("XDG_CONFIG_HOME") or (HOME .. "/.config")) .. "/hypr"
local LOG = (os.getenv("XDG_DATA_HOME") or (HOME .. "/.local/share")) .. "/hypr-settings/logs/display-guard.log"

local SETTLE_MS = 1000   -- a cable flap / input switch reconnects within this
local VERIFY_MS = 600    -- re-check after acting; retry if it did not take
local MAX_TRIES = 4

local function log(msg)
  local f = io.open(LOG, "a")
  if f then f:write(os.date("%Y-%m-%d %H:%M:%S"), "  [lua] ", msg, "\n"); f:close() end
end

local function starts(n, prefixes)
  for _, p in ipairs(prefixes) do
    if n:sub(1, #p):lower() == p:lower() then return true end
  end
  return false
end
local function is_panel(n) return starts(n, { "eDP", "LVDS", "DSI" }) end
local function is_virtual(n) return starts(n, { "FALLBACK", "HEADLESS", "WAYLAND", "X11", "VIRTUAL", "NOOP" }) end

-- -> panel (HL.Monitor or nil), number of usable external monitors
local function scan()
  local panel, all = nil, hl.get_monitors({ all = true }) or {}
  for _, m in ipairs(all) do
    if is_panel(m.name) and not panel then panel = m end
  end
  local ext = 0
  for _, m in ipairs(all) do
    if not is_panel(m.name) and not is_virtual(m.name) and m.enabled then
      -- An external that only mirrors something while the panel is off may be
      -- mirroring the dark panel: do not count it as a screen you can use.
      if not m.is_mirror or (panel and panel.enabled) then ext = ext + 1 end
    end
  end
  return panel, ext
end

local function needs_enable(p) return (not p.enabled) or p.is_mirror end

local function lua_str(s) return string.format("%q", s) end

-- ---------------------------------------------------------------- saving
-- nwg-displays writes monitors.lua + monitors.conf; drop the panel's
-- disable/mirror so a reload or the next login also comes up with it on.
local function read(path)
  local f = io.open(path, "r"); if not f then return nil end
  local s = f:read("a"); f:close(); return s
end

local function write_atomic(path, s)
  local tmp = path .. ".guard-tmp"
  local f = io.open(tmp, "w"); if not f then return false end
  f:write(s); f:close()
  local old = read(path)
  if old then local b = io.open(path .. ".guard-bak", "w"); if b then b:write(old); b:close() end end
  return os.rename(tmp, path)
end

local function fix_lua(src, targets)
  return (src:gsub("hl%.monitor%(%b{}%)", function(blk)
    local out = blk:match('output%s*=%s*"([^"]*)"')
    if not (out and targets[out]) then return blk end
    if not (blk:find("disabled%s*=%s*true") or blk:find("mirror%s*=")) then return blk end
    blk = blk:gsub("\n?[ \t]*disabled%s*=%s*true[ \t]*,?", "")
    blk = blk:gsub('\n?[ \t]*mirror%s*=%s*"[^"]*"[ \t]*,?', "")
    local adds = {}
    if not blk:find("mode%s*=") then adds[#adds + 1] = 'mode = "preferred"' end
    if not blk:find("position%s*=") then adds[#adds + 1] = 'position = "auto"' end
    if not blk:find("scale%s*=") then adds[#adds + 1] = "scale = 1" end
    if #adds > 0 then
      blk = blk:gsub('(output%s*=%s*"[^"]*")%s*,?', function(o)
        return o .. ",\n    " .. table.concat(adds, ",\n    ") .. ","
      end, 1)
    end
    blk = blk:gsub(",(%s*)}%)$", "%1})")
    return blk
  end))
end

local function fix_conf(src, targets)
  local out = {}
  for raw in (src .. (src:sub(-1) == "\n" and "" or "\n")):gmatch("(.-)\n") do
    local line = raw
    local pre, sel, rest = line:match("^(%s*monitor%s*=%s*)([^,]-)%s*,(.*)$")
    if sel and targets[sel] then
      local r = rest:lower():gsub("%s", "")
      if r:find("^disable") or ("," .. r .. ","):find(",mirror,") then
        line = pre .. sel .. ",preferred,auto,1"
      end
    end
    out[#out + 1] = line
  end
  return table.concat(out, "\n") .. "\n"
end

local function persist(p)
  local targets = { [p.name] = true }
  if p.description and p.description ~= "" then targets["desc:" .. p.description] = true end
  for _, item in ipairs({ { "monitors.lua", fix_lua }, { "monitors.conf", fix_conf } }) do
    local path = HYPR .. "/" .. item[1]
    local src = read(path)
    if src then
      local new = item[2](src, targets)
      if new ~= src then
        if write_atomic(path, new) then
          log("saved: " .. item[1] .. " no longer turns " .. p.name .. " off (backup .guard-bak)")
        else
          log("could not rewrite " .. path)
        end
      end
    end
  end
end

-- ---------------------------------------------------------------- actions
local function enable_panel(p)
  local spec = 'disabled=false, mode="preferred", position="auto", scale=1, transform=0, mirror=""'
  local sels = { p.name }
  if p.description and p.description ~= "" then sels[2] = "desc:" .. p.description end
  for _, sel in ipairs(sels) do
    -- re-sending a selector MERGES into its old rule, so disabled=false is explicit
    local fn = load("hl.monitor({output=" .. lua_str(sel) .. ", " .. spec .. "})")
    if fn then pcall(fn) end
  end
  pcall(hl.exec_scheduled_prop_refresh_immediately)
end

local function dpms_on(name)
  -- Always an explicit action: an unknown word silently TOGGLES every monitor,
  -- and the old 2-argument form errors out since the Dec 2026 update.
  pcall(hl.dispatch, hl.dsp.dpms({ action = "on", monitor = name }))
end

-- One short-lived shell, only when we actually wake the panel.
local BRIGHT_CMD = [[sh -c 'b=$(brightnessctl g) m=$(brightnessctl m) && [ $((b*20)) -lt "$m" ] && { brightnessctl -q -r; b=$(brightnessctl g); [ $((b*20)) -lt "$m" ] && brightnessctl -q set 40%%; }' ]]

local busy = 0   -- os.time() of the running fix; stale after 5 s so it can never wedge

-- Bring the panel up; verify on a timer and retry. force = even with externals.
local function bring_up(reason, wake, force, try)
  try = try or 1
  local p, ext = scan()
  if not p then return end
  if ext > 0 and not force then busy = 0; return end
  if needs_enable(p) then
    if try == 1 then
      log(reason .. ": enabling " .. p.name .. " (externals on: " .. ext .. ")")
      persist(p)
    end
    enable_panel(p)
    wake = true
  end
  if wake and not p.dpms_status then dpms_on(p.name) end
  if wake and try == 1 then hl.exec_cmd(BRIGHT_CMD) end
  if force and try == 1 then
    for _, m in ipairs(hl.get_monitors() or {}) do
      if not m.dpms_status then dpms_on(m.name) end
    end
  end
  busy = os.time()
  hl.timer(function()
    local q, e = scan()
    if not q or (e > 0 and not force) then busy = 0; return end
    local ok = not needs_enable(q) and (not wake or q.dpms_status)
    if ok then
      busy = 0
      if try > 1 or reason ~= "reload" then log(reason .. ": " .. q.name .. " is on") end
    elseif try < MAX_TRIES then
      log(reason .. ": attempt " .. try .. " did not take, retrying")
      bring_up(reason, wake, force, try + 1)
    else
      busy = 0
      log("ERROR " .. reason .. ": " .. q.name .. " still off; reloading config")
      hl.exec_cmd("hyprctl reload")
    end
  end, { timeout = VERIFY_MS, type = "oneshot" })
end

-- A check: act if no external screen is on. wake = a monitor just went away.
local function check(reason, wake)
  if os.time() - busy < 5 then return end
  local ok, err = pcall(function()
    local p, ext = scan()
    if not p or ext > 0 then return end
    if needs_enable(p) or wake then
      bring_up(reason, wake, false)
    end
  end)
  if not ok then log("error in " .. reason .. ": " .. tostring(err)) end
end

-- Debounced: every removal restarts the settle window, so a flapping cable acts once.
local gen = 0
local function later(ms, reason, wake)
  gen = gen + 1
  local mine = gen
  hl.timer(function() if mine == gen then check(reason, wake) end end, { timeout = ms, type = "oneshot" })
end

function M.force()
  local ok, err = pcall(function()
    local p = scan()
    if not p then log("force: no laptop panel found"); return end
    log("force (panic key)")
    bring_up("force", true, true)
  end)
  if not ok then log("error in force: " .. tostring(err)) end
end

M.check = check
M._fix_lua, M._fix_conf = fix_lua, fix_conf   -- for tests

function M.setup()
  hl.on("monitor.removed", function() later(SETTLE_MS, "monitor-removed", true) end)
  hl.on("config.reloaded", function() later(300, "reload", false) end)
  hl.on("hyprland.start", function() later(1500, "login", true) end)
  local opts = { locked = true, description = "[Display] force the laptop screen on" }
  pcall(hl.bind, "SUPER + CTRL + ALT + P", M.force, opts)
  pcall(hl.bind, "XF86Display", M.force, opts)
  -- Covers the reload that loaded this file (and a reload with no HDMI).
  later(300, "reload", false)
end

return M
