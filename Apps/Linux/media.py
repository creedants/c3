import asyncio
import io
import re
import time
from fractions import Fraction

import av
from PIL import Image

from desktop import command
from protocol import b64, wrap


class Encoder:
    def __init__(self, fps, bitrate):
        self.fps = fps
        self.bitrate = bitrate
        self.codec = None
        self.seq = 0

    def encode(self, raw, keyframe):
        with Image.open(io.BytesIO(raw)) as image:
            frame = av.VideoFrame.from_image(image)
        w, h = frame.width & ~1, frame.height & ~1
        if not self.codec or (self.codec.width, self.codec.height) != (w, h):
            codec = av.CodecContext.create("libx264", "w")
            codec.width, codec.height, codec.pix_fmt = w, h, "yuv420p"
            codec.time_base = Fraction(1, self.fps)
            codec.framerate = Fraction(self.fps, 1)
            codec.bit_rate = self.bitrate
            codec.gop_size = self.fps * 2
            codec.options = {"preset": "ultrafast", "tune": "zerolatency",
                             "x264-params": "repeat-headers=1:annexb=1:threads=3"}
            codec.open()
            self.codec = codec
        frame = frame.reformat(width=w, height=h, format="yuv420p")
        frame.pts = self.seq
        if keyframe:
            frame.pict_type = av.video.frame.PictureType.I
        packet, = self.codec.encode(frame)
        self.seq += 1
        nals = re.split(b"\x00\x00\x00?\x01", bytes(packet))[1:]
        sets, data = [], bytearray()
        for nal in nals:
            if nal[0] & 31 in (7, 8):
                sets.append(b64(nal))
            else:
                data.extend(len(nal).to_bytes(4))
                data.extend(nal)
        if not data or (packet.is_keyframe and len(sets) < 2):
            raise ValueError("Missing H.264 parameters")
        return wrap("video", dict(seq=self.seq, width=w, height=h, data=b64(data),
                                  keyframe=packet.is_keyframe, parameterSets=sets or None,
                                  ptsMicros=time.monotonic_ns() // 1000))


class Media:
    def __init__(self, desktop, channel):
        self.desktop = desktop
        self.channel = channel
        self.keyframe = True
        self.video_credit = asyncio.Queue(6)
        self.audio_credit = asyncio.Queue(10)

    @staticmethod
    def ack(queue):
        if not queue.empty():
            queue.get_nowait()

    async def screen(self, request):
        h264 = request.get("codec") == "h264"
        fps = max(1, min(30, int(request["maxFramesPerSecond"])))
        edge = max(320, min(1920, int(request["maxLongEdge"])))
        scale = min(1, edge / max(self.desktop.geometry[2:]))
        encoder = Encoder(fps, max(500, min(request.get("bitrateKbps", 2500), 8000))*1000)
        self.video_credit = asyncio.Queue(max(1, min(6, request.get("window", 1))))
        args = ["grim", "-c", "-o", self.desktop.output, "-s", str(scale)]
        if h264:
            args += ["-t", "ppm"]
        else:
            quality = min(90, max(20, int(request["jpegQuality"]*100)))
            args += ["-t", "jpeg", "-q", str(quality)]
        while True:
            await asyncio.wait_for(self.video_credit.put(None), 12)
            start = time.monotonic()
            raw = await command(*args, "-")
            if h264:
                force, self.keyframe = self.keyframe, False
                message = await asyncio.to_thread(encoder.encode, raw, force)
            else:
                with Image.open(io.BytesIO(raw)) as image:
                    message = wrap("frame", dict(jpeg=b64(raw), width=image.width, height=image.height))
            await self.channel.send(message)
            await asyncio.sleep(max(0, 1/fps - (time.monotonic()-start)))

    async def audio(self):
        proc = await asyncio.create_subprocess_exec(
            "parec", "--device=@DEFAULT_MONITOR@", "--rate=48000", "--channels=1",
            "--format=s16le", "--latency-msec=40", stdout=asyncio.subprocess.PIPE,
            stderr=asyncio.subprocess.DEVNULL)
        self.audio_credit = asyncio.Queue(10)
        try:
            while True:
                chunk = await proc.stdout.readexactly(1920)
                if not self.audio_credit.full():
                    self.audio_credit.put_nowait(None)
                    await self.channel.send(wrap("desktop", wrap("samples", b64(chunk))))
        except asyncio.IncompleteReadError:
            await self.channel.send(wrap("desktop", wrap("speakers", False)))
        finally:
            if proc.returncode is None:
                proc.terminate()
            await proc.wait()
