import asyncio
import io
import tempfile
import unittest
from pathlib import Path
from unittest.mock import AsyncMock, patch

import av
from PIL import Image
from cryptography.exceptions import InvalidTag


from desktop import Desktop, bounds, key_args
from home import session, listener, agent_alerts, action_profile
from media import Encoder
from protocol import Channel, Identity, b64, decode, wrap


def picture():
    out = io.BytesIO()
    Image.new("RGB", (320, 180), "green").save(out, "PPM")
    return out.getvalue()


class TestHome(unittest.IsolatedAsyncioTestCase):
    def test_alert_files(self):
        import os
        import uuid
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            key = str(uuid.uuid4())
            (root / "waiting").write_text(key)
            (root / "failed").write_text("private description")
            (root / "done").symlink_to(root / "waiting")
            self.assertEqual(agent_alerts(root), ["waiting:" + key])
            os.utime(root / "waiting", (0, 0))
            self.assertEqual(agent_alerts(root), [])

    def test_decode(self):
        decoder = av.CodecContext.create("h264", "r")
        encoder = Encoder(30, 2500000)
        for force in [True, False, True]:
            chunk = encoder.encode(picture(), force)["video"]["_0"]
            self.assertEqual(chunk["keyframe"], force)
            data = decode(chunk["data"])
            nals = list(map(decode, chunk["parameterSets"] or []))
            while data:
                size = int.from_bytes(data[:4])
                nals.append(data[4:4+size])
                data = data[4+size:]
            packet = av.Packet(b"".join(b"\0\0\0\1"+n for n in nals))
            frame, = decoder.decode(packet)
            self.assertEqual((frame.width, frame.height), (320, 180))

    def test_input(self):
        self.assertEqual(key_args({"named":{"_0":"space"}}, ["superKey"]), ["-M","logo","-k","space"])
        self.assertEqual(key_args({"named":{"_0":"return"}}, ["superKey"]), ["-M","logo","-k","Return"])
        self.assertEqual(key_args({"named":{"_0":"delete"}}, []), ["-k","BackSpace"])
        self.assertEqual(key_args({"character":{"_0":"c"}}, ["command"]), ["-M","ctrl","-k","c"])
        self.assertEqual(bounds({"at":[-20,5], "size":[70,50]}, (0,0,100,100)),
                         dict(x=0,y=.05,width=.5,height=.5))

    async def test_tamper(self):
        channel = Channel(None, bytes(32))
        with self.assertRaises(InvalidTag):
            channel.open(__import__("json").dumps(wrap("sealed", dict(seq=1, box=b64(bytes(30))))))
        self.assertEqual(channel.received, 0)

    def test_action_profile(self):
        self.assertEqual(action_profile("T3 Code"), "T3 Code")
        self.assertEqual(action_profile("com.mitchellh.ghostty"), "Terminal")
        self.assertEqual(action_profile("chromium"), "Browser")
        self.assertEqual(action_profile("unknown"), "General")

    @patch("home.agent_alerts", return_value=[])
    async def test_interop(self, _alerts):
        desktop = Desktop(dict(name="fixture", x=0, y=0, width=320, height=180, transform=0, scale=1))
        desktop.workspace_status = AsyncMock(return_value={})
        desktop.input = AsyncMock()
        replay = asyncio.Event()
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            identity = Identity(root)

            async def handler(ws):
                channel = await identity.authenticate(ws)
                try:
                    await session(channel, desktop)
                except* ValueError as error:
                    if str(error.exceptions[0]) == "Invalid sequence":
                        replay.set()
                    else:
                        raise

            socket = root / "local"
            async with await asyncio.start_unix_server(lambda r,w: identity.pair(r,w,"127.0.0.1"), path=socket), \
                    listener(handler, "127.0.0.1", 0) as server, asyncio.timeout(45):
                reader, writer = await asyncio.open_unix_connection(socket)
                url = await reader.readline()
                port = str(server.sockets[0].getsockname()[1])
                with patch("media.command", AsyncMock(return_value=picture())):
                    proc = await asyncio.create_subprocess_exec(
                        "node", str(Path(__file__).with_name("client-test.mjs")), port,
                        stdin=asyncio.subprocess.PIPE)
                    proc.stdin.write(url)
                    proc.stdin.close()
                    self.assertIn(b"C3 Browser", await reader.readline())
                    writer.write(b"yes\n")
                    await writer.drain()
                    self.assertEqual(await proc.wait(), 0)
                    writer.close()
                    await writer.wait_closed()
                    self.assertTrue(replay.is_set())
                    self.assertEqual(len(Identity(root).data["devices"]), 1)
                    self.assertIsNone(identity.invite)
                    desktop.input.assert_awaited_once_with("pointerMove", dict(x=.4, y=.5))

    async def test_cancel_local_pairing(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            identity = Identity(root)
            async with await asyncio.start_unix_server(
                    lambda r,w: identity.pair(r,w,"127.0.0.1"), path=root/"local"):
                reader, writer = await asyncio.open_unix_connection(root/"local")
                await reader.readline()
                writer.close()
                await writer.wait_closed()
                async with asyncio.timeout(1):
                    while identity.invite:
                        await asyncio.sleep(0.01)
                self.assertFalse(identity.data["devices"])

    async def test_input_mapping(self):
        desktop = Desktop(dict(name="fixture", x=-800, y=20, width=800, height=600, transform=0, scale=1))
        with patch("desktop.dispatch", AsyncMock()) as dispatch, patch("desktop.command", AsyncMock()) as command:
            await desktop.input("pointerMove", dict(x=1, y=0.5))
            dispatch.assert_awaited_with("cursor.move({x=-1,y=320})")
            await desktop.input("key", dict(key={"named":{"_0":"right"}}, modifiers=["control"]))
            dispatch.assert_awaited_with('focus({workspace="e+1"})')
            await desktop.input("text", {"_0":"--help", "submit":False})
            command.assert_awaited_once_with("wtype", "-", data=b"--help")

    async def test_jpeg_and_backpressure(self):
        from media import Media
        desktop = Desktop(dict(name="fixture", x=0, y=0, width=320, height=180, transform=0, scale=1))
        channel = AsyncMock()
        media = Media(desktop, channel)
        jpeg = io.BytesIO()
        Image.new("RGB", (320, 180)).save(jpeg, "JPEG")
        with patch("media.command", AsyncMock(return_value=jpeg.getvalue())):
            task = asyncio.create_task(media.screen(dict(maxLongEdge=320, maxFramesPerSecond=30, jpegQuality=.5)))
            try:
                await asyncio.sleep(.1)
                channel.send.assert_awaited_once()
                packet = channel.send.await_args.args[0]["frame"]["_0"]
                self.assertEqual(decode(packet["jpeg"]), jpeg.getvalue())
                media.ack(media.video_credit)
                async with asyncio.timeout(1):
                    while channel.send.await_count < 2:
                        await asyncio.sleep(.01)
            finally:
                task.cancel()
                with self.assertRaises(asyncio.CancelledError):
                    await task

    async def test_capture_recovers_after_unplug(self):
        from media import Media
        output = dict(name="new", x=0, y=0, width=320, height=180, transform=0, scale=1, focused=True)
        desktop = Desktop(dict(output, name="old"))
        channel = AsyncMock()
        media = Media(desktop, channel)
        capture = AsyncMock(side_effect=[RuntimeError("grim"), picture()])
        with patch("media.command", capture), patch("media.query", AsyncMock(return_value=[output])):
            task = asyncio.create_task(media.screen(dict(codec="h264", maxLongEdge=320, maxFramesPerSecond=30)))
            try:
                async with asyncio.timeout(2):
                    while not channel.send.await_count:
                        await asyncio.sleep(.01)
                self.assertEqual(capture.await_args.args[3], "new")
                self.assertTrue(channel.send.await_args.args[0]["video"]["_0"]["keyframe"])
            finally:
                task.cancel()
                with self.assertRaises(asyncio.CancelledError):
                    await task

    async def test_workspace_map(self):
        desktop = Desktop(dict(name="second", x=0, y=0, width=800, height=600, transform=0, scale=1))
        windows = [dict(address="0xabc", pid=1, mapped=True, hidden=False, monitor=2,
                        workspace=dict(id=14), title="private", **{"class":"Editor"})]
        async def fixture(name):
            return {"monitors":[dict(name="second", id=2, focused=True, activeWorkspace=dict(id=14))],
                    "workspaces":[dict(id=14, monitor="second", windows=1),
                                  dict(id=-1, monitor="second", windows=3)], "clients":windows}[name]
        with patch("desktop.query", fixture), patch("desktop.dispatch", AsyncMock()) as dispatch:
            status = await desktop.workspace_status()
            self.assertEqual(status, dict(activeSlot=4, slotWindows=[0,0,0,1,0,0,0,0,0,0]))
            row, = (await desktop.workspace_status(True))["workspaceWindows"]
            self.assertEqual(set(row), {"id", "app", "slot"})
            self.assertEqual(row["app"], "Editor")
            event = dict(slot=6, window=row["id"], move=True)
            self.assertFalse(await desktop.workspace_action(dict(event, slot=11)))
            self.assertTrue(await desktop.workspace_action(event))
            dispatch.assert_awaited_once_with('window.move({workspace="16",follow=false,window="address:0xabc"})')
            windows.clear()
            self.assertFalse(await desktop.workspace_action(event))

    async def test_disconnect_with_backed_up_capture_pipe(self):
        from desktop import stop_pipe
        import sys
        proc = await asyncio.create_subprocess_exec(
            sys.executable, "-c", "import sys; sys.stdout.buffer.write(bytes(4000000))",
            stdout=asyncio.subprocess.PIPE, limit=1024)
        await proc.stdout.readexactly(1)
        await asyncio.sleep(.05)
        await asyncio.wait_for(stop_pipe(proc), 2)
        self.assertIsNotNone(proc.returncode)
