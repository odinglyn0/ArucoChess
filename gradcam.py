import asyncio
import base64
import copy
import io
import time

from aiohttp import web


class Overlay:
    def __init__(self, vision, sid):
        self.vision = vision
        self.sid = sid
        self.clients = set()
        self.pending = None
        self.latest = None
        self.block = copy.deepcopy(vision.model.blocks[-1]).float().cpu().requires_grad_(False)
        self.norm = copy.deepcopy(vision.model.norm).float().cpu().requires_grad_(False)
        self.block.attn.fused_attn = False
        app = web.Application()
        app.router.add_get("/gradcam/{sid}", self.stream)
        self.runner = web.AppRunner(app, access_log=None)

    async def stream(self, request):
        if (request.host != "127.0.0.1:8788" or request.match_info["sid"] != self.sid
                or request.headers.get("Origin") not in {"http://127.0.0.1:8787", "http://127.0.0.1:8789"}):
            raise web.HTTPForbidden()
        ws = web.WebSocketResponse(heartbeat=10, max_msg_size=1024)
        await ws.prepare(request)
        self.clients.add(ws)
        try:
            async for _ in ws:
                break
        finally:
            self.clients.discard(ws)
        return ws

    async def open(self):
        await self.runner.setup()
        try:
            await web.TCPSite(self.runner, "127.0.0.1", 8788).start()
        except OSError:
            print("Grad-CAM port unavailable, continuing recognition", flush=True)

    async def close(self):
        if self.pending:
            self.pending.cancel()
            await asyncio.gather(self.pending, return_exceptions=True)
        for ws in list(self.clients):
            await ws.close()
        await self.runner.cleanup()

    @property
    def ready(self):
        return bool(self.clients)

    def compute(self, tokens, targets, obscured):
        import numpy as np
        from PIL import Image

        torch = self.vision.torch
        with torch.enable_grad():
            x = tokens.float().detach().requires_grad_()
            cls = self.norm(self.block(x))[:, 0]
            raw, enhanced = torch.nn.functional.normalize(cls).chunk(2)
            descriptors = torch.nn.functional.normalize(torch.cat((raw, enhanced), dim=1))
            objective = (descriptors * targets).sum()
            gradient = torch.autograd.grad(objective, x)[0][:, -64:]
            weights = gradient.mean(dim=1, keepdim=True)
            maps = (x.detach()[:, -64:] * weights).sum(dim=-1).relu()
            maps = sum(maps.chunk(2)).reshape(64, 8, 8)
            maps = maps / maps.amax(dim=(1, 2), keepdim=True).clamp_min(1e-10)
            if obscured:
                maps[obscured] = 0
            heat = maps.view(8, 8, 8, 8).permute(0, 2, 1, 3).reshape(64, 64).numpy()
        palette = [[28, 72, 222, 0], [24, 178, 255, 54], [75, 235, 190, 113],
                   [255, 210, 62, 168], [255, 76, 44, 217]]
        rgba = np.stack([np.interp(heat, np.linspace(0, 1, len(palette)), channel)
                         for channel in zip(*palette)], axis=-1).astype("uint8")
        data = io.BytesIO()
        Image.fromarray(rgba).save(data, format="PNG")
        return base64.b64encode(data.getvalue()).decode()

    def schedule(self, frame, capture, elapsed):
        if not capture or not self.ready:
            return
        self.latest = (frame, capture, elapsed)
        if self.pending is None or self.pending.done():
            self.pending = asyncio.create_task(self.drain())

    async def drain(self):
        while self.latest:
            latest, self.latest = self.latest, None
            if self.clients:
                await self.publish(*latest)

    async def publish(self, frame, capture, elapsed):
        try:
            start = time.monotonic()
            png = await asyncio.to_thread(self.compute, *capture, frame.get("obscured", []))
            payload = dict(seq=frame["seq"], revision=frame["recognition"]["revision"], png=png,
                           inferenceMs=elapsed, camMs=round((time.monotonic() - start) * 1000))
            await asyncio.gather(*(client.send_json(payload) for client in list(self.clients)),
                                 return_exceptions=True)
        except Exception as error:
            print("Grad-CAM unavailable", type(error).__name__, str(error)[:150], flush=True)
