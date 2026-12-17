#!/usr/bin/env bash
# lid-handler.sh close|open — runs the chosen action when the laptop lid closes
# or opens. systemd-logind is set to ignore the lid, so Hyprland owns it; the
# action is read LIVE from ~/.config/hypr-settings/lid.conf, so the settings app
# can change it without reloading Hyprland.
#
#   ACTION=suspend     lock, then sleep            (Windows "Sleep")
#   ACTION=lock-off    lock + turn the screen off  (stays awake, saves power)
#   ACTION=screen-off  just turn the screen off
#   ACTION=nothing     do nothing
#
# Opening the lid ALWAYS wakes the screen, whatever the close action was.
set -u
CONF="${XDG_CONFIG_HOME:-$HOME/.config}/hypr-settings/lid.conf"
LOG="${XDG_DATA_HOME:-$HOME/.local/share}/hypr-settings/logs/lid.log"
ACTION=suspend
# shellcheck source=/dev/null
[ -f "$CONF" ] && . "$CONF"

mkdir -p "$(dirname "$LOG")" 2>/dev/null
log() { printf '%s  lid %s (action=%s)\n' "$(date '+%F %T')" "$*" "$ACTION" >>"$LOG"; }

# Make hyprctl reachable from the switch-bind context.
if [ -z "${HYPRLAND_INSTANCE_SIGNATURE:-}" ]; then
  hd="${XDG_RUNTIME_DIR:-/run/user/$(id -u)}/hypr"
  [ -d "$hd" ] && export HYPRLAND_INSTANCE_SIGNATURE="$(ls -t "$hd" 2>/dev/null | head -1)"
fi

lock() { pgrep -x hyprlock >/dev/null 2>&1 || setsid -f hyde-shell lockscreen.sh >/dev/null 2>&1; }

# The internal laptop panel (first enabled eDP/LVDS/DSI). Empty when the panel is
# disabled: then the lid must not touch anything, and in particular must never
# blank an external monitor (that used to happen in "external only" mode).
_panel() {
  hyprctl monitors -j 2>/dev/null \
    | jq -r '[.[] | select(.name|test("^(eDP|LVDS|DSI)";"i"))][0].name // empty' 2>/dev/null
}

_dpms_on() {   # prints true/false for panel $1
  hyprctl monitors -j 2>/dev/null | jq -r --arg p "$1" '.[]|select(.name==$p)|.dpmsStatus' 2>/dev/null
}
# Hyprland 0.57 (Dec 2026 build): hl.dsp.dpms takes ONE table with an explicit
# action. The old 2-argument form hl.dsp.dpms("on", name) now errors out, and an
# unknown action word silently TOGGLES every monitor, so only ever pass on/off.
_set_dpms() {  # panel, on|off
  [ -n "$1" ] && hyprctl dispatch "hl.dsp.dpms({action=\"$2\", monitor=\"$1\"})" >/dev/null 2>&1
}

screen_off() { local p; p=$(_panel); [ -n "$p" ] && _set_dpms "$p" off; }

# Reliably wake the panel (retry once, check the real state), then restore
# brightness in case hypridle had dimmed it to 1%.
screen_on() {
  local p; p=$(_panel)
  if [ -n "$p" ]; then
    [ "$(_dpms_on "$p")" = "false" ] && _set_dpms "$p" on; sleep 0.3
    [ "$(_dpms_on "$p")" = "false" ] && _set_dpms "$p" on; sleep 0.2
  fi
  brightnessctl -r >/dev/null 2>&1 || brightnessctl set 60% >/dev/null 2>&1
}

case "${1:-}" in
  close)
    log close
    case "$ACTION" in
      suspend)    lock; sleep 0.3; systemctl suspend ;;
      lock-off)   lock; sleep 0.5; screen_off ;;
      screen-off) screen_off ;;
      nothing)    : ;;
    esac ;;
  open)
    log open
    screen_on ;;
esac
