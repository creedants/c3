#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")"
for cmd in uv hyprctl grim wtype qrencode parec tailscale systemctl; do
    command -v "$cmd" >/dev/null || { echo "Missing $cmd" >&2; exit 1; }
done
[[ -w /dev/uinput ]] || { echo 'The current user needs write access to /dev/uinput.' >&2; exit 1; }
app="$HOME/.local/opt/c3-home"
unit="$HOME/.config/systemd/user/c3-home.service"
bin="$HOME/.local/bin/c3-home"
if [[ ! -f "$app/.managed" && ( -e "$app" || -e "$unit" || -e "$bin" ) ]]; then
    echo 'Existing unmanaged C3 Home installation found.' >&2
    exit 1
fi
install -d -m700 "$app"
touch "$app/.managed"
install -m600 home.py desktop.py protocol.py media.py pyproject.toml uv.lock "$app/"
uv sync --project "$app" --locked --python 3.12
install -Dm755 c3-home "$bin"
install -Dm644 c3-home.service "$unit"
systemctl --user daemon-reload
systemctl --user enable c3-home.service
systemctl --user restart c3-home.service
echo 'Run ~/.local/bin/c3-home pair from a private terminal on Home.'
