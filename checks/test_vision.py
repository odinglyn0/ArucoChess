import base64
import io
import secrets
import unittest
import zipfile

from cryptography.exceptions import InvalidTag
from cryptography.hazmat.primitives.ciphers.aead import AESGCM

from reviewer import Recovery, Votes, index, recover, verdict
from snapshot import Photo


class ReviewTests(unittest.TestCase):
    def setUp(self):
        self.game = dict(revision="1", proposal="a", options=["e4d5"], legal=["e4d5"], squares=[""] * 64)
        self.game["squares"][index("e4")] = "wP"
        self.scores = [{"": 0.99, "wP": 0.5} for _ in range(64)]
        self.scores[index("d5")] = {"": 0.3, "wP": 0.9, "bP": 0.65}

    def test_requires_consensus_for_same_revision(self):
        votes = Votes()
        self.assertIsNone(votes.update(self.game, self.scores, 1))
        self.game["revision"] = "2"
        self.assertIsNone(votes.update(self.game, self.scores, 2))
        self.assertIsNone(votes.update(self.game, self.scores, 2))
        self.assertEqual(votes.update(self.game, self.scores, 400)["move"], "e4d5")

    def test_conflicting_piece_or_small_margin(self):
        self.scores[index("d5")]["bP"] = 0.89
        self.assertIsNone(verdict(self.game, self.scores))
        self.scores[index("d5")]["bP"] = 0.99
        votes = Votes()
        for seq in range(4):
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
