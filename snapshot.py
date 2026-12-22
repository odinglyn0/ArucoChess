import asyncio
import base64
import io
import json
import uuid
import zipfile

import aiohttp
from cryptography.exceptions import InvalidTag
from cryptography.hazmat.primitives.ciphers.aead import AESGCM

ORIGIN = "http://127.0.0.1:8787"


class Photo:
    def __init__(self, request_id):
        self.id = request_id
        self.key = None
        self.count = None
        self.parts = {}

    def add(self, payload):
        i, n = payload["index"], payload["count"]
        if type(i) is not int or type(n) is not int or not 0 <= i < n <= 256:
            return
        if self.count not in (None, n) or i in self.parts:
            return
        box = base64.b64decode(payload["box"], validate=True)
        if len(box) > 96028:
            return
        aad = f"{self.id}/{i}/{n}".encode()
        part = self.key.decrypt(box[:12], box[12:], aad)
        self.count = n
        self.parts[i] = part

    def archive(self):
        raw = b"".join(self.parts[i] for i in range(self.count))
        meta, image = raw.split(b"\n", 1)
        if json.loads(meta)["id"] != self.id or not image.startswith(b"\xff\xd8"):
            raise ValueError("Invalid still")
        result = io.BytesIO()
        with zipfile.ZipFile(result, "w") as archive:
            archive.writestr("frame.json", meta)
            archive.writestr("frame.jpg", image)
        return result.getvalue()


async def capture(project, anon, sid):
    photo = Photo(str(uuid.uuid4()))
    topic = "realtime:still-" + photo.id
    url = f"wss://{project}.supabase.co/realtime/v1/websocket"
    async with (
        asyncio.timeout(60),
        aiohttp.ClientSession() as client,
        client.ws_connect(ORIGIN + "/live", origin=ORIGIN) as live,
        client.ws_connect(url, params={"apikey": anon, "vsn": "1.0.0"}, max_msg_size=150000) as ws,
    ):
        state = await live.receive_json()
        if state.get("phase") != "live" or sid and state.get("sid") != sid:
            raise ValueError("Camera session changed")
        sid = state["sid"]
        config = {"broadcast": {"ack": False, "self": False}, "presence": {"enabled": False},
                  "private": False, "postgres_changes": []}
        await ws.send_json(dict(topic=topic, event="phx_join", payload=dict(config=config), ref="1"))
        reply = await ws.receive_json(timeout=6)
        if reply.get("payload", {}).get("status") != "ok":
            raise ValueError("Photo channel unavailable")
        command = dict(type="snapshot", id=photo.id, fullFrame=True, sid=sid)
        async with client.post(ORIGIN + "/api/command", headers={"Origin": ORIGIN}, json=command) as response:
            if response.status != 200:
                raise ValueError("Camera busy")
        async def watch():
            async for message in live:
                if message.type == aiohttp.WSMsgType.TEXT:
                    status = message.json()
                    if status.get("sid") != sid or status.get("report", {}).get("feed") == "blank":
                        raise ValueError("Camera session ended")
                elif message.type == aiohttp.WSMsgType.BINARY and not photo.key:
                    header = json.loads(message.data.split(b"\n", 1)[0]).get("still", {})
                    if header.get("id") == photo.id:
                        photo.key = AESGCM(base64.b64decode(header["key"], validate=True))
                        ready.set()
            raise ValueError("Dashboard disconnected")

        async def receive():
            await asyncio.wait_for(ready.wait(), timeout=10)
            while len(photo.parts) != photo.count:
                try:
                    packet = await ws.receive_json(timeout=8)
                except TimeoutError:
                    await ws.send_json(dict(topic="phoenix", event="heartbeat", payload={}, ref="2"))
                    continue
                if packet.get("topic") != topic or packet.get("event") != "broadcast":
                    continue
                try:
                    photo.add(packet["payload"]["payload"])
                except (KeyError, ValueError, TypeError, InvalidTag):
                    continue
            return await asyncio.to_thread(photo.archive)

        ready = asyncio.Event()
        tasks = [asyncio.create_task(watch()), asyncio.create_task(receive())]
        try:
            done, _ = await asyncio.wait(tasks, return_when=asyncio.FIRST_COMPLETED)
            return next(iter(done)).result()
        finally:
            for task in tasks:
                task.cancel()
            await asyncio.gather(*tasks, return_exceptions=True)


if __name__ == "__main__":
    import sys
    from relay import vault

    config = vault()
    data = asyncio.run(capture(config["project"], config["anon"], None))
    with open(sys.argv[1], "xb") as file:
        file.write(data)
