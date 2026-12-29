#!/bin/sh
# Builds hyprblood, installs it in ~/Applications and starts it.
#   ./install.sh             install and start
#   ./install.sh --login     also start it at every login, and again after a crash
#   ./install.sh --uninstall stop it and remove the app, the login item and the saved layout; your settings stay
set -eu
cd "$(dirname "$0")"
dest="$HOME/Applications/Hyprblood.app"
bin="$dest/Contents/MacOS/hyprblood"
conf="$HOME/.config/hyprblood/hyprblood.conf"
agent="$HOME/Library/LaunchAgents/fr.hyprblood.app.plist"

stop() {
    launchctl bootout "gui/$(id -u)/fr.hyprblood.app" 2>/dev/null || :
    # A plain TERM: hyprblood brings parked windows and Caps Lock back before it ends.
    pkill -TERM -f "^$bin\$" 2>/dev/null || :
    sleep 1
}

case "${1:-}" in
    --uninstall)
        stop
        rm -rf "$dest"
        rm -f "$agent" "$HOME/Library/Application Support/hyprblood/layout" "$HOME/Library/Application Support/hyprblood/toured"
        echo "removed; your settings are still in $conf"
        exit 0 ;;
    ""|--login) ;;
    *) echo "usage: $0 [--login | --uninstall]" >&2; exit 2 ;;
esac

./build.sh
stop
mkdir -p "$HOME/Applications" "$(dirname "$conf")"

# It was called hyprcool before. Its settings and saved layout come along, as copies, and the old app goes.
support="$HOME/Library/Application Support"
old="$HOME/Applications/Hyprcool.app"
old_agent="$HOME/Library/LaunchAgents/fr.hyprcool.app.plist"
login="${1:-}"
if [ -e "$old_agent" ]; then
    launchctl bootout "gui/$(id -u)/fr.hyprcool.app" 2>/dev/null || :
    rm -f "$old_agent"
    login=--login
fi
if [ "$(/usr/bin/defaults read "$old/Contents/Info" CFBundleIdentifier 2>/dev/null)" = fr.hyprcool.app ]; then
    # A plain TERM, for the same reason as above.
    pkill -TERM -f "^$old/Contents/MacOS/hyprcool\$" 2>/dev/null && sleep 1 || :
    rm -rf "$old"
fi
if [ -f "$HOME/.config/hyprcool/hyprcool.conf" ] && [ ! -e "$conf" ]; then
    sed 's/hyprcool/hyprblood/g' "$HOME/.config/hyprcool/hyprcool.conf" > "$conf"
fi
if [ -d "$support/hyprcool" ] && [ ! -e "$support/hyprblood" ]; then
    cp -Rp "$support/hyprcool" "$support/hyprblood"
    if [ -f "$support/hyprcool/layout" ]; then
        sed '1s/^hyprcool /hyprblood /' "$support/hyprcool/layout" > "$support/hyprblood/layout"
    fi
fi

rm -rf "$dest"
cp -R build/Hyprblood.app "$dest"
[ -e "$conf" ] || cp hyprblood.conf "$conf"

if [ "$login" = --login ]; then
    mkdir -p "$(dirname "$agent")"
    cat > "$agent" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>Label</key><string>fr.hyprblood.app</string>
  <key>ProgramArguments</key><array><string>$bin</string></array>
  <key>RunAtLoad</key><true/>
  <key>KeepAlive</key><dict><key>SuccessfulExit</key><false/></dict>
  <key>AbandonProcessGroup</key><true/>
  <key>ProcessType</key><string>Interactive</string>
  <key>StandardErrorPath</key><string>$HOME/Library/Logs/hyprblood.log</string>
</dict>
</plist>
PLIST
    launchctl bootstrap "gui/$(id -u)" "$agent"
elif [ -e "$agent" ]; then
    launchctl bootstrap "gui/$(id -u)" "$agent"
else
    open --stderr "$HOME/Library/Logs/hyprblood.log" "$dest"
fi
echo "started. If it needs the Accessibility permission, its window says how to give it."
echo "settings: $conf"
