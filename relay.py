import asyncio
from collections import deque
from datetime import datetime
import base64
import hashlib
import io
import json
from pathlib import Path
import re
import secrets
import time
import uuid

import aiohttp
from aiohttp import WSMsgType, web
from cryptography.exceptions import InvalidTag
from cryptography.hazmat.primitives import hashes, serialization
from cryptography.hazmat.primitives.asymmetric import padding, rsa
from cryptography.hazmat.primitives.ciphers.aead import AESGCM
from snapshot import capture
import segno
import psutil

ORIGIN = "http://127.0.0.1:8787"
ROOT = Path(__file__).parent
DIST = ROOT / "web/dist"


class CloudError(Exception):
    pass


def key_valid(key, private):
    if not isinstance(key, str):
        return False
    if key.startswith("sb_secret_" if private else "sb_publishable_"):
        return len(key) > 24
    try:
        body = key.split(".")[1]
        return json.loads(base64.urlsafe_b64decode(body + "==="))["role"] == (
            "service_role" if private else "anon"
        )
    except (ValueError, KeyError, TypeError, IndexError):
        return False


def credentials(data):
    match = re.fullmatch(
        r"(?:https://)?([a-z0-9]{20})(?:\.supabase\.co)?/?",
        data.get("project", "").strip(),
    )
    anon, private = data.get("anon", "").strip(), data.get("private", "").strip()
    if not match or not key_valid(anon, False) or not key_valid(private, True):
        raise CloudError(
            "Enter a hosted project URL, publishable or anon key, and a secret or service_role key."
        )
    return dict(project=match[1], anon=anon, private=private)


class KeyEnvelope:
    def __init__(self):
        self.key = rsa.generate_private_key(public_exponent=65537, key_size=3072)

    def public(self):
        return self.key.public_key().public_bytes(
            serialization.Encoding.DER, serialization.PublicFormat.SubjectPublicKeyInfo
        )

    def open(self, data):
        try:
            secret = self.key.decrypt(
                base64.b64decode(data["wrapped"], validate=True),
                padding.OAEP(
                    mgf=padding.MGF1(hashes.SHA256()),
                    algorithm=hashes.SHA256(),
                    label=None,
                ),
            )
            iv = base64.b64decode(data["iv"], validate=True)
            blob = base64.b64decode(data["sealed"], validate=True)
            return json.loads(AESGCM(secret).decrypt(iv, blob, None))
        except (ValueError, KeyError, TypeError, InvalidTag):
            raise CloudError(
                "Could not unlock credentials. Refresh the dashboard and try again."
            ) from None


def vault(value=None):
    from keyring.backends.macOS import Keyring

    store = Keyring()
    if value is not None:
        store.set_password("ArucoChess", "supabase", json.dumps(value))
    return json.loads(store.get_password("ArucoChess", "supabase") or "null")


@web.middleware
async def local(request, handler):
    if (
        request.host != "127.0.0.1:8787"
        or request.headers.get("Origin", ORIGIN) != ORIGIN
    ):
        raise web.HTTPForbidden()
    if request.headers.get("Sec-Fetch-Site", "none") not in {"none", "same-origin"}:
        raise web.HTTPForbidden()
    if request.method != "GET" and request.headers.get("Origin") != ORIGIN:
        raise web.HTTPForbidden()
    try:
        result = await handler(request)
    except CloudError as error:
        result = web.json_response({"error": str(error)}, status=400)
    except (aiohttp.ClientError, TimeoutError):
        result = web.json_response(
            {"error": "Supabase unreachable. Check the project and network."},
            status=503,
        )
    result.headers["Cache-Control"] = "no-store"
    result.headers["Content-Security-Policy"] = (
        "default-src 'self'; img-src 'self' blob: data:; style-src 'self' 'unsafe-inline'; "
        "frame-ancestors 'none'; connect-src 'self' ws://127.0.0.1:8787 ws://127.0.0.1:8788"
    )
    return result


class Table:
    def __init__(self, client, config):
        self.client = client
        self.project = config["project"]
        self.anon = config["anon"]
        self.headers = {"apikey": config["private"], "Prefer": "return=representation"}
        if config["private"].startswith("eyJ"):
            self.headers["Authorization"] = "Bearer " + config["private"]

    async def request(self, method, params, body=None):
        url = f"https://{self.project}.supabase.co/rest/v1/chess_sessions"
        async with self.client.request(
            method,
            url,
            params=params,
            headers=self.headers,
            json=body,
            allow_redirects=False,
        ) as response:
            if response.status not in (200, 201):
                raise CloudError(
                    f"Data API returned {response.status}. Check the keys and run the session migration."
                )
            return await response.json()


class Trace:
    def __init__(self):
        self.items = deque()
        self.process = psutil.Process()
        self.used = 0
        self.limit = 2 << 20
        self.next_check = 0

    def append(self, text):
        now = time.monotonic()
        if now >= self.next_check:
            self.next_check = now + 3
            available = psutil.virtual_memory().available
            rss = self.process.memory_info().rss
            self.limit = min(2 << 20, max(128 << 10, available // 512),
                             max(128 << 10, ((512 << 20) - rss) // 128))
        data = (text[:512].replace("\n", " ") + "\n").encode()
        self.items.append(data)
        self.used += len(data)
        while self.used > self.limit:
            self.used -= len(self.items.popleft())

    def host(self, message):
        self.append(datetime.now().strftime("%H:%M:%S.%f")[:-3] + "  mac · " + message)

    def latest(self, query):
        result = []
        for raw in reversed(self.items):
            line = raw.decode().rstrip()
            if not query or query in line.casefold():
                result.append(line)
                if len(result) >= 180:
                    break
        return dict(used=self.used, limit=self.limit, lines=result)


class Session:
    def __init__(self, table, send):
        self.table = table
        self.send = send
        self.sid = str(uuid.uuid4())
        self.invite = secrets.token_urlsafe(32)
        self.key = AESGCM.generate_key(bit_length=256)
        self.topic = "realtime:chess-" + self.sid
        self.where = {"id": "eq." + self.sid}
        self.tasks = []
        self.state = {"phase": "pair", "sid": self.sid}
        self.last_frame = -1
        self.trace = Trace()
        self.closed = False

    def qr(self):
        data = dict(
            project=self.table.project,
            anon=self.table.anon,
            sid=self.sid,
            invite=self.invite,
            key=base64.b64encode(self.key).decode(),
        )
        output = io.BytesIO()
        segno.make(json.dumps(data, separators=(",", ":")), error="m").save(
            output, kind="svg", scale=6
        )
        return output.getvalue()

    async def start(self):
        await self.table.request(
            "POST",
            {"select": "id"},
            dict(
                id=self.sid,
                invite_hash=hashlib.sha256(self.invite.encode()).hexdigest(),
            ),
        )
        self.trace.host("Supabase Data API → invite created")
        self.tasks = [
            asyncio.create_task(self.watch()),
            asyncio.create_task(self.realtime()),
        ]

    async def close(self):
        self.closed = True
        for task in self.tasks:
            task.cancel()
        await asyncio.gather(*self.tasks, return_exceptions=True)
        self.key = self.invite = None
        self.state = {"phase": "idle"}
        await self.table.request("DELETE", {**self.where, "select": "id"})

    async def command(self, data):
        if data.get("sid", self.sid) != self.sid:
            raise CloudError("Camera session changed.")
        if self.state.get("phase") != "live" or self.state.get("pending"):
            raise CloudError("Wait for the phone to finish the previous command.")
        number = self.state["revision"]
        self.trace.host(f"dashboard → Supabase Data API · command revision {number + 1}")
        rows = await self.table.request(
            "PATCH",
            {
                **self.where,
                "revision": f"eq.{number}",
                "applied": f"eq.{number}",
                "expires_at": "gt.now",
                "select": "revision",
            },
            dict(command=data, revision=number + 1),
        )
        if not rows:
            raise CloudError("Session changed. Wait for a fresh observation.")

    async def watch(self):
        while not self.closed:
            try:
                rows = await self.table.request(
                    "GET",
                    {
                        **self.where,
                        "select": "report,revision,applied,invite_hash",
                        "expires_at": "gt.now",
                    },
                )
                if not rows:
                    self.state = {"phase": "idle"}
                    self.invite = self.key = None
                    self.send()
                    return
                row = rows[0]
                self.trace.host(f"Supabase Data API → revision {row['revision']} · iPhone applied {row['applied']}")
                if row["invite_hash"] is None:
                    self.invite = None
                self.state = dict(
                    phase="live"
                    if row["report"]
                    else "pair"
                    if self.invite
                    else "claim",
                    sid=self.sid,
                    report=row["report"],
                    revision=row["revision"],
                    pending=row["applied"] != row["revision"],
                )
                self.send()
            except (CloudError, aiohttp.ClientError, TimeoutError):
                self.state = {"phase": "retry"}
                self.send()
            await asyncio.sleep(0.55)

    def decode(self, packet):
        if packet.get("topic") != self.topic or packet.get("event") != "broadcast":
            return
        try:
            raw = base64.b64decode(packet["payload"]["payload"]["box"], validate=True)
            data = AESGCM(self.key).decrypt(raw[:12], raw[12:], None)
            meta = json.loads(data.split(b"\n", 1)[0])
            if meta["seq"] > self.last_frame and self.state["phase"] == "live":
                self.last_frame = meta["seq"]
                records = meta.get("trace")
                if isinstance(records, list):
                    for record in records[:32]:
                        if isinstance(record, str):
                            self.trace.append(record)
                self.trace.host(f"Supabase Realtime → decrypted {len(data)} B · seq {self.last_frame} → dashboard")
                self.send(data)
        except (ValueError, KeyError, InvalidTag, TypeError):
            return

    async def realtime(self):
        url = f"wss://{self.table.project}.supabase.co/realtime/v1/websocket"
        while not self.closed and self.state["phase"] != "idle":
            try:
                async with self.table.client.ws_connect(
                    url,
                    params={"apikey": self.table.anon, "vsn": "1.0.0"},
                    max_msg_size=400000,
                ) as ws:
                    config = {
                        "broadcast": {"ack": False, "self": False},
                        "presence": {"enabled": False},
                        "private": False,
                        "postgres_changes": [],
                    }
                    await ws.send_json(
                        dict(
                            topic=self.topic,
                            event="phx_join",
                            payload=dict(config=config),
                            ref="1",
                        )
                    )
                    deadline = time.monotonic() + 15
                    while self.state["phase"] != "idle":
                        if time.monotonic() >= deadline:
                            await ws.send_json(
                                dict(
                                    topic="phoenix",
                                    event="heartbeat",
                                    payload={},
                                    ref=str(time.monotonic_ns()),
                                )
                            )
                            deadline = time.monotonic() + 15
                        try:
                            msg = await ws.receive(timeout=2)
                        except TimeoutError:
                            continue
                        if msg.type != WSMsgType.TEXT:
                            break
                        packet = msg.json()
                        if (
                            packet["event"] in ("phx_error", "phx_close")
                            or (packet.get("payload") or {}).get("status") == "error"
                        ):
                            break
                        self.decode(packet)
            except (aiohttp.ClientError, TimeoutError, ValueError, ConnectionError):
                pass
            await asyncio.sleep(2)


class Dashboard:
    def __init__(self):
        self.table = None
        self.session = None
        self.viewers = set()
        self.lock = asyncio.Lock()
        self.envelope = KeyEnvelope()

    def status(self):
        state = self.session.state if self.session else {"phase": "idle"}
        return json.dumps(
            dict(project=self.table.project if self.table else None, **state)
        )

    def publish(self, event=None):
        event = event or self.status()
        for queue in self.viewers:
            if queue.full():
                queue.get_nowait()
            queue.put_nowait(event)

    async def lifecycle(self, app):
        async with aiohttp.ClientSession(
            timeout=aiohttp.ClientTimeout(total=6)
        ) as client:
            self.client = client
            config = await asyncio.to_thread(vault)
            if config:
                self.table = Table(client, config)
            pairing = asyncio.create_task(self.standby())
            try:
                yield
            finally:
                pairing.cancel()
                await asyncio.gather(pairing, return_exceptions=True)
                await self.stop()

    async def standby(self):
        while True:
            await asyncio.sleep(0.5)
            if not self.viewers or not self.table:
                continue
            try:
                async with self.lock:
                    if self.session and self.session.state["phase"] != "idle":
                        continue
                    await self.stop()
                    session = Session(self.table, self.publish)
                    await session.start()
                    self.session = session
                    self.publish()
            except (CloudError, aiohttp.ClientError, TimeoutError):
                self.publish(
                    json.dumps(dict(project=self.table.project, phase="retry"))
                )
                await asyncio.sleep(3)

    async def stop(self):
        old, self.session = self.session, None
        self.publish()
        if old:
            await old.close()

    async def action(self, request):
        async with self.lock:
            data = await request.json()
            action = request.match_info["operation"]
            if action == "end":
                await self.stop()
            elif action == "configure":
                config = credentials(self.envelope.open(data))
                table = Table(self.client, config)
                await table.request("GET", {"select": "id", "limit": "0"})
                await self.stop()
                await asyncio.to_thread(vault, config)
                self.table = table
            elif action == "start" and self.table:
                await self.stop()
                session = Session(self.table, self.publish)
                await session.start()
                self.session = session
            elif action == "command" and self.session:
                await self.session.command(data)
            else:
                raise CloudError("Connect Supabase and start a session first.")
            self.publish()
            return web.json_response({"ok": True})

    async def qr(self, request):
        if (
            not self.session
            or not self.session.invite
            or request.query.get("sid", self.session.sid) != self.session.sid
        ):
            raise web.HTTPGone()
        return web.Response(body=self.session.qr(), content_type="image/svg+xml")

    async def stream(self, request):
        if request.headers.get("Origin") != ORIGIN:
            raise web.HTTPForbidden()
        ws = web.WebSocketResponse(heartbeat=10, compress=False)
        await ws.prepare(request)
        queue = asyncio.Queue(maxsize=4)
        self.viewers.add(queue)
        queue.put_nowait(self.status())

        async def send():
            while True:
                data = await queue.get()
                if isinstance(data, bytes):
                    await ws.send_bytes(data)
                else:
                    await ws.send_str(data)

        sender = asyncio.create_task(send())
        try:
            async for _ in ws:
                break
        finally:
            self.viewers.remove(queue)
            sender.cancel()
            await asyncio.gather(sender, return_exceptions=True)
        return ws

    async def trace(self, request):
        session = self.session
        if not session or session.state.get("phase") != "live" or request.query.get("sid") != session.sid:
            raise web.HTTPNotFound()
        if request.query.get("download") == "1":
            return web.Response(body=b"".join(session.trace.items), content_type="text/plain",
                                headers={"Content-Disposition": "attachment; filename=device-trace.txt"})
        return web.json_response(session.trace.latest(request.query.get("q", "")[:100].casefold()))

    async def snapshot(self, request):
        session = self.session
        data = await request.json()
        if not session or session.sid != data.get("sid") or data.get("fullFrame") is not True:
            raise CloudError("Request a full frame from the current camera.")
        try:
            photo = await capture(session.table.project, session.table.anon, session.sid)
        except (ValueError, TimeoutError, aiohttp.ClientError, ConnectionError):
            raise CloudError("Photo unavailable. Check the phone and try again.") from None
        if session is not self.session or session.closed:
            raise CloudError("Camera session changed.")
        return web.Response(body=photo, content_type="application/zip", headers={
            "Content-Disposition": "attachment; filename=chess-frame.zip"
        })

    async def index(self, request):
        return web.FileResponse(DIST / "index.html")

    async def public_key(self, request):
        return web.Response(body=self.envelope.public())

    async def migration(self, request):
        return web.Response(
            text=next((ROOT / "supabase/migrations").glob("*.sql")).read_text()
        )

    def app(self):
        app = web.Application(middlewares=[local], client_max_size=8192)
        app.cleanup_ctx.append(self.lifecycle)
        app.router.add_get("/", self.index)
        app.router.add_get("/migration.sql", self.migration)
        app.router.add_get("/public-key", self.public_key)
        app.router.add_get("/pair.svg", self.qr)
        app.router.add_get("/live", self.stream)
        app.router.add_get("/trace", self.trace)
        app.router.add_post("/api/snapshot", self.snapshot)
        app.router.add_post("/api/{operation}", self.action)
        app.router.add_static("/assets", DIST / "assets")
        return app


if __name__ == "__main__":
    web.run_app(Dashboard().app(), host="127.0.0.1", port=8787, access_log=None)
