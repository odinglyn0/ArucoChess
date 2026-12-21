import base64
import json
import secrets
import unittest
from unittest.mock import Mock

from cryptography.hazmat.primitives.ciphers.aead import AESGCM
from relay import CloudError, Session, Trace, credentials


class SessionTests(unittest.TestCase):
    def test_memory_bound_trace(self):
        trace = Trace()
        trace.next_check = float("inf")
        trace.limit = 200
        for n in range(50):
            trace.append(f"camera → dashboard {n}")
        self.assertLessEqual(trace.used, 200)
        self.assertEqual(trace.latest("dashboard")["lines"][0], "camera → dashboard 49")
        self.assertEqual(trace.latest("dashboard 0")["lines"], [])

    def test_secret_cannot_be_anon(self):
        secret = "sb_secret_" + secrets.token_urlsafe(32)
        with self.assertRaises(CloudError):
            credentials(dict(project="a" * 20, anon=secret, private=secret))

    def test_frame_integrity_and_replay(self):
        send = Mock()
        session = Session(Mock(), send)
        session.state["phase"] = "live"
        data = json.dumps(dict(seq=5)).encode() + b"\nimage"
        nonce = secrets.token_bytes(12)
        raw = nonce + AESGCM(session.key).encrypt(nonce, data, None)

        def deliver(value):
            session.decode(
                dict(
                    topic=session.topic,
                    event="broadcast",
                    payload=dict(payload=dict(box=base64.b64encode(value))),
                )
            )

        deliver(raw[:-1] + bytes([raw[-1] ^ 1]))
        send.assert_not_called()
        deliver(raw)
        deliver(raw)
        send.assert_called_once_with(data)
