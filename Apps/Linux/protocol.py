"""C3 v2 host. Wire compatibility with OtoniCore and browser/protocol.js."""
import asyncio
import base64
import hmac
import json
import os
import secrets
import uuid
from urllib.parse import urlencode

from cryptography.hazmat.primitives.asymmetric.x25519 import X25519PrivateKey, X25519PublicKey
from cryptography.hazmat.primitives.ciphers.aead import ChaCha20Poly1305
from cryptography.hazmat.primitives.hashes import SHA256
from cryptography.hazmat.primitives.kdf.hkdf import HKDF


def b64(data):
    return base64.b64encode(data).decode()


def decode(value):
    return base64.b64decode(value, validate=True)


def wrap(name, payload):
    return {name: {"_0": payload}}


def mac(key, data):
    return hmac.digest(key, data, "sha256")


def derive(key, salt, info):
    return HKDF(SHA256(), 32, salt, info).derive(key)


class Channel:
    def __init__(self, ws, key):
        self.ws = ws
        self.cipher = ChaCha20Poly1305(key)
        self.sent = self.received = 0
        self.lock = asyncio.Lock()

    async def send(self, message):
        async with self.lock:
            self.sent += 1
            nonce = secrets.token_bytes(12)
            body = json.dumps(message, separators=(",", ":"), allow_nan=False).encode()
            box = nonce + self.cipher.encrypt(nonce, body, b"host" + self.sent.to_bytes(8))
            await self.ws.send(json.dumps(wrap("sealed", dict(seq=self.sent, box=b64(box)))).encode())

    def open(self, raw):
        packet = json.loads(raw)["sealed"]["_0"]
        seq = packet["seq"]
        if type(seq) is not int or not self.received < seq < 2**64:
            raise ValueError("Invalid sequence")
        box = decode(packet["box"])
        data = self.cipher.decrypt(box[:12], box[12:], b"client" + seq.to_bytes(8))
        self.received = seq
        return json.loads(data)


class Identity:
    def __init__(self, root):
        self.path = root / "identity.json"
        self.invite = None
        if not self.path.exists():
            self.data = dict(id=str(uuid.uuid4()), key=b64(secrets.token_bytes(32)), devices={})
            self.save()
        self.data = json.loads(self.path.read_bytes())
        self.private = X25519PrivateKey.from_private_bytes(decode(self.data["key"]))

    def save(self):
        tmp = self.path.with_suffix(".tmp")
        with open(tmp, "wb") as file:
            os.fchmod(file.fileno(), 0o600)
            file.write(json.dumps(self.data).encode())
        tmp.replace(self.path)

    async def pair(self, reader, writer, address):
        # Only the owner of the private Unix socket can request or approve a QR.
        if self.invite:
            writer.close()
            return
        invite = (str(uuid.uuid4()), secrets.token_bytes(32), writer, asyncio.get_running_loop().create_future())
        self.invite = invite
        try:
            def url64(data):
                return base64.urlsafe_b64encode(data).decode().rstrip("=")
            query = urlencode(dict(v=2, id=self.data["id"], n="Home", a=address, p=7420,
                                   k=url64(self.private.public_key().public_bytes_raw()),
                                   i=invite[0], t=url64(invite[1])))
            writer.write(f"c3remote://pair?{query}\n".encode())
            await writer.drain()
            # One reader owns the socket, including disconnects before a scan.
            reply = await asyncio.wait_for(reader.readline(), 120)
            if self.invite is not invite and reply == b"yes\n":
                if not invite[3].done():
                    invite[3].set_result(True)
        except (TimeoutError, ConnectionError):
            pass
        finally:
            if not invite[3].done():
                invite[3].set_result(False)
            if self.invite is invite:
                self.invite = None
            writer.close()

    async def authenticate(self, ws):
        hello = json.loads(await ws.recv())["hello"]["_0"]
        device = hello["deviceId"]
        nonce = decode(hello["nonce"])
        if hello["protocolVersion"] != 2 or not 0 < len(device) <= 128 or len(nonce) != 32:
            raise ValueError("Invalid hello")
        pairing = hello.get("pairing")
        if pairing:
            invite = self.invite
            public = decode(pairing["clientPublicKey"])
            if not invite or pairing["inviteId"] != invite[0] or not hmac.compare_digest(
                    mac(invite[1], public + device.encode()), decode(pairing["proof"])):
                raise ValueError("Invalid invite")
            self.invite = None
            _, _, writer, approved = invite
            try:
                writer.write((ascii(hello["deviceName"][:64]) + "\n").encode())
                await writer.drain()
                if not await asyncio.wait_for(approved, 90):
                    raise ValueError("Declined")
            finally:
                writer.close()
        else:
            public = decode(self.data["devices"][device])
        shared = self.private.exchange(X25519PublicKey.from_public_bytes(public))
        key = derive(shared, b"otoni-v1-longterm", (self.data["id"] + "|" + device).encode())
        host_nonce = secrets.token_bytes(32)
        salt = nonce + host_nonce
        challenge = dict(hostName="Home", hostId=self.data["id"], nonce=b64(host_nonce),
                         proof=b64(mac(key, b"host" + salt)))
        await ws.send(json.dumps(wrap("challenge", challenge)).encode())
        proof = json.loads(await asyncio.wait_for(ws.recv(), 6))["auth"]["_0"]["proof"]
        if not hmac.compare_digest(mac(key, b"client" + salt), decode(proof)):
            raise ValueError("Bad proof")
        if pairing:
            self.data["devices"][device] = b64(public)
            self.save()
        return Channel(ws, derive(key, salt, b"otoni-v1-session"))
