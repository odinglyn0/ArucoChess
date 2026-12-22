import argparse
import asyncio
import base64
import hashlib
import io
import json
from pathlib import Path
import time
import zipfile

import aiohttp

ORIGIN = "http://127.0.0.1:8787"
SHA = "55cbb5d887b336d430e649c277b85a1429e724871f9d02ac16203235886d8c7b"


def index(name):
    return (8 - int(name[1])) * 8 + ord(name[0]) - 97


def square(i):
    return chr(97 + i % 8) + str(8 - i // 8)


def still(path):
    from PIL import Image

    with zipfile.ZipFile(path) as archive:
        data = json.loads(archive.read("frame.json"))
        image = Image.open(io.BytesIO(archive.read("frame.jpg")))
        grid = data["grid"]
        if len(grid) != 9 or any(len(row) != 9 for row in grid):
            raise ValueError("No complete grid in still")
        mesh = []
        for y in range(8):
            for x in range(8):
                box = (112*x, 112*y, 112*(x+1), 112*(y+1))
                corners = grid[y][x] + grid[y+1][x] + grid[y+1][x+1] + grid[y][x+1]
                mesh.append((box, tuple(corners)))
        board = image.transform((896, 896), Image.Transform.MESH, mesh, Image.Resampling.BICUBIC)
        return board, data["observation"]["recognition"]["squares"]


class Vision:
    def __init__(self, path):
        import torch
        import timm
        from safetensors.torch import load_file

        with open(path, "rb") as file:
            if hashlib.file_digest(file, "sha256").hexdigest() != SHA:
                raise ValueError("Unexpected DINOv2 checkpoint")
        torch.set_num_threads(3)
        device = "cuda" if torch.cuda.is_available() else "mps" if torch.backends.mps.is_available() else "cpu"
        self.torch = torch
        self.model = timm.create_model("vit_base_patch14_dinov2.lvd142m", num_classes=0)
        self.model.load_state_dict(load_file(str(path)))
        self.model.set_input_size(img_size=112)
        self.model.eval().to(device)
        if device != "cpu":
            self.model.half()
        self.device = device
        self.references = []
        self.labels = []
        print("dinov2 vit-b/14", device, flush=True)

    def features(self, image):
        import numpy as np
        torch = self.torch
        with torch.inference_mode():
            side = image.width // 8
            x = torch.from_numpy(np.array(image.convert("RGB"))).float() / 255
            x = (x - torch.tensor([0.485, 0.456, 0.406])) / torch.tensor([0.229, 0.224, 0.225])
            x = x.view(8, side, 8, side, 3).permute(0, 2, 4, 1, 3).reshape(64, 3, side, side)
            x = torch.nn.functional.interpolate(x, size=112, mode="bicubic", align_corners=False)
            x = x.to(self.device, dtype=next(self.model.parameters()).dtype)
            z = torch.cat([self.model(batch) for batch in x.split(16)])
            return torch.nn.functional.normalize(z.float()).cpu()

    def learn(self, image, labels):
        self.references.append(self.features(image))
        self.labels.extend(labels)

    def classify(self, image):
        torch = self.torch
        sims = self.features(image) @ torch.cat(self.references).T
        columns = {label: [i for i, value in enumerate(self.labels) if value == label]
                   for label in sorted(set(self.labels))}
        scores = torch.stack([sims[:, inds].amax(dim=1) for inds in columns.values()], dim=1)
        return [dict(zip(columns, row)) for row in scores.tolist()]


def best(scores):
    return max(scores, key=scores.get)


def agrees(scores, expected, margin=0.035):
    return (scores.get(expected, -1) >= 0.55
            and scores[expected] - max(v for k, v in scores.items() if k != expected) >= margin)


def verdict(game, scores):
    supported = []
    for move in game["options"]:
        if move not in game["legal"]:
            continue
        src, dst = index(move), index(move[2:])
        piece = game["squares"][src]
        arriving = piece if len(move) == 4 else piece[0] + move[4].upper()
        if agrees(scores[src], "") and agrees(scores[dst], arriving):
            supported.append(move)
    return supported[0] if len(supported) == 1 else None


class Votes:
    def __init__(self):
        self.key = None

    def update(self, game, scores, seq):
        key = (game["revision"], game.get("proposal"))
        if self.key != key or seq - self.last > 2000:
            self.key, self.votes = key, []
        elif seq <= self.last:
            return
        self.last = seq
        if not key[1]:
            return
        self.votes.append(verdict(game, scores))
        choice = self.votes[-1]
        answer = dict(type="reviewResult", revision=key[0], proposal=key[1])
        if len(self.votes) >= 2 and choice and choice == self.votes[-2]:
            return dict(answer, move=choice)
        if len(self.votes) >= 4:
            return answer


async def run(model, learn_current):
    from PIL import Image

    queue = asyncio.Queue(maxsize=1)
    votes = Votes()
    async with aiohttp.ClientSession(headers={"Origin": ORIGIN}) as client, client.ws_connect(
        ORIGIN + "/live", origin=ORIGIN
    ) as ws:
        state = await ws.receive_json()
        if state["phase"] != "live" or state["report"]["mode"] != "track":
            raise ValueError("Pair a tracking camera first")
        sid = state["sid"]

        async def send(command):
            if state.get("pending") or state.get("sid") != sid:
                return False
            async with client.post(ORIGIN + "/api/command", json=dict(command, sid=sid)) as response:
                return response.status == 200

        async def listen():
            nonlocal state
            renew = 0
            async for message in ws:
                if message.type == aiohttp.WSMsgType.TEXT:
                    state = message.json()
                    if state.get("sid") != sid or state.get("phase") != "live":
                        return
                    report = state["report"]
                    if report["feed"] == "blank" or report["mode"] != "track":
                        return
                    if time.monotonic() >= renew and await send(dict(type="reviewBoard", enabled=True)):
                        renew = time.monotonic() + 14
                elif message.type == aiohttp.WSMsgType.BINARY:
                    frame = json.loads(message.data.split(b"\n", 1)[0])
                    if frame.get("reviewCrop") and frame.get("recognition"):
                        if queue.full():
                            queue.get_nowait()
                        queue.put_nowait(frame)

        async def process():
            calibration = None
            previous = None
            printed = 0
            while True:
                frame = await queue.get()
                game = frame["recognition"]
                image = Image.open(io.BytesIO(base64.b64decode(frame["reviewCrop"])))
                if image.size != (400, 400):
                    continue
                start = time.monotonic()
                if len(model.references) < 3 and (learn_current or game["start"] and not game["ply"]):
                    if calibration is None:
                        calibration = game["revision"]
                    if game["revision"] == calibration and not game.get("proposal"):
                        await asyncio.to_thread(model.learn, image, game["squares"])
                        print("reference", len(model.references), round((time.monotonic()-start)*1000), "ms")
                        continue
                if not model.references:
                    continue
                scores = await asyncio.to_thread(model.classify, image)
                differences = {square(i): best(row) or "-" for i, row in enumerate(scores)
                               if best(row) != game["squares"][i]}
                if game.get("proposal") or previous != game["revision"] or start - printed > 5:
                    print(frame["seq"], round((time.monotonic()-start)*1000), "ms", game["recent"],
                          game["status"], game.get("options"), "disagreement", differences, flush=True)
                    previous, printed = game["revision"], start
                result = votes.update(game, scores, frame["seq"])
                if result and await send(result):
                    print("review", result.get("move", "inconclusive"), flush=True)

        tasks = [asyncio.create_task(listen()), asyncio.create_task(process())]
        try:
            done, _ = await asyncio.wait(tasks, return_when=asyncio.FIRST_COMPLETED)
            for task in done:
                task.result()
        finally:
            for task in tasks:
                task.cancel()
            await asyncio.gather(*tasks, return_exceptions=True)
            await send(dict(type="reviewBoard", enabled=False))


if __name__ == "__main__":
    parser = argparse.ArgumentParser()
    parser.add_argument("--weights", type=Path, default=Path(".build/models/model.safetensors"))
    parser.add_argument("--reference", type=Path)
    parser.add_argument("--photo", type=Path)
    parser.add_argument("--learn-current", action="store_true")
    args = parser.parse_args()
    model = Vision(args.weights)
    if args.reference:
        model.learn(*still(args.reference))
    if args.photo:
        if not args.reference:
            parser.error("--photo needs a known --reference")
        values = model.classify(still(args.photo)[0])
        print(json.dumps({square(i): row for i, row in enumerate(values)}))
    else:
        asyncio.run(run(model, args.learn_current))
