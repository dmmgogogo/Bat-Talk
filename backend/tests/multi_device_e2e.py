"""多设备端到端测试，由 test_multi_device.sh 启动。"""
import asyncio
import base64
import hashlib
import hmac
import json
import os
import random
import re
import secrets
import struct
import sys
import time
import urllib.error
import urllib.parse
import urllib.request

from cryptography.hazmat.primitives.asymmetric.x25519 import X25519PrivateKey, X25519PublicKey
from cryptography.hazmat.primitives.serialization import Encoding, PublicFormat
from websockets.asyncio.client import connect
from websockets.exceptions import ConnectionClosed, InvalidStatus

BASE = os.environ["BASE_URL"]
WS = "ws" + BASE[len("http"):] + "/ws/connect"
QUIET = 0.8  # 判断「没有收到」时等多久

b64 = lambda b: base64.b64encode(b).decode()
u64 = lambda n: struct.pack(">Q", n)
lp = lambda s: struct.pack(">H", len(s.encode())) + s.encode()


def check(cond, what):
    if not cond:
        raise AssertionError(what)


def _request(method, path, token, body):
    req = urllib.request.Request(BASE + path, method=method, data=None if body is None else json.dumps(body).encode())
    req.add_header("Content-Type", "application/json")
    if token:
        req.add_header("Authorization", "Bearer " + token)
    try:
        with urllib.request.urlopen(req, timeout=15) as r:
            return json.load(r)
    except urllib.error.HTTPError as e:
        raise AssertionError(f"{method} {path.split('?')[0]}: HTTP {e.code}") from None


async def call(method, path, token=None, body=None, want=200, **query):
    if query:
        path += "?" + urllib.parse.urlencode(query)
    r = await asyncio.to_thread(_request, method, path, token, body)
    check(r["code"] == want, f"{method} {path.split('?')[0]}: code={r['code']}，应为 {want}，msg={r.get('msg')}")
    return r.get("data")


class Conn:
    """一条 WebSocket 连接，后台收消息"""

    def __init__(self, ws):
        self.ws, self.inbox, self.closed = ws, [], asyncio.Event()
        self.task = asyncio.create_task(self._read())

    async def _read(self):
        try:
            async for raw in self.ws:
                self.inbox.append(json.loads(raw))
        except ConnectionClosed:
            pass
        self.closed.set()

    def find(self, type_, **meta):
        for m in self.inbox:
            if m["type"] == type_ and all((m.get("metadata") or {}).get(k) == v for k, v in meta.items()):
                return m
        return None

    async def expect(self, type_, timeout=5, **meta):
        end = time.monotonic() + timeout
        while time.monotonic() < end:
            if m := self.find(type_, **meta):
                return m
            await asyncio.sleep(0.02)
        raise AssertionError(f"没有收到 {type_} {meta}，收到的是 {[m['type'] for m in self.inbox][-10:]}")

    async def wait_closed(self, what, timeout=5):
        try:
            await asyncio.wait_for(self.closed.wait(), timeout)
        except asyncio.TimeoutError:
            raise AssertionError(f"连接应被断开：{what}") from None

    async def send(self, type_, to, call_id, **extra):
        await self.ws.send(json.dumps({"type": type_, "to_user_id": to, "ciphertext": "x", "metadata": {"call_id": call_id, **extra}}))

    async def close(self):
        await self.ws.close()
        await self.task


async def dial(session, extra=""):
    try:
        ws = await connect(f"{WS}?token={session['token']}{extra}", open_timeout=10)
    except InvalidStatus as e:
        return e.response.status_code
    return Conn(ws)


async def online(session, extra=""):
    c = await dial(session, extra)
    check(isinstance(c, Conn), f"WebSocket 应能连上，HTTP {c}")
    await asyncio.sleep(0.05)
    return c


async def math_answer(phone, scene):
    d = await call("POST", "/auth/math-challenge", body={"phone_number": phone, "scene": scene})
    a, op, b = re.match(r"\s*(\d+)\s*([+\-×÷])\s*(\d+)", d["problem"]).groups()
    a, b = int(a), int(b)
    return {"phone_number": phone, "answer": {"+": a + b, "-": a - b, "×": a * b, "÷": a // b}[op], "math_token": d["math_token"]}


class Account:
    priv = None

    async def create(self, label):
        self.phone = "139%08d" % random.randrange(10**8)
        self.password = "Md-" + secrets.token_hex(8)
        body = await math_answer(self.phone, "register")
        body |= {"username": f"md_{label}_{secrets.token_hex(5)}", "password": self.password}
        self.legacy = await call("POST", "/auth/verify-sms", body=body)
        self.id = self.legacy["user_id"]
        check(self.legacy["device_id"] == "default-device" and self.legacy["auth_state"] == "full", "旧版注册应是正式的 default-device")
        return self

    async def device(self, device_id=None, type_="ios"):
        """新设备号的正式 token：用旧版 token 换（规格 9.1）。账号有公钥后换来的是待授权的，再走一次挑战"""
        s = await call("POST", "/auth/device-session", self.legacy["token"],
                       {"device_id": device_id or secrets.token_hex(16), "device_type": type_, "device_name": "测试机"})
        check(s["auth_state"] == ("pending" if self.priv else "full"), "换证后的授权状态不对")
        return await self.activate(s) if self.priv else s

    async def activate(self, session, good=True, want=200):
        ch = await call("POST", "/auth/activate/challenge", session["token"])
        server_pub, rnd = base64.b64decode(ch["server_pub"]), base64.b64decode(ch["nonce"])
        dh = self.priv.exchange(X25519PublicKey.from_public_bytes(server_pub))
        prk = hmac.digest(bytes(32), dh, "sha256")
        k = hmac.digest(prk, lp("BT-ACT-v1") + u64(self.id) + lp(session["device_id"]) + b"\x01", "sha256")
        proof = hmac.digest(k, lp(ch["challenge_id"]) + server_pub + rnd + lp(self.fp), "sha256")
        return await call("POST", "/auth/activate", session["token"], {"challenge_id": ch["challenge_id"], "proof": b64(proof if good else os.urandom(32))}, want)

    async def login(self, **extra):
        return await call("POST", "/auth/login", body=await math_answer(self.phone, "login") | {"password": self.password, **extra})

    async def upload_key(self, session, **extra):
        priv = X25519PrivateKey.generate()
        pub = priv.public_key().public_bytes(Encoding.Raw, PublicFormat.Raw)
        r = await call("POST", "/keys/identity", session["token"], {"registration_id": 1, "identity_key": b64(pub), **extra})
        self.priv, self.pub, self.fp = priv, pub, hashlib.sha256(pub).hexdigest()[:16]
        check(r["fingerprint"] == self.fp, "指纹不一致")
        return r


async def send_private(sender, to, text="hi"):
    return await call("POST", "/messages/send", sender["token"], {"recipient_user_id": to, "encrypted_content": b64(text.encode()), "message_type": 1})


async def send_group(sender, gid):
    return await call("POST", "/groups/messages/send", sender["token"], {"group_id": gid, "message_type": 1, "ciphertext": b64(b"g")})


async def nobody(conns, type_, what, **meta):
    await asyncio.sleep(QUIET)
    for i, c in enumerate(conns):
        check(c.find(type_, **meta) is None, f"{what}：第 {i + 1} 条连接不应收到 {type_}")


class Suite:
    async def messaging(self):
        """两个账号互发；同账号 8 台设备同时在线都收到；self_sync 到其他设备、发起设备收不到"""
        self.a, self.b = await Account().create("a"), await Account().create("b")
        # 首次登记公钥会作废其他设备的登录，所以先登记，再加其他设备
        self.da, self.db = [await self.a.device()], [await self.b.device()]
        await self.a.upload_key(self.da[0], expected_fingerprint="")
        await self.b.upload_key(self.db[0], expected_fingerprint="")
        self.da += [await self.a.device() for _ in range(7)]
        self.db += [await self.b.device()]
        self.ca = [await online(s) for s in self.da]
        self.cb = [await online(s) for s in self.db]
        devices = await call("GET", "/devices/list", self.da[0]["token"])
        check(len(devices) == 8 and all(d["is_online"] for d in devices), "8 台都应在线")
        check([d["is_current"] for d in devices].count(True) == 1, "应只有一台是本机")

        m = await send_private(self.db[0], self.a.id)
        self.conv, mid = m["conversation_id"], m["message_id"]
        for c in self.ca:
            await c.expect("message", message_id=mid)
        await self.cb[1].expect("self_sync", kind="private", conversation_id=self.conv, message_id=mid)
        await nobody(self.cb[:1], "self_sync", "发起设备", message_id=mid)

        mid = (await send_private(self.da[0], self.b.id))["message_id"]
        for c in self.cb:
            await c.expect("message", message_id=mid)
        for c in self.ca[1:]:
            await c.expect("self_sync", kind="private", message_id=mid)
        await nobody(self.ca[:1], "self_sync", "发起设备", message_id=mid)
        await nobody(self.ca, "message", "发送者自己的设备", message_id=mid)
        check(not any(c.closed.is_set() for c in self.ca), "8 台都应保持连接")

    async def group(self):
        """群聊、群密钥自包和拒收、群主不能降级"""
        owner, member = self.da[0], self.db[0]
        self.gid = (await call("POST", "/groups/create", owner["token"], {"group_name": "md"}))["group_id"]
        invite = {"group_id": self.gid, "user_ids": [self.b.id]}
        await call("POST", "/groups/invite", owner["token"], invite, want=2502)
        await call("POST", "/groups/join", member["token"], {"group_id": self.gid}, want=2502)
        await call("POST", "/friends/request", owner["token"], {"friend_id": self.b.id})
        await call("POST", "/friends/accept", member["token"], {"friend_id": self.a.id})
        await call("POST", "/groups/invite", owner["token"], invite)
        await asyncio.sleep(0.5)  # 入群通知在后台写入
        r = await call("POST", "/groups/distribute-key", owner["token"], {
            "group_id": self.gid, "key_version": 1,
            "keys": [{"user_id": self.a.id, "encrypted_key": "c2VsZg=="}, {"user_id": self.b.id, "encrypted_key": "Yg=="}]})
        check(sorted(r["saved"]) == sorted([self.a.id, self.b.id]), "群主自包和给成员的包裹都应保存")
        for c in self.ca[1:]:
            await c.expect("self_sync", kind="group_key", group_id=self.gid)
        await nobody(self.ca[:1], "self_sync", "发起设备", kind="group_key")
        await call("POST", "/groups/distribute-key", member["token"], want=2506,
                   body={"group_id": self.gid, "key_version": 1, "keys": [{"user_id": self.a.id, "encrypted_key": "ZmFrZQ=="}]})
        k = await call("GET", "/groups/fetch-key", self.da[1]["token"], group_id=self.gid)
        check(k["encrypted_key"] == "c2VsZg==" and k["distributor_user_id"] == self.a.id, "群主的包裹不应被成员改掉")
        await call("POST", "/groups/update-role", owner["token"], {"group_id": self.gid, "user_id": self.a.id, "role": "member"}, want=403)

        mid = (await send_group(owner, self.gid))["message_id"]
        for c in self.cb:
            await c.expect("group_message", message_id=mid)
        for c in self.ca[1:]:
            await c.expect("self_sync", kind="group", group_id=self.gid, message_id=mid)
        await nobody(self.ca[:1], "self_sync", "发起设备", kind="group", message_id=mid)
        await nobody(self.ca, "group_message", "发送者自己的设备", message_id=mid)

    async def _pull(self, path, session, cursor, **query):
        ids, pages, position = [], [], cursor
        while True:
            r = await call("GET", path, session["token"], after_message_id=position, limit=100, **query)
            page = [m.get("message_id") or m.get("id") for m in r["messages"]]
            check(page == sorted(page), "增量应按 id 升序")
            ids += page
            pages.append(len(page))
            nxt = r.get("next_after_id")
            if page:
                position = page[-1]
            if not r["has_more"]:
                return ids, pages, nxt

    async def catch_up(self):
        """离线期间私聊、群聊各 120 条，重新上线后补齐"""
        off = self.da[7]
        await self.ca[7].close()
        await asyncio.sleep(6)
        start = {}
        for name, path, q in (("private", "/messages/history", {"conversation_id": self.conv}), ("group", "/groups/messages/list", {"group_id": self.gid})):
            _, _, start[name] = await self._pull(path, off, 0, **q)
            check(start[name], f"{name}: 满 5 秒后应有游标")
        sent = {"private": [], "group": []}
        for i in range(120):
            sender, to = (self.da[0], self.b.id) if i % 2 else (self.db[0], self.a.id)
            sent["private"].append((await send_private(sender, to, str(i)))["message_id"])
            sent["group"].append((await send_group(sender, self.gid))["message_id"])
        await asyncio.sleep(1)
        self.ca[7] = await online(off)
        for name, path, q in (("private", "/messages/history", {"conversation_id": self.conv}), ("group", "/groups/messages/list", {"group_id": self.gid})):
            ids, pages, nxt = await self._pull(path, off, start[name], **q)
            check(ids == sent[name], f"{name}: 应正好补齐 120 条，实际 {len(ids)}")
            check(pages == [100, 20], f"{name}: 分页 {pages}")
            check(nxt is None or nxt < ids[-1], f"{name}: 5 秒内的行不能推进游标")
        await asyncio.sleep(5.5)
        for name, path, q in (("private", "/messages/history", {"conversation_id": self.conv}), ("group", "/groups/messages/list", {"group_id": self.gid})):
            ids, _, nxt = await self._pull(path, off, start[name], **q)
            check(ids == sent[name] and nxt == ids[-1], f"{name}: 满 5 秒后游标应到最后一条")
        self.sent = sent

    async def events(self):
        """删除、撤回、已读：离线设备按事件补齐，在线设备收到通知，发起设备收不到"""
        off = self.da[6]
        cursor = {}
        for name, s in (("a", off), ("b", self.db[1])):
            r = await call("GET", "/sync/events", s["token"])
            check(r["events"] == [] and isinstance(r["next_after_id"], int), "不带 after_id 应只返回初始游标")
            cursor[name] = r["next_after_id"]
        await self.ca[6].close()
        for c in self.ca + self.cb:
            c.inbox.clear()
        last = [(await send_private(self.db[0], self.a.id))["message_id"] for _ in range(3)][-1]
        glast = (await send_group(self.db[0], self.gid))["message_id"]
        a1, b1 = self.da[0]["token"], self.db[0]["token"]
        await call("POST", "/messages/conversation-read", a1, {"conversation_id": self.conv})
        await self.cb[0].expect("read", conversation_id=self.conv, max_read_id=last)
        by_a, by_b = self.sent["private"][1], self.sent["private"][0]
        await call("POST", "/messages/delete", a1, {"message_id": by_a})
        await call("POST", "/groups/messages/mark-all-read", a1, {"group_id": self.gid})
        await self.ca[1].expect("self_sync", kind="events")
        await nobody(self.ca[:1], "self_sync", "发起设备", kind="events")
        await call("POST", "/messages/delete", b1, {"message_id": by_b})
        await self.ca[0].expect("self_sync", kind="events")
        recalled = self.sent["group"][0]
        await call("POST", "/groups/messages/recall", b1, {"message_id": recalled})

        async def pull(s, after):
            r = await call("GET", "/sync/events", s["token"], after_id=after)
            check(r["min_available_id"] <= after + 1, "游标不应过期")
            return [(e["type"], e["payload"]) for e in r["events"]]

        deleted = [("message_deleted", {"conversation_id": self.conv, "message_id": m}) for m in (by_a, by_b)]
        recall = ("group_message_recalled", {"group_id": self.gid, "message_id": recalled})
        got = await pull(off, cursor["a"])
        want = [("conversation_read", {"conversation_id": self.conv, "up_to_message_id": last}), deleted[0],
                ("group_read", {"group_id": self.gid, "up_to_message_id": glast}), deleted[1], recall]
        check(got == want, f"甲的事件不对：{got}")
        got = await pull(self.db[1], cursor["b"])
        check(got == deleted + [recall], f"乙的事件不对：{got}")
        ids, _, _ = await self._pull("/messages/history", off, 0, conversation_id=self.conv)
        check(by_a not in ids and by_b not in ids, "删掉的消息不应再返回")
        self.ca[6] = await online(off)

    async def calls(self):
        """来电：全部设备响铃，一台接听其他停止，信令只在通话的两台之间"""
        await self.ca[5].close()
        self.ca[5] = await online(self.da[5], "&call=0")
        ringing = self.ca[:5] + self.ca[6:]
        for c in self.ca + self.cb:
            c.inbox.clear()
        cid = secrets.token_hex(8)
        await self.cb[0].send("call_offer", self.a.id, cid)
        for c in ringing:
            await c.expect("call_offer", call_id=cid)
        await ringing[1].send("call_ringing", self.b.id, cid)
        await self.cb[0].expect("call_ringing", call_id=cid)
        await ringing[2].send("call_busy", self.b.id, cid)
        await nobody(self.cb[:1], "call_busy", "一台自动回忙线时其他台继续响", call_id=cid)
        await ringing[1].send("call_answer", self.b.id, cid)
        await self.cb[0].expect("call_answer", call_id=cid)
        for i, c in enumerate(ringing):
            if i != 1:
                await c.expect("call_handled_elsewhere", call_id=cid, reason="answered")
        await self.cb[0].send("call_ice", self.a.id, cid)
        await ringing[1].expect("call_ice", call_id=cid)
        others = ringing[:1] + ringing[2:]
        await nobody(others, "call_ice", "没有接听的设备", call_id=cid)
        check(ringing[1].find("call_handled_elsewhere") is None, "接听的设备不应收到 call_handled_elsewhere")
        await self.cb[0].send("call_hangup", self.a.id, cid)
        await ringing[1].expect("call_hangup", call_id=cid)
        await nobody(others, "call_hangup", "没有接听的设备", call_id=cid)
        check(not [m for m in self.cb[1].inbox if m["type"].startswith("call_")], "主叫的其他设备不应收到信令")
        check(not [m for m in self.ca[5].inbox if m["type"].startswith("call_")], "call=0 的连接不应收到信令")

    async def remove_and_logout(self):
        """移除设备、登出：收到通知并断开，token 失效，其他设备不受影响；迟到的重复登出不踢新会话"""
        a1, target = self.da[0]["token"], self.da[2]
        await call("POST", "/devices/remove", a1, {"device_id": target["device_id"]})
        await self.ca[2].expect("device_removed")
        await self.ca[2].wait_closed("被移除的设备")
        await call("GET", "/devices/list", target["token"], want=2201)
        check(await dial(target) == 401, "被移除的设备不应能重连")

        out = self.da[3]
        body = {"refresh_token": out["refresh_token"]}
        await call("POST", "/auth/logout", out["token"], body)
        await self.ca[3].wait_closed("登出的设备")
        check(await dial(out) == 401, "登出后旧 token 不应能重连")
        await call("POST", "/auth/refresh-token", body=body, want=2201)
        self.da[3] = await self.a.device(out["device_id"])
        self.ca[3] = await online(self.da[3])
        await call("POST", "/auth/logout", out["token"], body)
        await asyncio.sleep(QUIET)
        alive = [c for i, c in enumerate(self.ca) if i != 2]
        check(not any(c.closed.is_set() for c in alive), "其他设备和重新登录的会话不应断开")
        listed = {d["device_id"] for d in await call("GET", "/devices/list", a1)}
        check(target["device_id"] not in listed and out["device_id"] in listed and len(listed) == 7, "设备列表不对")

    async def pairing(self):
        """扫码配对的服务端状态机、待授权白名单、挑战转正"""
        old, other = self.da[0]["token"], self.db[0]["token"]
        new = await self.a.login(device_id=secrets.token_hex(16), device_type="android", device_name="新\u0007手机")
        check(new["auth_state"] == "pending", "新设备登录应是待授权")
        n = new["token"]
        await call("GET", "/friends/list", n, want=2204)
        await call("GET", "/sync/events", n, want=2204)
        check(await dial(new) == 403, "待授权设备不应能连 WebSocket")

        async def step(method, suffix, token, body=None, want=200):
            return await call(method, f"/pairing/sessions/{pid}{suffix}", token, body, want)

        payload = {"eph_pub_o": b64(os.urandom(32)), "ciphertext": b64(os.urandom(500))}
        nonce, confirm = {"nonce": b64(os.urandom(16))}, {"confirm": b64(os.urandom(32))}

        pid = first = (await call("POST", "/pairing/sessions", n))["pairing_id"]
        pid = (await call("POST", "/pairing/sessions", n))["pairing_id"]
        await call("GET", f"/pairing/sessions/{first}", n, want=2307)  # 同一设备建新的会作废旧的
        check((await step("GET", "", n)) == {"status": "waiting"}, "waiting 时不应有密文")
        peer = await step("GET", "/peer", old)
        check(peer["status"] == "waiting" and peer["device_name"] == "新手机" and peer["device_type"] == "android", f"peer 不对：{peer}")
        await step("GET", "/peer", other, want=2307)
        await step("GET", "/peer", n, want=2204)
        await step("POST", "/payload", n, payload, want=2204)
        await step("POST", "/received", n, nonce, want=2308)
        await step("POST", "/payload", old, payload)
        await step("POST", "/payload", old, payload, want=2308)
        for _ in range(2):
            check((await step("GET", "", n)) == {"status": "delivered", **payload}, "密文不对")
        await step("POST", "/complete", n, confirm, want=2308)
        await step("POST", "/received", n, nonce)
        await step("POST", "/received", n, nonce, want=2308)
        check((await step("GET", "/peer", old))["nonce"] == nonce["nonce"], "nonce 不对")
        await step("POST", "/complete", n, confirm)
        check((await step("GET", "", n)) == {"status": "done"}, "完成后不应再有密文")
        check((await step("GET", "/peer", old))["confirm"] == confirm["confirm"], "confirm 不对")
        await step("POST", "/cancel", n, want=2308)
        pid = (await call("POST", "/pairing/sessions", n))["pairing_id"]
        await step("POST", "/cancel", n)
        await step("GET", "/peer", old, want=2307)

        await self.a.activate(new, good=False, want=2205)
        full = await self.a.activate(new)
        conn = await online(full)
        await call("POST", "/auth/logout", n, {"refresh_token": new["refresh_token"]})
        await call("GET", "/friends/list", n, want=2201)
        mid = (await send_private(self.da[0], self.b.id))["message_id"]
        await conn.expect("self_sync", kind="private", message_id=mid)
        check((await self.a.login(device_id=new["device_id"], device_type="android"))["auth_state"] == "full", "转正后再登录应直接是正式")
        await conn.close()

    async def keys(self):
        """公钥查询：只返回有关系的用户，不消耗 PreKey；公钥记录同步"""
        a1, b1 = self.da[0]["token"], self.db[0]["token"]
        stranger = await Account().create("c")
        ds = await stranger.device()
        await stranger.upload_key(ds, expected_fingerprint="")
        await call("POST", "/keys/prekeys", a1, {"device_id": "default-device", "prekeys": [{"prekey_id": i, "public_key": b64(os.urandom(32))} for i in range(1, 6)]})
        before = (await call("GET", "/keys/status", a1))["remaining_prekeys"]
        r = await call("POST", "/keys/identity/lookup", b1, {"user_ids": [self.a.id, stranger.id]})
        check(r["keys"] == [{"user_id": self.a.id, "identity_key": b64(self.a.pub), "fingerprint": self.a.fp}], f"公钥查询不对：{r}")
        check(before == 5 and (await call("GET", "/keys/status", a1))["remaining_prekeys"] == before, "不应消耗 PreKey")
        await call("POST", "/keys/identity/lookup", b1, {"user_ids": list(range(1, 102))}, want=400)

        put = lambda base, version, want=200: call("PUT", "/keys/record-sync", a1, {
            "base_version": base, "version": version, "identity_fp": self.a.fp, "blob": b64(b"blob%d" % version)}, want)
        await put(0, 1)
        await self.ca[1].expect("self_sync", kind="identity_record")
        await nobody(self.ca[:1], "self_sync", "发起设备", kind="identity_record")
        await put(0, 2, want=2306)
        await put(1, 2)
        r = await call("GET", "/keys/record-sync", self.da[1]["token"])
        check(r == {"version": 2, "identity_fp": self.a.fp, "blob": b64(b"blob2")}, "公钥记录不对")

    async def legacy(self):
        """旧版客户端：注册、登录、刷新、设备接口、离线队列、停用、登出；新版账号不进离线队列"""
        d = await Account().create("d")
        s = await d.login()
        check(s["device_id"] == "default-device" and s["auth_state"] == "full" and s["has_password"], "旧版登录应是正式的 default-device")
        c = await online(s)
        await call("POST", "/devices/register", s["token"], {"device_id": "x", "device_type": "ios", "device_name": "旧手机", "push_token": ""})
        await call("GET", "/auth/profile", s["token"])
        s["token"] = (await call("POST", "/auth/refresh-token", body={"refresh_token": s["refresh_token"]}))["token"]
        await call("GET", "/friends/list", s["token"])
        mid = (await send_private(self.db[0], d.id))["message_id"]
        await c.expect("message", message_id=mid)
        await c.close()
        await asyncio.sleep(0.3)
        # 私聊消息不进队列（客户端重连后自己拉），好友请求和删除通知进队列
        m = await send_private(self.db[0], d.id)
        await call("POST", "/messages/delete", self.db[0]["token"], {"message_id": mid})
        await call("POST", "/friends/request", self.db[0]["token"], {"friend_id": d.id})
        await asyncio.sleep(0.3)
        c = await online(s)
        await c.expect("message_deleted", message_id=mid)
        await c.expect("friend_request")
        r = await call("GET", "/messages/history", s["token"], conversation_id=m["conversation_id"])
        check([x["message_id"] for x in r["messages"]] == [m["message_id"]], "旧版拉历史应补到离线期间的消息，且不含已删除的")
        await call("POST", "/friends/accept", s["token"], {"friend_id": self.b.id})
        await self.cb[0].expect("friend_accepted")
        await c.close()
        await call("POST", "/devices/ios/deactivate", s["token"])
        await call("POST", "/auth/logout", s["token"], {"refresh_token": s["refresh_token"]})
        await call("GET", "/auth/profile", s["token"], want=2201)
        check(await dial(s) == 401, "登出后不应能连上")

        # 甲收过群消息和删除通知，但从没用旧版客户端连过，队列应是空的
        c = await online(self.a.legacy)
        await asyncio.sleep(QUIET)
        check(not [m for m in c.inbox if m["type"] not in ("online", "offline")], f"只用过新版的账号不应有离线队列：{[m['type'] for m in c.inbox]}")
        await c.close()

    async def reset_identity(self):
        """重置身份：全部设备断开，公钥记录和群密钥包裹清掉，本机直接正式，其他设备重新登录是待授权"""
        old_fp, old = self.a.fp, self.da[0]
        r = await self.a.upload_key(old, expected_fingerprint=old_fp, reset_identity=True, password=self.a.password)
        for i, c in enumerate(self.ca):
            await c.wait_closed(f"重置身份后第 {i + 1} 台")
        check(await dial(old) == 401 and await dial(self.da[1]) == 401, "旧 token 不应能重连")
        check((await call("GET", "/keys/record-sync", r["token"]))["version"] == 0, "公钥记录应已删除")
        check((await call("GET", "/groups/fetch-key", r["token"], group_id=self.gid))["has_key"] is False, "群密钥包裹应已删除")
        check((await call("GET", "/groups/fetch-key", self.db[0]["token"], group_id=self.gid))["has_key"], "别人的包裹不应受影响")
        conn = await online(r)
        relogin = lambda s: self.a.login(device_id=s["device_id"], device_type="ios")
        check((await relogin(self.da[1]))["auth_state"] == "pending", "其他设备重新登录应是待授权")
        check((await relogin(old))["auth_state"] == "full", "重置的这台重新登录应是正式")
        await conn.close()

    async def delete_account(self):
        """注销账号：全部连接断开，token 失效"""
        await call("DELETE", "/auth/account", self.db[0]["token"], {"confirmation": "DELETE"})
        for i, c in enumerate(self.cb):
            await c.wait_closed(f"注销后第 {i + 1} 台")
        await call("GET", "/friends/list", self.db[1]["token"], want=2201)
        check(await dial(self.db[1]) == 401, "注销后不应能重连")


async def main():
    s = Suite()
    steps = [s.messaging, s.group, s.catch_up, s.events, s.calls, s.remove_and_logout, s.pairing, s.keys, s.legacy,
             s.reset_identity, s.delete_account]
    for i, step in enumerate(steps, 1):
        started = time.monotonic()
        try:
            await step()
        except Exception as e:
            print(f"❌ [{i}/{len(steps)}] {step.__doc__}\n   {type(e).__name__}: {e}", file=sys.stderr)
            if not isinstance(e, AssertionError):
                raise
            sys.exit(1)
        print(f"✅ [{i}/{len(steps)}] {step.__doc__}（{time.monotonic() - started:.1f} 秒）", flush=True)
    print("多设备端到端测试全部通过")


asyncio.run(main())
