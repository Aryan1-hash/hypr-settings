#!/usr/bin/env bash
# coffee.sh — Waybar "coffee" button: keep the screen awake.
#
# While ON, hypridle runs none of its steps (dim, lock, screen off, suspend).
# Uses `systemd-inhibit --what=idle`, which hypridle obeys
# (ignore_systemd_inhibit = false). Waybar's built-in idle_inhibitor relies on
# the bar's own surface, which Hyprland does not reliably honour and which
# resets whenever Waybar reloads; this lock survives Waybar reloads.
# The lid action is not affected (lid-handler.sh decides that).
#
# Cost: ON = one sleeping process, no wakeups. OFF = nothing running.
#   coffee.sh toggle | on | off | status (Waybar JSON)
PIDF="${XDG_RUNTIME_DIR:-/tmp}/hypr-settings-coffee.pid"
SIG=9   # Waybar custom/coffee "signal"

is_on() { [ -f "$PIDF" ] && kill -0 "$(cat "$PIDF" 2>/dev/null)" 2>/dev/null; }
refresh() { pkill -RTMIN+$SIG -x waybar 2>/dev/null; true; }

turn_on() {
  is_on && return
  # setsid: own process group, so "off" can kill inhibit + its sleep together
  setsid systemd-inhibit --what=idle --who="Coffee (Waybar)" \
    --why="Keep the screen awake" sleep infinity >/dev/null 2>&1 </dev/null &
  echo $! >"$PIDF"
}
turn_off() {
  is_on && kill -- "-$(cat "$PIDF")" 2>/dev/null
  rm -f "$PIDF"
}

case "${1:-status}" in
  toggle) if is_on; then turn_off; else turn_on; fi; refresh ;;
  on)     turn_on; refresh ;;
  off)    turn_off; refresh ;;
  status)
    if is_on; then
      printf '{"text":"%s","alt":"activated","class":"activated","tooltip":"Coffee ON: screen will not dim, lock, turn off or sleep"}\n' "󰅶"
    else
      printf '{"text":"%s","alt":"deactivated","class":"deactivated","tooltip":"Coffee off: normal idle timeouts"}\n' "󰛊"
    fi ;;
esac
