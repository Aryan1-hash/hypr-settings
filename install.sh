#!/usr/bin/env bash
# Install Hyprland Settings into ~/.local/share and add a launcher.
set -euo pipefail

SRC="$(cd "$(dirname "$0")" && pwd)"
SHARE="$HOME/.local/share/hypr-settings"
APPS="$HOME/.local/share/applications"

echo ":: Installing to $SHARE"
mkdir -p "$SHARE" "$APPS"
install -Dm644 "$SRC/hypr-settings.py" "$SHARE/hypr-settings.py"
install -Dm755 "$SRC/scripts/coffee.sh"             "$SHARE/coffee.sh"
# Live-wallpaper pausing, loaded from hyprland.lua with require("live_wallpaper_guard")
install -Dm644 "$SRC/scripts/live_wallpaper_guard.lua" "$HOME/.config/hypr/live_wallpaper_guard.lua"
rm -f "$SHARE/mpvpaper-powersave.sh"   # replaced by live_wallpaper_guard.lua
install -Dm755 "$SRC/scripts/live-wallpaper.sh"     "$SHARE/live-wallpaper.sh"
install -Dm755 "$SRC/scripts/lid-handler.sh"        "$SHARE/lid-handler.sh"
# Loaded from ~/.config/hypr/hyprland.lua with require("laptop_display_guard").
install -Dm644 "$SRC/scripts/laptop_display_guard.lua" "$HOME/.config/hypr/laptop_display_guard.lua"
# Waybar auto-hide, loaded from hyprland.lua with require("waybar_autohide")
# (the app installs that block). Replaces the old waybar-autohide.sh daemon.
install -Dm644 "$SRC/scripts/waybar_autohide.lua" "$HOME/.config/hypr/waybar_autohide.lua"
rm -f "$SHARE/waybar-autohide.sh"

echo ":: Adding launcher"
cat > "$APPS/hypr-settings.desktop" <<EOF
[Desktop Entry]
Type=Application
Name=Hyprland Settings
Comment=Waybar, appearance, battery, connectivity and more for HyDE/Hyprland
Exec=python3 $SHARE/hypr-settings.py
Icon=preferences-system
Terminal=false
Categories=Settings;DesktopSettings;GTK;
Keywords=waybar;hyprland;hyde;autohide;theme;wallpaper;battery;
StartupNotify=true
EOF
update-desktop-database "$APPS" 2>/dev/null || true

echo ":: Done."
echo "   Launch from your app menu as \"Hyprland Settings\""
echo "   or run: python3 $SHARE/hypr-settings.py"
