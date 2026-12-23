import argparse
import asyncio
import base64
import hashlib
import io
import json
from pathlib import Path
import sys
import time
import zipfile

import aiohttp

from gradcam import Overlay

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
        self.textures = []
        self.obscured = []
        print("dinov2 vit-b/14", device, flush=True, file=sys.stderr)

    def features(self, image):
        import numpy as np
        torch = self.torch
        with torch.inference_mode():
            side = image.width // 8
            x = torch.from_numpy(np.array(image.convert("RGB"))).float() / 255
            x = x.view(8, side, 8, side, 3).permute(0, 2, 4, 1, 3).reshape(64, 3, side, side)
            x = torch.nn.functional.interpolate(x, size=112, mode="bicubic", align_corners=False)
            core = x[:, :, 8:-8, 8:-8]
            mean = core.mean(dim=(1, 2, 3), keepdim=True)
            deviation = core.std(dim=(1, 2, 3), keepdim=True)
            enhanced = ((x - mean) / (4 * deviation.clamp_min(0.035)) + 0.5).clamp(0, 1)
            x = torch.cat((x, enhanced))
            mu = torch.tensor([0.485, 0.456, 0.406]).view(1, 3, 1, 1)
            sigma = torch.tensor([0.229, 0.224, 0.225]).view(1, 3, 1, 1)
            x = ((x - mu) / sigma).to(self.device, dtype=next(self.model.parameters()).dtype)
            z = torch.cat([self.model(batch) for batch in x.split(16)])
            raw, enhanced = torch.nn.functional.normalize(z.float()).cpu().chunk(2)
            return torch.nn.functional.normalize(torch.cat((raw, enhanced), dim=1))

    @staticmethod
    def texture(image):
        import numpy as np
        side = image.width // 8
        edge = side // 7
        pixels = np.asarray(image.convert("L")).reshape(8, side, 8, side).transpose(0, 2, 1, 3)
        core = pixels.reshape(64, side, side)[:, edge:-edge, edge:-edge]
        return np.std(core, axis=(1, 2))

    def learn(self, image, labels, obscured=()):
        self.obscured.extend(len(self.labels) + i for i in obscured)
        self.textures.append(self.texture(image))
        self.references.append(self.features(image))
        self.labels.extend(labels)

    def classify(self, image, explain=False):
        torch = self.torch
        tokens = []
        handle = None
        if explain:
            handle = self.model.blocks[-1].register_forward_pre_hook(
                lambda module, inputs: tokens.append(inputs[0].detach())
            )
        try:
            gallery = torch.cat(self.references)
            sims = self.features(image) @ gallery.T
            if self.obscured:
                sims[:, self.obscured] = -1
        finally:
            if handle is not None:
                handle.remove()
        columns = {label: [i for i, value in enumerate(self.labels) if value == label]
                   for label in sorted(set(self.labels))}
        scores = torch.stack([sims[:, inds].amax(dim=1) for inds in columns.values()], dim=1)
        rows = [dict(zip(columns, row)) for row in scores.tolist()]
        for i, row in enumerate(rows):
            local = {}
            for j in range(i, len(self.labels), 64):
                label = self.labels[j]
                local[label] = max(local.get(label, -1), sims[i, j].item())
            nearest = best(local)
            if local[nearest] > 0.73 and local[nearest] >= max(row.values()) - 0.02:
                row[nearest] = min(1.0, row[nearest] + 0.045)
        if explain:
            chosen = [max(columns[best(row)], key=lambda j: sims[i, j]) for i, row in enumerate(rows)]
            return rows, (torch.cat(tokens).cpu(), gallery[chosen])
        return rows, None


def best(scores):
    return max(scores, key=scores.get)


def agrees(scores, expected, margin=0.035):
    return (scores.get(expected, -1) >= 0.55
            and scores[expected] - max(v for k, v in scores.items() if k != expected) >= margin)


def black_arrival(game, move, scores, texture, baseline, labels, evidence=()):
    src, dst = index(move), index(move[2:])
    dark = (dst // 8 + dst % 8) % 2 == 1
    if (game["squares"][src][0] != "b" or game["squares"][dst] or len(move) != 4
            or labels[dst] or game["squares"][src] == "bK"):
        return False
    row = scores[dst]
    black = max((val for k, val in row.items() if k.startswith("b")), default=-1)
    white = max((val for k, val in row.items() if k.startswith("w")), default=-1)
    strong = (dark and len(evidence) == 64 and evidence[src] < 12 and evidence[dst] > 88
              and row.get(game["squares"][src], -1) >= 0.64 and texture[dst] >= 16)
    if black < (0.60 if dark else 0.56) or black < white + 0.045 or black < row[""] - (0.06 if strong else 0.025):
        return False
    if not dark and (black < row[""] + 0.06 or texture[dst] < 30):
        return False
    if texture[dst] < max(13, baseline[dst] * 1.65):
        return False
    return all(best(scores[index(other[2:])]) == ""
               for other in game["legal"] if other[:2] == move[:2] and other != move
               and not game["squares"][index(other[2:])])


def matches_colour(row, piece):
    strongest = max(row.values())
    opposite = max((v for k, v in row.items() if not k.startswith(piece[0])), default=-1)
    expected = row.get(piece, -1)
    return expected >= 0.62 and expected >= strongest - 0.05 and expected > opposite + 0.05


def lifted(game, scores, move, evidence):
    src, dst = index(move), index(move[2:])
    if len(move) != 4 or len(evidence) != 64 or game["squares"][dst]:
        return False
    row = scores[src]
    return (evidence[src] < 12 and evidence[dst] > 88
            and row[""] > 0.60 and row[""] >= max(row.values()) - 0.04
            and matches_colour(scores[dst], game["squares"][src]))


def contrast_capture(game, move, scores, evidence):
    src, dst = index(move), index(move[2:])
    changes = game.get("appearance", ())
    colours = game.get("contrastPieces", {})
    piece = game["squares"][src]
    victim = game["squares"][dst]
    if (len(move) != 4 or not victim or colours.get(dst) != piece[0] or len(evidence) != 64
            or len(changes) != 64 or evidence[src] >= 12 or changes[src] < 5
            or changes[dst] < 15 or sum(v >= 12 for v in changes) > 6):
        return False
    row = scores[dst]
    maximum = max(row.values())
    return (agrees(scores[src], "", 0.12) and row.get(piece, -1) >= maximum - 0.10
            and max((v for k, v in row.items() if k.startswith(piece[0])), default=-1) >= maximum - 0.08)


def contrast_pieces(image, texture):
    import numpy as np
    core = np.asarray(image.convert("L")).reshape(8, 50, 8, 50).transpose(0, 2, 1, 3)
    core = core.reshape(64, 50, 50)[:, 7:-7, 7:-7]
    light = (core > 155).mean(axis=(1, 2))
    dark = (core < 70).mean(axis=(1, 2))
    result = {}
    for i in range(64):
        if texture[i] < 58 or min(light[i], dark[i]) < 0.16:
            continue
        black_square = (i // 8 + i % 8) % 2 == 1
        if black_square and dark[i] >= 0.40:
            result[i] = "w"
        elif not black_square and light[i] >= 0.40:
            result[i] = "b"
    return result


def visible(game, move):
    hidden = game.get("obscured", ())
    return index(move) not in hidden and index(move[2:]) not in hidden


def verdict(game, scores, physical=None, evidence=()):
    supported = []
    for move in game.get("reviewMoves", game["options"]):
        if move not in game["legal"] or not visible(game, move):
            continue
        src, dst = index(move), index(move[2:])
        piece = game["squares"][src]
        arriving = piece if len(move) == 4 else piece[0] + move[4].upper()
        if lifted(game, scores, move, evidence) or agrees(scores[src], "") and (
            agrees(scores[dst], arriving)
            or contrast_capture(game, move, scores, evidence)
            or len(move) == 4 and matches_colour(scores[dst], piece)
            or physical and black_arrival(game, move, scores, *physical, evidence)
        ):
            supported.append(move)
    return supported[0] if len(supported) == 1 else None


class Votes:
    def __init__(self):
        self.key = None

    def update(self, game, scores, seq, physical=None, evidence=()):
        key = (game["revision"], game.get("proposal"))
        if self.key != key or seq - self.last > 2000:
            self.key, self.votes, self.conflicts = key, [], []
        elif seq <= self.last:
            return
        self.last = seq
        if not key[1]:
            return
        self.votes.append(verdict(game, scores, physical, evidence))
        self.votes = self.votes[-3:]
        moves = game.get("reviewMoves", game["options"])
        self.conflicts.append(any(
            not visible(game, move)
            or agrees(scores[index(move)], game["squares"][index(move)], 0.1)
            or agrees(scores[index(move[2:])], game["squares"][index(move[2:])], 0.1)
            for move in moves if move in game["legal"]
        ))
        self.conflicts = self.conflicts[-3:]
        if not game.get("reviewReady", True):
            return
        choice = self.votes[-1]
        answer = dict(type="reviewResult", revision=key[0], proposal=key[1], seq=seq)
        if len(self.votes) >= 2 and choice and choice == self.votes[-2]:
            return dict(answer, move=choice)
        if len(self.votes) >= 3 and not game.get("review"):
            return dict(answer, conflict=sum(self.conflicts) >= 3)


START = ([f"b{p}" for p in "RNBQKBNR"] + ["bP"] * 8 + [""] * 32
         + ["wP"] * 8 + [f"w{p}" for p in "RNBQKBNR"])


def supported_placement(game, scores, evidence, placement):
    move = placement.get("move", "")
    if (not placement.get("id") or len(move) != 4
            or any(move[i] not in "abcdefgh" or move[i+1] not in "12345678" for i in (0, 2))
            or not visible(game, move) or any(candidate[:4] == move for candidate in game["legal"])):
        return False
    src, dst = index(move), index(move[2:])
    piece = game["squares"][src]
    if (not piece or evidence[src] >= 20 or evidence[dst] <= 80
            or not agrees(scores[src], "", 0.075)):
        return False
    row = scores[dst]
    changes = game.get("appearance", ())
    victim = game["squares"][dst]
    if victim:
        if (victim[0] == piece[0] or len(changes) != 64 or changes[src] < 7 or changes[dst] < 15
                or evidence[src] >= 10 or evidence[dst] <= 90):
            return False
    if matches_colour(row, piece):
        return True
    if (len(changes) != 64 or max(changes[src], changes[dst]) < 12 or min(changes[src], changes[dst]) < 7
            or evidence[src] >= 10 or evidence[dst] <= 90):
        return False
    colour = max((v for k, v in row.items() if k.startswith(piece[0])), default=-1)
    other = max((v for k, v in row.items() if k and not k.startswith(piece[0])), default=-1)
    contrast = game.get("contrastPieces", {}).get(dst)
    return (colour >= 0.60 and colour > row[""] + 0.035
            and (colour > other + 0.025 or contrast == piece[0] and colour >= other - 0.08))


def verified_placement(game, scores, evidence):
    if len(evidence) != 64:
        return
    matches = [p for p in game.get("placements", ()) if supported_placement(game, scores, evidence, p)]
    if len(matches) == 1:
        return matches[0]


def recover(game, scores, texture, baseline, labels, evidence=()):
    if game.get("options") or game.get("proposal") or game.get("review"):
        return
    if all(best(row) == START[i] and row[START[i]] > 0.6 for i, row in enumerate(scores)):
        if not game.get("obscured") and not game.get("start") and (not game["ply"] or game["squares"] != START):
            return "start"
        return
    if game.get("outcome") or game.get("illegal"):
        return
    choices = []
    for move in game["legal"]:
        if not visible(game, move):
            continue
        src, dst = index(move), index(move[2:])
        piece = game["squares"][src]
        victim = game["squares"][dst]
        empty = agrees(scores[src], "", 0.075) or lifted(game, scores, move, evidence)
        if not empty and piece.startswith("b") and scores[src][""] >= 0.70:
            empty = agrees(scores[src], "", 0.025) and black_arrival(game, move, scores, texture, baseline, labels, evidence)
        if len(move) != 4 or not empty:
            continue
        if piece.endswith("K") and abs(src - dst) == 2:
            continue
        if piece.endswith("P") and move[0] != move[2] and not victim:
            continue
        row = scores[dst]
        if contrast_capture(game, move, scores, evidence) or matches_colour(row, piece) and row[piece] > 0.64:
            choices.append(move)
        elif black_arrival(game, move, scores, texture, baseline, labels, evidence):
            choices.append(move)
    if len(choices) == 1:
        return choices[0]
    if choices:
        return
    if game.get("alternatives"):
        correction = replacement(game, scores)
        if correction:
            return correction
    return verified_placement(game, scores, evidence)


def replacement(game, scores):
    old = game["recent"][-1]
    if not visible(game, old):
        return
    src, dst = index(old), index(old[2:])
    if not agrees(scores[src], "", 0.10) or not agrees(scores[dst], "", 0.10):
        return
    piece = game["squares"][dst]
    matches = [move for move in game["alternatives"] if move[:2] == old[:2] and visible(game, move)
               and agrees(scores[index(move[2:])], piece, 0.075)]
    if len(matches) == 1:
        return "replace/" + matches[0]


class Recovery:
    def __init__(self):
        self.last = 0
        self.key = None
        self.frames = []

    def update(self, game, choice, seq):
        if seq <= self.last:
            return
        key = (game["revision"], choice)
        if self.key != key or seq - self.last > 2000:
            self.frames = []
        self.key, self.last = key, seq
        if not choice:
            return
        self.frames.append(seq)
        if len(self.frames) >= (4 if choice == "start" else 3):
            answer = dict(type="reviewPosition", revision=game["revision"], seq=seq, frames=self.frames)
            self.frames = []
            if isinstance(choice, dict):
                return dict(answer, type="reviewWarning", placement=choice)
            if choice.startswith("replace/"):
                return dict(answer, replace=True, move=choice.split("/")[1])
            return dict(answer, start=True) if choice == "start" else dict(answer, move=choice)


def current(command, frame):
    game = frame.get("recognition") or {}
    return (command["revision"] == game.get("revision")
            and command.get("proposal") == game.get("proposal")
            and ("placement" not in command or command["placement"] in game.get("placements", ()))
            and game.get("reviewEnabled") and not frame.get("paused")
            and not frame.get("gridHeld") and 0 <= frame["seq"] - command["seq"] < 1200)


async def tracking(ws):
    async for message in ws:
        if message.type == aiohttp.WSMsgType.TEXT:
            state = message.json()
            if state.get("phase") == "live" and state["report"]["mode"] == "track":
                return state
    raise ConnectionError("Dashboard disconnected")


async def run(model, learn_current):
    while True:
        try:
            async with aiohttp.ClientSession(headers={"Origin": ORIGIN}, timeout=aiohttp.ClientTimeout(
                total=None, sock_connect=3
            )) as client, client.ws_connect(ORIGIN + "/live", origin=ORIGIN, heartbeat=5) as ws:
                state = await tracking(ws)
                learn, learn_current = learn_current, False
                await review_session(model, learn, client, ws, state)
        except (aiohttp.ClientError, ConnectionError, TimeoutError) as error:
            print("Dashboard unavailable", type(error).__name__, flush=True)
        await asyncio.sleep(0.35)


async def review_session(model, learn_current, client, ws, state):
    queue = asyncio.Queue(maxsize=1)
    votes = Votes()
    recovery = Recovery()
    sid = state["sid"]
    print("Tracking camera connected", flush=True)
    audit = None
    overlay = Overlay(model, sid)
    await overlay.open()

    async def send(command):
        if state.get("phase") != "live" or state.get("pending") or state.get("sid") != sid:
            return False
        try:
            async with client.post(ORIGIN + "/api/command", json=dict(command, sid=sid),
                                   timeout=aiohttp.ClientTimeout(total=1.2)) as response:
                return response.status == 200
        except (TimeoutError, aiohttp.ClientError):
            return False

    outgoing = asyncio.Queue(maxsize=1)
    latest = {}
    renew = 0
    last_request = -float("inf")

    async def submit():
        nonlocal renew, last_request
        sent = None
        sent_at = -float("inf")
        while True:
            command = await outgoing.get()
            if command["type"] == "reviewBoard":
                last_request = time.monotonic()
                renew = last_request + 1
                if await send(command):
                    renew = last_request + 14
                continue
            key = (command["revision"], command.get("proposal"), command.get("move"),
                   command.get("start"), command.get("placement"))
            retry = 0.4 if command.get("placement") else 1.2
            if key == sent and time.monotonic() - sent_at < retry:
                continue
            deadline = time.monotonic() + 0.8
            while outgoing.empty() and time.monotonic() < deadline and current(command, latest):
                if await send(command):
                    sent, sent_at = key, time.monotonic()
                    detail = command.get("placement", {}).get("move") or command.get("move")
                    print(command["type"], detail or ("start" if command.get("start") else "inconclusive"), flush=True)
                    break
                await asyncio.sleep(0.08)

    async def listen():
        nonlocal state, renew, latest
        while True:
            if state.get("phase") == "live":
                if state["sid"] != sid or state["report"]["mode"] != "track":
                    return
                position = (state["report"].get("latest") or {}).get("recognition") or {}
                ready = model.references or learn_current or position.get("start") and not position.get("ply")
                if ready and not state.get("pending") and time.monotonic() >= renew and outgoing.empty():
                    outgoing.put_nowait(dict(type="reviewBoard", enabled=True, audit=audit))
            elif state.get("phase") != "retry":
                return
            message = await asyncio.wait_for(ws.receive(), timeout=6)
            if message.type == aiohttp.WSMsgType.TEXT:
                state = message.json()
            elif message.type == aiohttp.WSMsgType.BINARY and state.get("phase") == "live":
                frame = json.loads(message.data.split(b"\n", 1)[0])
                latest = frame
                game = frame.get("recognition") or {}
                if game.get("reviewEnabled") is False and time.monotonic() - last_request >= 1.5:
                    renew = 0
                if frame.get("reviewCrop") and game:
                    if queue.full():
                        queue.get_nowait()
                    queue.put_nowait(frame)
            elif message.type != aiohttp.WSMsgType.BINARY:
                return

    async def infer(operation, *args):
        task = asyncio.create_task(asyncio.to_thread(operation, *args))
        try:
            return await asyncio.shield(task)
        except asyncio.CancelledError:
            await task
            raise

    async def process():
        nonlocal audit, votes, recovery
        calibration = None
        limit = len(model.references) + 3 if learn_current else 3
        previous = None
        printed = 0
        intervals = []
        while True:
            frame = await queue.get()
            game = dict(frame["recognition"], obscured=frame.get("obscured", []))
            if frame.get("reviewReason") == "reacquired":
                votes, recovery = Votes(), Recovery()
                print("board reacquired", frame["seq"], flush=True)
            if frame.get("paused") or frame.get("gridHeld"):
                continue
            from PIL import Image
            image = Image.open(io.BytesIO(base64.b64decode(frame["reviewCrop"])))
            if image.size != (400, 400):
                continue
            start = time.monotonic()
            if len(model.references) < limit and (learn_current or game["start"] and not game["ply"]):
                if calibration is None:
                    calibration = game["revision"]
                if (game["revision"] == calibration and not game.get("proposal")
                        and not game.get("illegal") and not game.get("placements") and not game.get("options")):
                    await infer(model.learn, image, game["squares"], game["obscured"])
                    print("reference", len(model.references), round((time.monotonic()-start)*1000), "ms")
                    continue
            if not model.references:
                continue
            explain = overlay.ready
            scores, capture = await infer(model.classify, image, explain)
            elapsed = round((time.monotonic() - start) * 1000)
            differences = {square(i): best(row) or "-" for i, row in enumerate(scores)
                           if i not in game["obscured"] and best(row) != game["squares"][i]}
            if previous != game["revision"] or start - printed > (1 if game.get("proposal") else 5):
                print(frame["seq"], round((time.monotonic()-start)*1000), "ms", game["recent"],
                      game["status"], game.get("options"), "disagreement", differences, flush=True)
                previous, printed = game["revision"], start
            if audit and frame["seq"] > audit:
                intervals.append(frame["seq"] - audit)
                if len(intervals) == 60:
                    ordered = sorted(intervals)
                    print("scan intervals ms", "median", ordered[30], "p95", ordered[56], "max", ordered[-1])
                    intervals.clear()
            audit = frame["seq"]
            physical = model.texture(image), model.textures[0], model.labels[:64]
            evidence = frame.get("evidence", ()) if frame.get("sampleAgeMs", 999) < 400 else ()
            game["appearance"] = frame.get("appearance", ())
            game["contrastPieces"] = contrast_pieces(image, physical[0])
            result = votes.update(game, scores, audit, physical, evidence)
            choice = recover(game, scores, *physical, evidence)
            position = recovery.update(game, choice, frame["seq"])
            if position or result:
                if outgoing.full():
                    outgoing.get_nowait()
                outgoing.put_nowait(position or result)
            if frame.get("fused"):
                print("fused", frame["baseSeq"], audit, elapsed, "ms",
                      {square(i): best(scores[i]) or "-" for i in frame["fused"]}, flush=True)
            overlay.schedule(frame, capture, elapsed)

    tasks = [asyncio.create_task(task()) for task in (listen, process, submit)]
    try:
        done, _ = await asyncio.wait(tasks, return_when=asyncio.FIRST_COMPLETED)
        for task in done:
            task.result()
    finally:
        for task in tasks:
            task.cancel()
        await asyncio.gather(*tasks, return_exceptions=True)
        await overlay.close()
        if (state.get("report") or {}).get("mode") == "track":
            await send(dict(type="reviewBoard", enabled=False))


if __name__ == "__main__":
    parser = argparse.ArgumentParser()
    parser.add_argument("--weights", type=Path, default=Path(".build/models/model.safetensors"))
    parser.add_argument("--reference", type=Path, action="append", default=[])
    parser.add_argument("--photo", type=Path)
    parser.add_argument("--learn-current", action="store_true")
    args = parser.parse_args()
    model = Vision(args.weights)
    for reference in args.reference:
        board, labels = still(reference)
        if args.photo:
            model.learn(board, labels)
        else:
            from PIL import Image
            preview = io.BytesIO()
            board.resize((400, 400)).save(preview, format="JPEG", quality=90)
            model.learn(Image.open(io.BytesIO(preview.getvalue())), labels)
            model.learn(board, labels)
    if args.photo:
        if not args.reference:
            parser.error("--photo needs a known --reference")
        values, _ = model.classify(still(args.photo)[0])
        print(json.dumps({square(i): row for i, row in enumerate(values)}))
    else:
        asyncio.run(run(model, args.learn_current))
