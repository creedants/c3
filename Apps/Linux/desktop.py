"""Hyprland desktop adapter. Only called after authentication."""
import asyncio
import json
import math
import re

from evdev import UInput, ecodes as ec


async def command(*args, data=None):
    proc = await asyncio.create_subprocess_exec(*args, stdin=asyncio.subprocess.PIPE,
                                                stdout=asyncio.subprocess.PIPE,
                                                stderr=asyncio.subprocess.DEVNULL)
    try:
        output, _ = await asyncio.wait_for(proc.communicate(data), 4)
        if proc.returncode:
            raise RuntimeError(args[0])
        return output
    finally:
        if proc.returncode is None:
            proc.kill()
            await proc.wait()


async def query(name):
    return json.loads(await command("hyprctl", "-j", name))


async def dispatch(action):
    # Only constants, local window addresses and validated integers enter Lua.
    await command("hyprctl", "eval", f"hl.dispatch(hl.dsp.{action})")


def bounds(window, monitor):
    if not window:
        return None
    left, top = window["at"]
    width, height = window["size"]
    x, y, w, h = monitor
    a, b = max(left, x), max(top, y)
    c, d = min(left + width, x + w), min(top + height, y + h)
    if a < c and b < d:
        return dict(x=(a-x)/w, y=(b-y)/h, width=(c-a)/w, height=(d-b)/h)


def key_args(key, modifiers):
    mods = {"superKey": "logo", "command": "ctrl", "option": "alt", "control": "ctrl", "shift": "shift"}
    args = []
    for mod in dict.fromkeys(mods[m] for m in modifiers if m in mods):
        args += ["-M", mod]
    if "character" in key:
        char = key["character"]["_0"]
        if len(char) != 1 or not char.isascii() or not char.isprintable():
            raise ValueError("Invalid shortcut")
        name = char if char.isalnum() else f"U{ord(char):04X}"
    else:
        named = key["named"]["_0"]
        name = {"return": "Return", "delete": "BackSpace", "forwardDelete": "Delete",
                "pageUp": "Prior", "pageDown": "Next", "space": "space"}.get(named, named.capitalize())
    return [*args, "-k", name]


class Desktop:
    def __init__(self, output):
        self.set_output(output)
        self.buttons = {"left": ec.BTN_LEFT, "right": ec.BTN_RIGHT, "middle": ec.BTN_MIDDLE}
        self.held = set()
        self.scroll = [0., 0.]
        self.mouse = None

    def set_output(self, output):
        self.output = output["name"]
        w, h = output["width"], output["height"]
        if output["transform"] % 2:
            w, h = h, w
        self.geometry = (output["x"], output["y"], round(w/output["scale"]), round(h/output["scale"]))

    def start(self):
        self.mouse = UInput({ec.EV_KEY: list(self.buttons.values()),
                             ec.EV_REL: [ec.REL_X, ec.REL_Y, ec.REL_WHEEL, ec.REL_HWHEEL]},
                            name="C3 Home pointer")

    def close(self):
        if self.mouse:
            try:
                for button in self.held:
                    self.mouse.write(ec.EV_KEY, button, 0)
                self.mouse.syn()
            finally:
                self.mouse.close()

    def point(self, event):
        x, y, w, h = self.geometry
        if not (0 <= event["x"] <= 1 and 0 <= event["y"] <= 1):
            raise ValueError("Invalid pointer")
        return x + min(w-1, int(event["x"]*w)), y + min(h-1, int(event["y"]*h))

    async def windows(self):
        workspace = (await query("activeworkspace"))["id"]
        return [w for w in await query("clients") if w["mapped"] and not w["hidden"]
                and w["workspace"]["id"] == workspace and bounds(w, self.geometry)]

    async def select(self, event, cycle=False):
        windows = await self.windows()
        if cycle:
            current = (await query("activewindow")).get("address")
            if event.get("sameApp"):
                group = next((w["class"] for w in windows if w["address"] == current), None)
                windows = [w for w in windows if w["class"] == group]
            if not windows:
                return None
            index = next((i for i,w in enumerate(windows) if w["address"] == current), -1)
            selected = windows[(index+1) % len(windows)]
            address = selected["address"]
            if re.fullmatch(r"0x[0-9a-fA-F]+", address):
                await dispatch(f'focus({{window="address:{address}"}})')
            return selected
        x, y = self.point(event)
        for win in sorted(windows, key=lambda w: w["focusHistoryID"]):
            a, b = win["at"]
            if a <= x < a + win["size"][0] and b <= y < b + win["size"][1]:
                return win

    async def input(self, kind, event):
        if kind in ("pointerMove", "pointerButton"):
            x, y = self.point(event)
            await dispatch(f"cursor.move({{x={x},y={y}}})")
            if kind == "pointerButton":
                button = self.buttons[event["button"]]
                down = bool(event["down"])
                self.mouse.write(ec.EV_KEY, button, int(down))
                self.mouse.syn()
                (self.held.add if down else self.held.discard)(button)
        elif kind == "scroll":
            for i, axis in enumerate((ec.REL_HWHEEL, ec.REL_WHEEL)):
                self.scroll[i] += (-event["dx"] if i == 0 else event["dy"]) / 24
                ticks = math.trunc(self.scroll[i])
                self.scroll[i] -= ticks
                if ticks:
                    self.mouse.write(ec.EV_REL, axis, min(16, max(-16, ticks)))
            self.mouse.syn()
        elif kind == "text":
            data = event["_0"].encode()
            if 0 < len(data) <= 4096 and b"\0" not in data:
                await command("wtype", "-", data=data)
                if event["submit"]:
                    await command("wtype", "-k", "Return")
        elif kind == "key":
            key, mods = event["key"], event["modifiers"]
            named = key.get("named", {}).get("_0")
            if mods == ["control"] and named in ("left", "right"):
                target = "e+1" if named == "right" else "e-1"
                await dispatch(f'focus({{workspace="{target}"}})')
            elif mods == ["command"] and named == "tab":
                await self.select({}, cycle=True)
            elif mods == ["option"] and named == "delete":
                await command("wtype", "-M", "ctrl", "-k", "BackSpace")
            elif "character" in key and not mods:
                await command("wtype", "-", data=key["character"]["_0"].encode())
            else:
                await command("wtype", *key_args(key, mods))
