#!/usr/bin/env bash
set -euo pipefail

here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
workspace="$(cd "$here/../../.." && pwd)"
bin_dir="$HOME/.local/bin"
unit_dir="${XDG_CONFIG_HOME:-$HOME/.config}/systemd/user"
autostart_dir="${XDG_CONFIG_HOME:-$HOME/.config}/autostart"
services=(nimbled.service locker.service mute.service deafen.service phantom.service)
binaries=(nimble/nimbled locker/locker mute/mute mute/deafen phantom/phantom)

echo "Installing binaries into $bin_dir"
mkdir -p "$bin_dir"

for entry in "${binaries[@]}"; do
    repository="${entry%%/*}"
    name="${entry##*/}"
    source="$workspace/$repository/zig-out/bin/$name"

    if [ ! -x "$source" ]; then
        echo "  $name is missing, build it with:"
        echo "    (cd $workspace/$repository && zig build --release=safe)"

        continue
    fi

    install -m 0755 "$source" "$bin_dir/$name"
    echo "  $name"
done

echo "Installing units into $unit_dir"
mkdir -p "$unit_dir"

for service in "${services[@]}"; do
    install -m 0644 "$here/$service" "$unit_dir/$service"
    echo "  $service"
done

echo "Reloading the user systemd manager"
systemctl --user daemon-reload

echo "Enabling services (they will start with graphical-session.target)"
systemctl --user enable "${services[@]}"

echo "Installing $autostart_dir/nimble.desktop for sessions without graphical-session.target"
mkdir -p "$autostart_dir"

cat > "$autostart_dir/nimble.desktop" <<EOF
[Desktop Entry]
Type=Application
Name=nimble
Comment=Start the nimble user services on desktops that never reach graphical-session.target
Exec=sh -c "systemctl --user import-environment DISPLAY XAUTHORITY WAYLAND_DISPLAY XDG_CURRENT_DESKTOP; systemctl --user start ${services[*]}"
NoDisplay=true
X-GNOME-Autostart-enabled=true
EOF

echo
echo "Verifying the daemon can reach /dev/uinput"

if [ -w /dev/uinput ]; then
    echo "  /dev/uinput is writable by this user"
else
    echo "  /dev/uinput is NOT writable. Install the udev rule (needs sudo):"
    echo "    sudo cp $here/99-nimble-uinput.rules /etc/udev/rules.d/"
    echo "    sudo udevadm control --reload-rules && sudo udevadm trigger /dev/uinput"
    echo "  and confirm you are in the input group: id -nG | grep -q input"
fi

echo
echo "Done. Start now without waiting for a re-login:"
echo "  systemctl --user start ${services[*]}"
echo "Status:      systemctl --user status nimbled.service"
echo "Logs:        journalctl --user -u nimbled.service -f"
echo "Disable all: systemctl --user disable --now ${services[*]}"
echo "             rm $autostart_dir/nimble.desktop"
