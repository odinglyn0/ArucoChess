import asyncio
import base64
import io
import secrets
import unittest
import zipfile
from types import SimpleNamespace
from unittest.mock import AsyncMock, patch

from aiohttp import web
from aiohttp.test_utils import TestServer

from cryptography.exceptions import InvalidTag
from cryptography.hazmat.primitives.ciphers.aead import AESGCM

import reviewer
from reviewer import Recovery, Votes, index, recover, verdict
from snapshot import Photo


class ConnectionTests(unittest.IsolatedAsyncioTestCase):
    async def test_reviewer_resumes_after_pairing_and_socket_loss(self):
        connections = asyncio.Queue()
        commands = asyncio.Queue()

        async def live(request):
            socket = web.WebSocketResponse()
            await socket.prepare(request)
            await connections.put(socket)
            async for _ in socket:
                break
            return socket

        async def command(request):
            body = await request.json()
            if body.get("enabled"):
                await commands.put(body["sid"])
            return web.json_response({})

        app = web.Application()
        app.router.add_get("/live", live)
        app.router.add_post("/api/command", command)
        async with TestServer(app) as server:
            origin = str(server.make_url("/")).rstrip("/")
            with patch.object(reviewer, "ORIGIN", origin), patch.object(reviewer, "Overlay", return_value=AsyncMock()):
                task = asyncio.create_task(reviewer.run(SimpleNamespace(references=[1]), False))
                try:
                    for sid in ("one", "two", "three"):
                        socket = await asyncio.wait_for(connections.get(), 3)
                        await socket.send_json(dict(phase="pair", sid=sid))
                        await socket.send_json(dict(phase="live", sid=sid, report=dict(mode="track")))
                        self.assertEqual(await asyncio.wait_for(commands.get(), 3), sid)
                        if sid == "one":
                            await socket.send_json(dict(phase="idle"))
                        elif sid == "two":
                            await socket.close()
                finally:
                    task.cancel()
                    await asyncio.gather(task, return_exceptions=True)


class ReviewTests(unittest.TestCase):
    def setUp(self):
        self.game = dict(revision="1", proposal="a", options=["e4d5"], legal=["e4d5"], squares=[""] * 64)
        self.game["squares"][index("e4")] = "wP"
        self.scores = [{"": 0.99, "wP": 0.5} for _ in range(64)]
        self.scores[index("d5")] = {"": 0.3, "wP": 0.9, "bP": 0.65}

    def test_drop_queued_verdict_after_move_or_loss_of_lock(self):
        command = dict(revision="1", proposal="a", seq=100)
        frame = dict(recognition=dict(self.game, reviewEnabled=True), seq=400)
        self.assertTrue(reviewer.current(command, frame))
        self.assertFalse(reviewer.current(command, dict(frame, paused="Hold steady")))
        self.assertFalse(reviewer.current(command, dict(frame, seq=1300)))
        self.assertFalse(reviewer.current(dict(command, revision="2"), frame))
        self.assertFalse(reviewer.current(dict(command, proposal="b"), frame))

    def test_wrong_turn_after_reacquisition_requires_a_real_displacement(self):
        placement = dict(id="one", move="e8a7")
        game = dict(self.game, options=[], proposal=None, placements=[placement], legal=[], turn="w")
        src, dst = index("e8"), index("a7")
        game["squares"][src] = "bK"
        evidence = [50] * 64
        evidence[src], evidence[dst] = 7, 92
        self.scores[src] = {"": 0.4, "bK": 0.93}
        self.assertIsNone(recover(game, self.scores, [], [], [], evidence))
        self.scores[src] = {"": 0.95, "bK": 0.6}
        self.assertIsNone(recover(game, self.scores, [], [], [], evidence))
        self.scores[dst] = {"": 0.72, "bK": 0.75}
        self.assertIsNone(recover(game, self.scores, [], [], [], evidence))
        self.scores[dst] = {"": 0.6, "bK": 0.85}
        self.assertIsNone(recover(game, self.scores, [], [], []))
        self.assertIsNone(recover(dict(game, obscured=[src]), self.scores, [], [], [], evidence))
        self.assertIsNone(recover(dict(game, obscured=[dst]), self.scores, [], [], [], evidence))
        self.assertEqual(recover(game, self.scores, [], [], [], evidence), placement)
        votes = Recovery()
        for seq, choice in [(1, placement), (2, placement), (3, None), (4, placement),
                            (5, dict(placement, id="old")), (6, placement), (6, placement), (7, placement)]:
            self.assertIsNone(votes.update(game, choice, seq))
        command = votes.update(game, placement, 8)
        self.assertEqual(command["type"], "reviewWarning")
        self.assertEqual(command["frames"], [6, 7, 8])
        self.assertNotIn("move", command)
        frame = dict(recognition=dict(game, reviewEnabled=True), seq=100)
        self.assertTrue(reviewer.current(command, frame))
        frame["recognition"]["placements"] = [dict(placement, id="new")]
        self.assertFalse(reviewer.current(command, frame))

    def test_glare_does_not_cancel_unique_arrival_with_uncertain_type(self):
        for move, piece, lookalike in [("h2f4", "wP", "wQ"), ("h7h5", "bP", "bN")]:
            src, dst = index(move), index(move[2:])
            placement = dict(id="one", move=move)
            glare = dict(id="two", move=move[:2]+"a7")
            game = dict(self.game, options=[], proposal=None, placements=[placement, glare], appearance=[0]*64)
            game["squares"][src] = piece
            evidence = [50]*64
            evidence[src], evidence[dst], evidence[index("a7")] = 3, 97, 93
            game["appearance"][src], game["appearance"][dst], game["appearance"][index("a7")] = 15, 18, 19
            self.scores[src] = {"": 0.88, piece: 0.60}
            self.scores[dst] = {"": 0.48, piece: 0.60, lookalike: 0.75}
            self.scores[index("a7")] = {"": 0.97, piece: 0.40}
            self.assertEqual(reviewer.verified_placement(game, self.scores, evidence), placement)
            self.scores[index("a7")] = self.scores[dst]
            self.assertIsNone(reviewer.verified_placement(game, self.scores, evidence))
            game["placements"] = [placement]
            self.scores[dst]["bB" if piece == "wP" else "wB"] = 0.88
            self.assertIsNone(reviewer.verified_placement(game, self.scores, evidence))

    def test_quieter_arrival_still_requires_a_visible_piece(self):
        for move, piece, lookalike, source, target in [
            ("a8a4", "bR", "bB", 14, 11), ("a3a2", "wP", "wB", 23, 7)
        ]:
            src, dst = index(move), index(move[2:])
            placement = dict(id="one", move=move)
            game = dict(self.game, placements=[placement], appearance=[0] * 64)
            game["squares"][src] = piece
            game["appearance"][src], game["appearance"][dst] = source, target
            evidence = [50] * 64
            evidence[src], evidence[dst] = 3, 97
            self.scores[src] = {"": 0.86, piece: 0.62}
            self.scores[dst] = {"": 0.55, lookalike: 0.72, piece: 0.58}
            self.assertEqual(reviewer.verified_placement(game, self.scores, evidence), placement)
            self.scores[dst][""] = 0.71
            self.assertIsNone(reviewer.verified_placement(game, self.scores, evidence))
            self.scores[dst][""] = 0.55
            evidence[dst] = 85
            self.assertIsNone(reviewer.verified_placement(game, self.scores, evidence))

    def test_wrong_turn_capture_requires_evidence_of_replacement(self):
        placement = dict(id="one", move="a6a5")
        game = dict(self.game, placements=[placement], appearance=[0] * 64)
        src, dst = index("a6"), index("a5")
        game["squares"][src], game["squares"][dst] = "bR", "wP"
        evidence = [50] * 64
        evidence[src], evidence[dst] = 3, 98
        self.scores[src] = {"": 0.82, "bR": 0.60}
        self.scores[dst] = {"": 0.56, "bR": 0.72, "wP": 0.65}
        self.assertIsNone(reviewer.verified_placement(game, self.scores, evidence))
        game["appearance"][src], game["appearance"][dst] = 9, 20
        self.assertEqual(reviewer.verified_placement(game, self.scores, evidence), placement)
        self.scores[dst]["wP"] = 0.9
        self.assertIsNone(reviewer.verified_placement(game, self.scores, evidence))
        self.scores[dst]["wP"] = 0.65
        game["legal"] = ["a6a5"]
        self.assertIsNone(reviewer.verified_placement(game, self.scores, evidence))

    def test_legal_recovery_precedes_a_warning(self):
        game = dict(self.game, proposal=None, options=[], placements=[dict(id="one", move="e4d5")])
        evidence = [1] * 64
        evidence[index("d5")] = 99
        self.assertIsNone(reviewer.verified_placement(game, self.scores, evidence))
        game["squares"][index("d5")] = "bP"
        self.assertEqual(recover(game, self.scores, [], [], [], evidence), "e4d5")

    def test_requires_consensus_for_same_revision(self):
        votes = Votes()
        self.assertIsNone(votes.update(self.game, self.scores, 1))
        self.game["revision"] = "2"
        self.assertIsNone(votes.update(self.game, self.scores, 2))
        self.assertIsNone(votes.update(self.game, self.scores, 2))
        self.assertEqual(votes.update(self.game, self.scores, 400)["move"], "e4d5")

    def test_inconclusive_after_three_frames_still_accepts_later_consensus(self):
        votes = Votes()
        self.scores[index("d5")]["bP"] = 0.89
        self.assertIsNone(votes.update(self.game, self.scores, 100))
        self.assertIsNone(votes.update(self.game, self.scores, 270))
        answer = votes.update(self.game, self.scores, 440)
        self.assertFalse(answer["conflict"])
        self.assertNotIn("move", answer)
        self.game["review"] = "inconclusive"
        self.scores[index("d5")]["bP"] = 0.3
        self.assertIsNone(votes.update(self.game, self.scores, 610))
        self.assertEqual(votes.update(self.game, self.scores, 780)["move"], "e4d5")

    def test_conflicting_piece_or_small_margin(self):
        self.scores[index("d5")]["bP"] = 0.89
        self.assertIsNone(verdict(self.game, self.scores))
        self.scores[index("d5")]["bP"] = 0.99
        votes = Votes()
        for seq in range(6):
            answer = votes.update(self.game, self.scores, seq)
        self.assertNotIn("move", answer)
        self.scores[index("d5")]["bP"] = 0.4
        self.game["legal"] = []
        self.assertIsNone(verdict(self.game, self.scores))

    def test_recovery_requires_three_fresh_observations(self):
        self.game.update(ply=2, options=[], proposal=None)
        self.game["squares"][index("d5")] = "bP"
        choice = recover(self.game, self.scores, [], [], [])
        self.assertEqual(choice, "e4d5")
        votes = Recovery()
        for seq in [100, 100, 300, 2400, 2600]:
            self.assertIsNone(votes.update(self.game, choice, seq))
        self.assertEqual(votes.update(self.game, choice, 2800)["move"], choice)
        self.game.update(illegal="Wrong turn")
        self.assertIsNone(recover(self.game, self.scores, [], [], []))

    def test_review_can_start_early_but_must_wait_for_confirmation(self):
        votes = Votes()
        self.game["reviewReady"] = False
        for seq in [100, 270]:
            self.assertIsNone(votes.update(self.game, self.scores, seq))
        self.game["reviewReady"] = True
        self.assertEqual(votes.update(self.game, self.scores, 440)["move"], "e4d5")

    def test_dark_knight_requires_changed_texture_and_unique_destination(self):
        self.game.update(ply=1, options=[], proposal=None, legal=["g8f6", "g8h6"])
        self.game["squares"][index("g8")] = "bN"
        self.scores[index("f6")] = {"bP": 0.646, "bN": 0.59, "": 0.625, "wP": 0.44}
        texture, baseline, labels = [7] * 64, [7] * 64, [""] * 64
        self.assertIsNone(recover(self.game, self.scores, texture, baseline, labels))
        texture[index("f6")] = 16
        self.assertEqual(recover(self.game, self.scores, texture, baseline, labels), "g8f6")
        self.scores[index("h6")] = self.scores[index("f6")]
        self.assertIsNone(recover(self.game, self.scores, texture, baseline, labels))

    def test_glare_is_local_to_move_endpoints(self):
        for name in ("e4", "d5", "a6"):
            self.game.update(obscured=[index(name)], options=["e4d5"], proposal="a")
            expected = "e4d5" if name == "a6" else None
            self.assertEqual(verdict(self.game, self.scores), expected)
            self.game.update(options=[], proposal=None, ply=2)
            self.game["squares"][index("d5")] = "bP"
            self.assertEqual(recover(self.game, self.scores, [], [], []), expected)

    def test_capture_with_disputed_piece_identity_requires_local_change(self):
        src, dst = index("f3"), index("g5")
        game = dict(squares=[""] * 64, legal=["f3g5"], options=["f3g5"], contrastPieces={dst: "w"},
                    appearance=[0] * 64)
        game["squares"][src], game["squares"][dst] = "wN", "bP"
        self.scores[dst] = {"": 0.53, "bP": 0.56, "wN": 0.50, "wP": 0.55}
        evidence = [3] * 64
        self.assertIsNone(verdict(game, self.scores, evidence=evidence))
        game["appearance"][src], game["appearance"][dst] = 7, 20
        self.assertEqual(verdict(game, self.scores, evidence=evidence), "f3g5")
        game["contrastPieces"][dst] = "b"
        self.assertIsNone(verdict(game, self.scores, evidence=evidence))

    def test_photo_reordering_and_integrity(self):
        photo = Photo("shot")
        photo.key = AESGCM(AESGCM.generate_key(256))

        def packet(i, data):
            nonce = secrets.token_bytes(12)
            box = nonce + photo.key.encrypt(nonce, data, f"shot/{i}/2".encode())
            return dict(index=i, count=2, box=base64.b64encode(box))

        jpeg = packet(1, b"\xff\xd8image")
        with self.assertRaises(InvalidTag):
            photo.add(dict(jpeg, index=0))
        photo.add(jpeg)
        photo.add(jpeg)
        photo.add(packet(0, b'{"id":"shot"}\n'))
        with zipfile.ZipFile(io.BytesIO(photo.archive())) as archive:
            self.assertEqual(archive.read("frame.jpg"), b"\xff\xd8image")
            self.assertEqual(archive.read("frame.json"), b'{"id":"shot"}')
