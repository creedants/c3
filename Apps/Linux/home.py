import uuid
import time
import asyncio
import contextlib
import ipaddress
import logging
import os
import signal
import subprocess
import sys
from pathlib import Path

from websockets.asyncio.server import serve
from websockets.exceptions import ConnectionClosed

from desktop import Desktop, bounds, command, query
from media import Media
from protocol import Identity, wrap

ROOT = Path.home() / ".local/share/c3-home"
SOCKET = ROOT / "pair.sock"


async def cancel(task):
    if task:
        task.cancel()
        with contextlib.suppress(asyncio.CancelledError):
            await task


def failure(error):
    if isinstance(error, BaseExceptionGroup):
        return ", ".join(failure(child) for child in error.exceptions)
    trace = error.__traceback__
    while trace and trace.tb_next:
        trace = trace.tb_next
    location = trace.tb_frame.f_code.co_name if trace else "unknown"
    return f"{type(error).__name__} at {location}"


async def incoming(ws):
    # C3 sends its own encrypted heartbeat every two seconds. Bound idle
    # sessions even when a sleeping phone disappears without closing TCP.
    while True:
        try:
            yield await asyncio.wait_for(ws.recv(), 18)
        except ConnectionClosed:
            return


ALERTS = Path.home() / ".local/share/c3-alerts"


def action_profile(app):
    for category, names in (
        ("T3 Code", ("t3code", "t3 code", "t3-code")),
        ("Terminal", ("kitty", "ghostty", "alacritty", "wezterm", "foot")),
        ("Browser", ("chrome", "chromium", "firefox", "brave", "zen-browser")),
        ("Editor", ("code", "cursor", "zed")),
    ):
        if any(name in app.lower() for name in names):
            return category
    return "General"


def agent_alerts(root):
    events = []
    for kind in ("waiting", "failed", "done"):
        path = root / kind
        try:
            if (not path.is_symlink() and path.is_file() and path.stat().st_size == 36
                    and time.time() - path.stat().st_mtime < 3600):
                events.append(f"{kind}:{uuid.UUID(path.read_text())}")
        except (OSError, ValueError):
            pass
    return events


async def monitor_dialogs():
    global dialog
    while True:
        try:
            if observing or (ALERTS / "watch").exists():
                visible = any(w.get("mapped") and not w.get("hidden") and
                              w.get("class", "").lower() in {"polkit-gnome-authentication-agent-1",
                              "hyprpolkitagent", "org.kde.polkit-kde-authentication-agent-1", "polkit-kde-authentication-agent-1"}
                              for w in await query("clients"))
                dialog = (dialog or "permission:" + str(uuid.uuid4())) if visible else None
                flag = ALERTS / "dialog"
                if (ALERTS / "watch").exists():
                    if not dialog:
                        flag.unlink(missing_ok=True)
                    elif not flag.exists() or flag.read_text() != dialog:
                        flag.write_text(dialog)
            else:
                dialog = None
        except (OSError, RuntimeError, TimeoutError, ValueError):
            pass
        await asyncio.sleep(2)


observing = False
dialog = None


async def session(channel, desktop):
    media = Media(desktop, channel)
    _, _, width, height = desktop.geometry
    info = dict(hostName="Home", keyboardPlatform="omarchy", supportsWorkspaceMap=True, chatGPTInstalled=False, supportsDesktopTools=True,
                supportsFrontWindow=True, supportsWindowFocus=True, supportsAppCycle=True,
                permissions=dict(screenRecording=True, accessibility=True),
                displays=[dict(id=1, name=desktop.output, widthPoints=width,
                               heightPoints=height, isMain=True)])
    await channel.send(wrap("hostInfo", info))
    screen = sound = follow = spaces = None

    include_apps = False
    refresh = asyncio.Event()

    async def track_spaces():
        last = {}
        while True:
            try:
                refresh.clear()
                status = await desktop.workspace_status(include_apps)
                if status:
                    profile = action_profile((await query("activewindow")).get("class") or "")
                    status["actionProfile"] = profile
            except (OSError, RuntimeError, TimeoutError, ValueError, KeyError):
                status = {}
            events = ([dialog] if dialog else []) + agent_alerts(ALERTS)
            if events:
                status["attention"] = events
            if status != last:
                await channel.send(wrap("hostInfo", info | status))
                last = status
            with contextlib.suppress(TimeoutError):
                await asyncio.wait_for(refresh.wait(), 1)

    async def watch(token, win):
        previous = False
        while True:
            rect = bounds(win, desktop.geometry)
            if rect != previous:
                await channel.send(wrap("desktop", {"windowBounds": dict(token=token, rect=rect)}))
                previous = rect
            if not rect:
                return
            await asyncio.sleep(0.25)
            win = next((w for w in await desktop.windows() if w["address"] == win["address"]), None)

    async with asyncio.TaskGroup() as tasks:
        try:
            async for raw in incoming(channel.ws):
                msg = channel.open(raw)
                if "bye" in msg:
                    break
                if "startGlance" in msg:
                    await cancel(screen)
                    if spaces is None:
                        spaces = tasks.create_task(track_spaces())
                    screen = tasks.create_task(media.screen(msg["startGlance"]["_0"]))
                elif "requestKeyframe" in msg:
                    media.keyframe = True
                elif "frameAck" in msg:
                    media.ack(media.video_credit)
                elif "input" in msg:
                    (kind, event), = msg["input"]["_0"].items()
                    if kind == "ping":
                        await channel.send(wrap("hostEvent", {"pong": event}))
                    elif screen:
                        try:
                            await desktop.input(kind, event)
                        except (RuntimeError, OSError, TimeoutError) as exc:
                            logging.warning("Input command failed (%s)", failure(exc))
                elif "desktop" in msg:
                    (kind, event), = msg["desktop"]["_0"].items()
                    if kind == "workspaceMap":
                        include_apps = event["_0"] is True
                        refresh.set()
                    elif kind == "workspaceAction" and screen:
                        try:
                            ok = await desktop.workspace_action(event)
                        except (OSError, RuntimeError, TimeoutError, ValueError, KeyError):
                            ok = False
                        if not ok:
                            await channel.send(wrap("desktop", wrap("unavailable", "Workspace or window unavailable.")))
                        refresh.set()
                    elif kind == "speakers":
                        await cancel(sound)
                        sound = tasks.create_task(media.audio()) if event["_0"] else None
                    elif kind == "played":
                        media.ack(media.audio_credit)
                    elif kind in ("windowAt", "cycleApp", "stopWindow", "frontWindow"):
                        await cancel(follow)
                        if kind != "stopWindow":
                            if kind == "frontWindow":
                                active = (await query("activewindow")).get("address")
                                win = next((w for w in await desktop.windows() if w["address"] == active), None)
                            else:
                                win = await desktop.select(event, cycle=kind == "cycleApp")
                            token = event.get("token") or event.get("focus")
                            if token:
                                follow = tasks.create_task(watch(token, win))
                    elif kind == "extend":
                        await channel.send(wrap("desktop", wrap("unavailable", "Home shares its current display.")))
        finally:
            for task in (screen, sound, follow, spaces):
                if task:
                    task.cancel()


def listener(connect, address, port):
    # The iPhone reads nonempty WebSocket payloads as JSON. Don't send
    # binary control pings alongside its encrypted application heartbeat.
    return serve(connect, address, port, compression=None, max_size=131072,
                 origins=[None], ping_interval=None, close_timeout=2)


async def main():
    address = (await command("tailscale", "ip", "-4")).decode().strip()
    if ipaddress.ip_address(address) not in ipaddress.ip_network("100.64.0.0/10"):
        raise RuntimeError("No Tailscale IPv4 address")
    identity = Identity(ROOT)
    busy = asyncio.Lock()

    async def connect(ws):
        global observing
        desktop = None
        try:
            if not ipaddress.ip_address(ws.remote_address[0]) in ipaddress.ip_network("100.64.0.0/10"):
                return
            async with asyncio.timeout(115):
                channel = await identity.authenticate(ws)
            if busy.locked():
                await channel.send({"bye": {"reason": "Home is already in use."}})
                return
            async with busy:
                monitors = await query("monitors")
                desktop = Desktop(next(m for m in monitors if m["focused"]))
                desktop.start()
                try:
                    observing = True
                    await session(channel, desktop)
                finally:
                    observing = False
                    desktop.close()
        except ConnectionClosed:
            pass
        except Exception as error:
            # No keys, request contents, window titles or typed text in logs.
            logging.warning("C3 %s ended (%s)", "session" if desktop else "handshake", failure(error))

    stop = asyncio.Event()
    asyncio.get_running_loop().add_signal_handler(signal.SIGTERM, stop.set)
    async with listener(connect, address, 7420):
        SOCKET.unlink(missing_ok=True)
        async with await asyncio.start_unix_server(
                lambda r,w: identity.pair(r,w,address), path=SOCKET):
            print("C3 Home ready on Tailscale", flush=True)
            monitor = asyncio.create_task(monitor_dialogs())
            try:
                await stop.wait()
            finally:
                await cancel(monitor)


async def pair():
    if not sys.stdin.isatty() or not sys.stdout.isatty():
        sys.exit("Pair from a private local terminal.")
    reader, writer = await asyncio.open_unix_connection(SOCKET)
    try:
        url = await reader.readline()
        if not url:
            sys.exit("Pairing already in progress.")
        print("In C3 on iPhone, scan this private code within two minutes.")
        subprocess.run(["qrencode", "-t", "UTF8", "-m", "2"], input=url.strip(), check=True)
        device = await reader.readline()
        if not device:
            sys.exit("Pairing expired.")
        answer = input(f"Allow {device.decode().strip()} to view and control Home? Type yes to approve: ")
        writer.write(b"yes\n" if answer == "yes" else b"no\n")
        await writer.drain()
    finally:
        writer.close()
        await writer.wait_closed()


if __name__ == "__main__":
    os.umask(0o077)
    ROOT.mkdir(mode=0o700, parents=True, exist_ok=True)
    if ROOT.stat().st_mode & 0o077 or ROOT.stat().st_uid != os.getuid():
        sys.exit("C3 requires an owner-only data directory.")
    if sys.argv[1:] == ["pair"]:
        asyncio.run(pair())
    elif sys.argv[1:] == ["serve"]:
        asyncio.run(main())
    elif sys.argv[1:] == ["forget-all"]:
        if input("Revoke all C3 Home devices? Type yes: ") == "yes":
            subprocess.run(["systemctl", "--user", "stop", "c3-home"], check=True)
            identity = Identity(ROOT)
            identity.data["devices"].clear()
            identity.save()
            subprocess.run(["systemctl", "--user", "start", "c3-home"], check=True)
    else:
        sys.exit("Usage: c3-home pair | serve | forget-all")
