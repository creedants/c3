# C3 Home on Omarchy

Home is a Linux host for the existing native C3 iPhone client. It uses the encrypted C3 v2 WebSocket on the Tailscale IPv4 address, port 7420. Keep both devices on the same tailnet. No LAN listener, public relay, VPN replacement or Sunshine configuration is required.

## Install and pair

On Omarchy in a running Hyprland 0.56 session, use `./Apps/Linux/install.sh`. It requires uv, systemd user services, Tailscale, grim, qrencode, wtype, parec and write access to /dev/uinput. It copies the host under ~/.local/opt/c3-home, installs locked Python dependencies and enables a user service for graphical sessions. Running the installer again restarts that service and disconnects clients.

1. Run `c3-home pair` in a private terminal on Home. The QR is single-use and expires after two minutes. Keep it private.
2. On the iPhone, tap the computer name in C3, choose **Scan QR Code**, scan the terminal and confirm Home.
3. Verify the device prompt on Home, then type `yes` and press Return. Anyone with an approved device can see the screen and control the desktop. C3 remembers the device key across restarts.

Switch computers from the same menu. Some iPhone labels still say Mac. If connection fails, check `systemctl --user status c3-home`, tailnet policy and firewall access to TCP 7420 over tailscale0. Local listener checks alone cannot prove the phone has access.

## Controls

- H.264 over the encrypted socket starts after the client's direct connection timeout. Low Data uses JPEG. One authenticated session shares the focused output selected at connection time. Use a single monitor and reconnect after a display layout change.
- Tap, trackpad, drag, scroll, swipe typing and Duo keyboard controls use the existing client. On Home, use Super + Space for the menu and Super + Enter for a terminal. Editing shortcuts use Ctrl. The laptop keyboard offers Super and Alt, and physical Command maps to Super. Older clients still map Command to Control. Text uses wtype and leaves the clipboard alone. The Cmd–Tab button cycles visible windows on the active workspace. Previous and next desktop use Hyprland workspace navigation.
- Focus Window tracks the selected window's visible bounds without resizing the desktop. The speaker toggle streams the default output monitor as 48 kHz mono PCM. Mac-only features including extended display, text-field tracking, Skydive and Skyfall are unavailable.

## Manage and test

- `systemctl --user stop c3-home` disconnects and stops the listener. Use `systemctl --user disable --now c3-home` to prevent automatic start as well.
- `c3-home forget-all` asks for confirmation, disconnects clients, clears trusted device keys and starts the service. Protect ~/.local/share/c3-home, which contains the private host identity.
- With Node and browser dependencies installed (`npm ci --prefix browser` from the repository root), run `cd Apps/Linux && uv run --locked python -m unittest -v`. Tests use a temporary identity, loopback, generated images and mocked desktop input.
