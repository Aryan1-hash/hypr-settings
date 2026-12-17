#!/usr/bin/env bash
# live-wallpaper.sh — manage a low-resource mpvpaper live wallpaper.
#
#   live-wallpaper.sh start <video>   start mpvpaper (hwdec, no-audio, loop)
#   live-wallpaper.sh restore         at login: start the saved video again, if enabled
#   live-wallpaper.sh stop            stop it and restore the static wallpaper
#   live-wallpaper.sh status          print running/stopped
#
# Pausing is done inside Hyprland by ~/.config/hypr/live_wallpaper_guard.lua
# (event-driven, no polling): it pauses on battery and when an opaque window
# covers the desktop, and keeps playing behind see-through apps (INZX/Spotify
# included). See transparent-apps.conf for the see-through list.
#
# Lighter playback: a video above 1080p, above 30 fps, or in a codec this
# Intel GPU can't decode in hardware (AV1 and others) is converted once, in the
# background at lowest priority, to H.264 <=1080p 24 fps, cached in
# ~/.cache/hypr-settings/live/. The original plays until the copy is ready.
set -u

DIR="$(cd "$(dirname "$0")" && pwd)"  # scripts live together
SOCK="${XDG_RUNTIME_DIR:-/tmp}/mpvpaper.sock"
RUNNING="${XDG_RUNTIME_DIR:-/tmp}/hypr-settings-live.running"
STATEFILE="${XDG_CONFIG_HOME:-$HOME/.config}/hypr-settings/live-wallpaper.conf"
CACHE="${XDG_CACHE_HOME:-$HOME/.cache}/hypr-settings/live"
LOG="$DIR/logs/live-wallpaper.log"
log() { mkdir -p "$(dirname "$LOG")"; printf '%s  %s\n' "$(date '+%F %T')" "$*" >>"$LOG"; }

if [ -z "${HYPRLAND_INSTANCE_SIGNATURE:-}" ]; then
  hd="${XDG_RUNTIME_DIR:-/run/user/$(id -u)}/hypr"
  [ -d "$hd" ] && export HYPRLAND_INSTANCE_SIGNATURE="$(ls -t "$hd" 2>/dev/null | head -1)"
fi
export WAYLAND_DISPLAY="${WAYLAND_DISPLAY:-wayland-1}"

poke_guard() {
  hyprctl eval 'local ok,m=pcall(require,"live_wallpaper_guard") if ok then m.refresh() end' >/dev/null 2>&1 || true
}

stop_live() {
  pkill -f mpvpaper-powersave.sh 2>/dev/null   # old polling helper, if still around
  pkill -x mpvpaper 2>/dev/null
  rm -f "$SOCK" "$RUNNING"
}

# Keep PAUSE_ON_BATTERY (and any other keys) when rewriting the state file.
write_state() {  # ENABLED [VIDEO]
  mkdir -p "$(dirname "$STATEFILE")"
  local keep=""
  [ -f "$STATEFILE" ] && keep=$(grep -vE '^(ENABLED|VIDEO)=' "$STATEFILE")
  { printf 'ENABLED=%s\n' "$1"; [ -n "${2:-}" ] && printf 'VIDEO=%q\n' "$2"
    [ -n "$keep" ] && printf '%s\n' "$keep"; } >"$STATEFILE"
}

play() {  # video
  # Locked, so two quick starts can't leave two players running. mpvpaper must
  # not inherit the lock (9>&-) or it would hold it for as long as it plays.
  (
    flock 9
    stop_live; sleep 0.4
    mpvpaper --fork \
      --mpv-options "no-audio loop hwdec=auto-safe profile=fast panscan=1.0 input-ipc-server=$SOCK" \
      '*' "$1" 9>&-
    : >"$RUNNING"
    sleep 1
    poke_guard
  ) 9>"${XDG_RUNTIME_DIR:-/tmp}/hypr-settings-live.lock"
}

# Path of the cached light copy for a video (may not exist yet).
light_path() {
  local src="$1" stamp
  stamp=$(stat -c %Y "$src" 2>/dev/null || echo 0)
  printf '%s/%s-%s-light.mp4' "$CACHE" "$(basename "${src%.*}")" "$stamp"
}

# True if the video is heavier than needed (>1080p, >30 fps, or no HW decode).
needs_light() {
  command -v ffprobe >/dev/null || return 1
  local info codec h fps
  info=$(ffprobe -v error -select_streams v:0 \
    -show_entries stream=codec_name,height,avg_frame_rate -of csv=p=0 "$1" 2>/dev/null) || return 1
  IFS=, read -r codec h fps <<<"$info"
  fps=$(awk -v f="$fps" 'BEGIN{split(f,a,"/"); if(a[2]+0==0)a[2]=1; printf "%d", a[1]/a[2]}')
  case "$codec" in h264|hevc|vp9) ;; *) return 0 ;; esac
  [ "${h:-0}" -gt 1080 ] || [ "${fps:-0}" -gt 30 ]
}

make_light() {  # src dst — runs in the background, then swaps if still wanted
  local src="$1" dst="$2" tmp="$2.part"
  mkdir -p "$CACHE"
  # one converter per video; two writing the same file corrupts it
  exec 8>"$dst.lock"
  flock -n 8 || return 0
  if nice -n 19 ionice -c3 ffmpeg -nostdin -loglevel error -y -i "$src" -an \
       -vf "fps=24,scale=-2:'min(1080,ih)'" -c:v libx264 -preset veryfast -crf 24 \
       -pix_fmt yuv420p -movflags +faststart -f mp4 "$tmp" &&
     ffprobe -v error -select_streams v:0 -show_entries stream=codec_name \
       -of csv=p=0 "$tmp" 2>/dev/null | grep -q h264; then
    mv -f "$tmp" "$dst"
    log "light copy ready: $dst"
    # still showing this video? switch to the light copy
    if [ -f "$RUNNING" ] && grep -qF "VIDEO=$(printf '%q' "$src")" "$STATEFILE" 2>/dev/null; then
      play "$dst" 8>&-; log "switched to light copy"
    fi
  else
    rm -f "$tmp"; log "light copy failed for $src"
  fi
}

# Login: wait for HyDE's static wallpaper layer, so the video lands on top of it.
wait_for_static() {
  local i
  for i in $(seq 40); do
    hyprctl layers 2>/dev/null | grep -qE 'awww-daemon|swww-daemon|hyprpaper' && { sleep 1; return; }
    sleep 0.5
  done
}

case "${1:-}" in
  restore)
    [ -f "$STATEFILE" ] || exit 0
    ENABLED=0 VIDEO=""
    # shellcheck source=/dev/null
    . "$STATEFILE"
    [ "$ENABLED" = 1 ] || exit 0
    pgrep -x mpvpaper >/dev/null && exit 0
    [ -f "$VIDEO" ] || { log "restore: saved video is missing: $VIDEO"; exit 0; }
    wait_for_static
    log "restore after login"
    exec "$0" start "$VIDEO"
    ;;
  start)
    video="${2:-}"
    [ -f "$video" ] || { echo "no such video: $video" >&2; exit 1; }
    command -v mpvpaper >/dev/null || { echo "mpvpaper not installed" >&2; exit 2; }
    write_state 1 "$video"
    light=$(light_path "$video")
    if [ -f "$light" ]; then
      play "$light"; log "start $video (light copy)"
    else
      play "$video"; log "start $video"
      if command -v ffmpeg >/dev/null && needs_light "$video"; then
        log "making light copy in background"
        ( make_light "$video" "$light" ) >/dev/null 2>&1 </dev/null &
        disown 2>/dev/null || true
      fi
    fi
    echo "live wallpaper started"
    ;;
  stop)
    stop_live
    write_state 0
    poke_guard
    # restore the HyDE static wallpaper
    "$HOME/.local/bin/hyde-shell" wallpaper --start >/dev/null 2>&1 || true
    log "stop"
    echo "live wallpaper stopped; static restored"
    ;;
  status)
    if pgrep -x mpvpaper >/dev/null; then echo "running"; else echo "stopped"; fi
    ;;
  *)
    echo "usage: $0 start <video> | restore | stop | status" >&2; exit 1 ;;
esac
