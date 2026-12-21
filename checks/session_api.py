import asyncio
import hashlib
import json
import secrets
import sys
import uuid

import aiohttp


def sha(value):
    return hashlib.sha256(value.encode()).hexdigest()


async def realtime(client, env, sid):
    url = env["API_URL"].replace("http://", "ws://") + "/realtime/v1/websocket"
    params = dict(apikey=env["ANON_KEY"], vsn="1.0.0")
    topic = "realtime:chess-" + sid
    async with (
        client.ws_connect(url, params=params) as phone,
        client.ws_connect(url, params=params) as host,
    ):
        for index, ws in enumerate([host, phone]):
            config = {
                "broadcast": {"ack": bool(index), "self": False},
                "presence": {"enabled": False},
                "private": False,
                "postgres_changes": [],
            }
            await ws.send_json(
                dict(
                    topic=topic,
                    event="phx_join",
                    payload=dict(config=config),
                    ref="join",
                )
            )
            response = await ws.receive_json(timeout=8)
            assert response["payload"]["status"] == "ok", response
        payload = dict(type="broadcast", event="frame", payload=dict(box="camera"))
        await phone.send_json(
            dict(topic=topic, event="broadcast", payload=payload, ref="42")
        )
        ack = await phone.receive_json(timeout=8)
        assert ack["ref"] == "42" and ack["payload"]["status"] == "ok", ack
        frame = await host.receive_json(timeout=8)
        assert frame["payload"]["payload"]["box"] == "camera", frame


async def verify(env):
    origin = env["API_URL"]
    sid = str(uuid.uuid4())
    invite, verifier, token = [secrets.token_urlsafe(32) for _ in range(3)]
    async with aiohttp.ClientSession() as client:
        for attempt in range(6):
            try:
                await realtime(client, env, sid)
                break
            except aiohttp.WSServerHandshakeError as error:
                if error.status not in (502, 503, 504) or attempt == 5:
                    raise
                await asyncio.sleep(2)

        async def call(method, route, data=None, admin=False, denied=False):
            key = env["SERVICE_ROLE_KEY" if admin else "ANON_KEY"]
            headers = {
                "apikey": key,
                "Authorization": "Bearer " + key,
                "Prefer": "return=representation",
            }
            async with client.request(
                method, origin + "/rest/v1/" + route, json=data, headers=headers
            ) as res:
                if denied:
                    assert res.status in (401, 403), res.status
                    return
                assert res.status in (200, 201), (route, res.status, await res.text())
                return await res.json()

        async def rpc(name, **fields):
            return await call("POST", "rpc/chess_" + name, dict(sid=sid, **fields))

        route = f"chess_sessions?id=eq.{sid}&expires_at=gt.now"
        await call(
            "POST", "chess_sessions", dict(id=sid, invite_hash=sha(invite)), admin=True
        )
        await call("GET", route, denied=True)
        assert not await rpc("claim", invite="wrong", proof=sha(verifier))
        code = await rpc("claim", invite=invite, proof=sha(verifier))
        assert code and not await rpc("claim", invite=invite, proof=sha(verifier))
        assert not await rpc("redeem", code=code, verifier="wrong", device=sha(token))
        assert await rpc("redeem", code=code, verifier=verifier, device=sha(token))
        assert not await rpc("redeem", code=code, verifier=verifier, device=sha(token))
        assert not await rpc("pulse", token="wrong", ack=0, observation={})
        command = dict(type="mode", mode="register")
        update = dict(command=command, revision=1)
        assert await call(
            "PATCH", route + "&revision=eq.0&applied=eq.0", update, admin=True
        )
        assert not await call(
            "PATCH", route + "&revision=eq.0&applied=eq.0", update, admin=True
        )
        assert await rpc("pulse", token=token, ack=0, observation={}) == dict(
            revision=1, command=command
        )
        assert await rpc("pulse", token=token, ack=1, observation=dict(seen=4)) == dict(
            revision=1, command=None
        )
        assert (await call("GET", route, admin=True))[0]["report"] == dict(seen=4)
        assert not await rpc("end", token="wrong")
        assert await rpc("end", token=token)
        assert not await call("GET", route, admin=True)
        await call(
            "POST",
            "chess_sessions",
            dict(id=sid, device_hash=sha(token), expires_at="2000-01-01T00:00:00Z"),
            admin=True,
        )
        assert not await rpc("pulse", token=token, ack=0, observation={})
        assert not await call("GET", route, admin=True)


asyncio.run(verify(json.load(sys.stdin)))
