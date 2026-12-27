import base64
import hashlib
import secrets
import uuid

import pytest
from cryptography.hazmat.primitives.asymmetric.ed25519 import Ed25519PrivateKey
from fastapi.testclient import TestClient


@pytest.fixture
def relay(tmp_path, monkeypatch):
    monkeypatch.setenv("HUB_DATA", str(tmp_path))
    from server import main as s

    with TestClient(s.app) as c:
        yield c, s


def join(c, platform="Windows"):
    i = str(uuid.uuid4())
    key = Ed25519PrivateKey.generate()
    n = c.post("/api/v1/challenge", json={"id": i}).json()["nonce"]
    p = {
        "nonce": n,
        "platform": platform,
        "name": "测试",
        "pub": base64.b64encode(key.public_key().public_bytes_raw()).decode(),
        "sig": base64.b64encode(key.sign(f"hub:{i}:{n}".encode())).decode(),
    }
    t = c.post("/api/v1/login", json=p).json()["token"]
    assert c.post("/api/v1/login", json=p).status_code == 401
    return i, dict(Authorization="Bearer " + t)


def action(c, h, op, i="", **kw):
    res = c.post("/api/v1/action", headers=h, json=dict(op=op, id=i, **kw))
    assert res.is_success, res.text
    return res.json()


def test_sharing(relay, monkeypatch):
    from server import assistance
    c, s = relay
    a, x = join(c)
    b, y = join(c, "Android")
    _, z = join(c)
    actor = dict(target_uuid=b, ai_tool="codex", session_id="one")

    def send(h, op, status=200, **kw):
        data = {**actor, **kw, "op": op}
        r = c.post("/api/v1/assist", headers=h, json=data)
        assert r.status_code == status, r.text
        return r.json()

    send(x, "request", 403)
    action(c, x, "request", b)
    action(c, y, "accept", a)
    with c.websocket_connect("/ws", headers=x) as wx, c.websocket_connect("/ws", headers=y) as wy:
        assert wx.receive_text() == wy.receive_text() == "sync"
        pin = {"verification_code": "87654321"}
        cid = send(x, "request")["connection_id"]
        actor["connection_id"] = cid
        send(x, "allow", 403, files=True, **pin)
        grant = send(y, "allow", files=True, **pin)
        state = c.get("/api/v1/state", headers=x).text
        assert "pin_hash" not in state and pin["verification_code"] not in state
        send(x, "connect", 403, verification_code="12345678")
        send(x, "connect", 403, session_id="other", **pin)
        send(x, "connect", 403, ai_tool="dsh", **pin)
        send(x, "connect", 403, target_uuid=a, **pin)
        send(z, "connect", 404, **pin)
        assert send(x, "connect", **pin)["state"] == "connected"
        send(x, "list", 422, item="../")
        key = send(x, "status")["task_id"]
        send(y, "answer", task_id=key, result={"charging": True, "private": "omit"})
        assert send(x, "result", task_id=key)["result"] == {"charging": True}
        cid2 = send(x, "request")["connection_id"]
        assert cid2 != cid
        send(y, "allow", connection_id=cid2, files=False, verification_code="87654320")
        send(x, "connect", 403, connection_id=cid2, **pin)
        send(x, "connect", connection_id=cid2, verification_code="87654320")
        send(x, "list", 403, connection_id=cid2)
        send(x, "result", 404, connection_id=cid2, task_id=key)
        tid = send(x, "download", item=str(uuid.uuid4()))["task_id"]
        send(y, "answer", task_id=tid, result={"ready": True})
        upload = dict(room=s.pair(a,b), key="share-"+tid, connection=cid,
                      name="sample.apk", size=s.AUTO+1, sha256="0"*64)
        res = c.post("/api/v1/files", headers=y, json=upload).json()
        assert res["status"] == "pending_approval"
        send(x, "disconnect")
        assert s.db.get("upload", res["id"])["status"] == "cancelled"
        send(x, "status", 409)
        assert send(x, "connect", **pin)["expires"] == grant["expires"]
        send(x, "result", 404, task_id=key)
        send(y, "revoke")
        send(x, "connect", 404, **pin)
        monkeypatch.setattr(assistance, "now", lambda: grant["expires"] + 30)
        send(x, "status", 410, connection_id=cid2)


def test_friend_requests_via_group(relay):
    c, s = relay
    a, owner = join(c)
    b, left = join(c, "Android")
    d, right = join(c)
    outsider, other = join(c)
    for key, member in [(b, left), (d, right)]:
        action(c, owner, "request", key)
        action(c, member, "accept", a)
    g = action(c, owner, "group", users=[b, d], title="设备群")["room"]
    action(c, left, "join", g)

    def submit(h, op="request", i=d, **data):
        return c.post("/api/v1/action", headers=h, json=dict(op=op, id=i, **data))

    setting = "group_friend_requests"
    assert submit(left, via_group=g).status_code == 403  # invitation only
    action(c, right, "join", g)
    assert submit(left, setting, g, enabled=False).status_code == 403
    assert submit(owner, setting, g, enabled="true").status_code == 422
    assert submit(other, via_group=g).status_code == 403
    assert submit(left, i=outsider, via_group=g).status_code == 403
    assert submit(left, via_group=s.pair(a, b)).status_code == 403
    assert submit(left, i=b, via_group=g).status_code == 400
    action(c, owner, setting, g, enabled=False)
    assert submit(left, via_group=g).status_code == 403
    assert not s.db.get("room", g)["allow_friend_requests"]
    action(c, left, "request", d)
    action(c, right, "decline", b)
    action(c, owner, setting, g, enabled=True)
    action(c, left, "request", d, via_group=g, group_title="spoof")
    assert submit(right, i=b, via_group=g).status_code == 409
    assert submit(left, via_group=g).status_code == 409
    state = c.get("/api/v1/state", headers=right).json()
    pending = next(r for r in state["relations"] if r["state"] == "pending")
    assert pending["group_title"] == "设备群"
    assert not s.db.get("room", s.pair(b, d))
    action(c, right, "decline", b)
    old_group = s.db.get("room", g)
    del old_group["allow_friend_requests"]
    s.db.put("room", old_group)
    action(c, right, "request", b, via_group=g)
    action(c, owner, setting, g, enabled=False)
    action(c, left, "accept", d)
    assert "group_title" not in s.db.get("relation", s.pair(b, d))
    assert c.post("/api/v1/send", headers=left, json={
        "text": "hello", "key": "private", "room": s.pair(b, d)
    }).is_success
    action(c, left, "remove", d)
    action(c, owner, setting, g, enabled=True)
    action(c, right, "leave", g)
    assert submit(left, via_group=g).status_code == 403


def test_conversation(relay):
    c, s = relay
    a, x = join(c)
    b, y = join(c)
    d, z = join(c)
    room = s.pair(a, b)
    action(c, x, "request", b)
    action(c, y, "accept", a)
    with c.websocket_connect("/ws", headers=y) as ws:
        assert ws.receive_text() == "sync"
        p = {"text": "hello", "key": "one", "room": room}
        m = c.post("/api/v1/send", headers=x, json=p).json()
        assert ws.receive_text() == "sync"
        assert c.post("/api/v1/send", headers=x, json=p).json()["id"] == m["id"]
        assert c.post("/api/v1/send", headers=z, json=p).status_code == 403
        assert c.get("/api/v1/state", headers=z).json()["messages"] == []
        assert c.post("/api/v1/ack", headers=y, json={"ids": [m["id"]]}).is_success
        assert c.get("/api/v1/state", headers=x).json()["acks"][m["id"]] == [b]
    g = action(c, x, "group", users=[b], title="设备群")["room"]
    p.update(room=g, key="before")
    c.post("/api/v1/send", headers=x, json=p)
    action(c, y, "join", g)
    p.update(key="after")
    c.post("/api/v1/send", headers=x, json=p)
    assert len(c.get("/api/v1/state", headers=y).json()["messages"]) == 2
    action(c, x, "kick", g, user=b)
    assert len(c.get("/api/v1/state", headers=y).json()["messages"]) == 1


def test_forward_batch(relay, monkeypatch):
    c, s = relay
    a, x = join(c)
    b, y = join(c, "Android")
    d, z = join(c)
    for device, head in [(a, x), (d, z)]:
        action(c, y, "request", device)
        action(c, head, "accept", b)
    ab, bd = s.pair(a, b), s.pair(b, d)
    group = action(c, y, "group", users=[d], title="target")["room"]
    action(c, z, "join", group)
    text = c.post("/api/v1/send", headers=x, json=dict(text="hello", room=ab, key="msg")).json()
    raw = b"image-bytes"
    upload = dict(size=len(raw), name="Screenshot_1.jpg", key="img", room=ab,
                  sha256=hashlib.sha256(raw).hexdigest())
    k = c.post("/api/v1/files", headers=x, json=upload).json()["id"]
    assert c.post(f"/api/v1/chunk/{k}?offset=0", headers=x, content=raw).is_success
    original = c.post(f"/api/v1/files/{k}/finish", headers=x).json()
    def forward(h, rooms, ids, key="test"):
        return c.post("/api/v1/forward", headers=h, json=dict(rooms=rooms, messages=ids, key=key))
    ids = [k, text["id"]]
    assert forward(z, [bd], ids).status_code == 403
    assert forward(x, [ab, bd], ids).status_code == 403
    for _ in range(2):
        assert forward(y, [bd, group], ids).json() == {"sent": 4, "pending": []}
    rows = c.get("/api/v1/state", headers=z).json()["messages"]
    assert [m["text"] for m in rows] == ["hello", upload["name"]] * 2
    f = rows[1]["file"]
    assert f != k and rows[1]["expires"] == original["expires"]
    assert not (s.FILES / f).exists()
    assert c.get("/api/v1/download/" + f, headers=z).content == raw
    assert c.get("/api/v1/download/" + f, headers=x).status_code == 403
    assert c.get("/api/v1/download/" + k, headers=z).status_code == 403
    monkeypatch.setattr(s, "AUTO", 4)
    t = forward(z, [group], [f], "next").json()["pending"][0]
    assert c.get("/api/v1/download/" + t, headers=y).status_code == 410
    secret = secrets.token_hex(20)
    monkeypatch.setenv("HUB_ADMIN_HASH", s.ph.hash(secret))
    hd = {"X-Hub-Admin": "1"}
    ad = "/manage/api/"
    assert c.post(ad+"login", json={"user":"admin","password":secret}, headers=hd).is_success
    assert c.post(ad+"approvals/"+t, json={"approve": True}, headers=hd).json()["status"] == "complete"
    assert c.get("/api/v1/download/" + t, headers=y).content == raw
    assert s.db.get("upload", t)["expires"] == original["expires"]
    s.db.put("upload",dict(s.db.get("upload", k), expires=0))
    assert forward(y, [bd], ids, "expired").status_code == 410
    assert len(c.get("/api/v1/state",headers=z).json()["messages"]) == 5


def test_small_preview_and_forwarded_access(relay):
    import io
    from PIL import Image
    c, s = relay
    a, x = join(c)
    b, y = join(c)
    d, z = join(c)
    for device, head in [(a, x), (d, z)]:
        action(c, y, "request", device)
        action(c, head, "accept", b)
    stream = io.BytesIO()
    exif = Image.Exif()
    exif[274] = 6
    exif[270] = "private"
    Image.effect_noise((2400, 1600), 65).convert("RGB").save(stream, "JPEG", quality=95, exif=exif)
    raw = stream.getvalue()
    assert 500_000 < len(raw) < s.CHUNK

    def send(data, key):
        upload = dict(size=len(data), name="photo.jpg", key=key, room=s.pair(a,b),
                      sha256=hashlib.sha256(data).hexdigest())
        k = c.post("/api/v1/files", headers=x, json=upload).json()["id"]
        assert c.post(f"/api/v1/chunk/{k}?offset=0", headers=x, content=data).is_success
        assert c.post(f"/api/v1/files/{k}/finish", headers=x).is_success
        return k

    k = send(raw, "picture")
    url = "/api/v1/preview/" + k
    res = c.get(url, headers=y)
    assert res.status_code == 200, res.content[:100]
    assert len(res.content) <= 180_000
    assert res.headers["x-file-sha256"] == hashlib.sha256(res.content).hexdigest()
    with Image.open(io.BytesIO(res.content)) as preview:
        assert preview.format == "JPEG" and preview.width < preview.height <= 1280
        assert not preview.getexif()
    assert c.get(url, headers=z).status_code == 403
    assert c.get(url).status_code == 401
    assert c.get("/api/v1/download/"+k,headers=y).content == raw
    response = c.post("/api/v1/forward", headers=y,
                      json=dict(messages=[k], rooms=[s.pair(b,d)], key="new"))
    assert response.is_success
    f = c.get("/api/v1/state", headers=z).json()["messages"][-1]["file"]
    assert c.get("/api/v1/preview/"+f, headers=z).content == res.content
    assert c.get("/api/v1/preview/"+f, headers=x).status_code == 403
    assert len(s.app.state.previews) == 1
    s.db.put("upload",dict(s.db.get("upload", k), expires=0))
    assert c.get(url,headers=y).status_code == 410
    assert c.get("/api/v1/preview/"+send(b"bad", "invalid"),headers=x).status_code == 415


def test_files(relay, monkeypatch):
    c, s = relay
    a, x = join(c)
    b, y = join(c)
    d, z = join(c)
    action(c, x, "request", b)
    action(c, y, "accept", a)
    raw = b"abcdef"

    def create(size, key=None):
        return c.post(
            "/api/v1/files",
            headers=x,
            json=dict(
                size=size,
                room=s.pair(a, b),
                key=key or s.new(),
                name="doc.pdf",
                sha256=hashlib.sha256(raw).hexdigest(),
            ),
        )

    assert create(s.AUTO).json()["status"] == "uploading"
    assert create(s.AUTO + 1).json()["status"] == "pending_approval"
    assert create(s.MAX).json()["status"] == "pending_approval"
    assert create(s.MAX + 1).status_code == 413
    monkeypatch.setattr(s, "AUTO", 4)
    k = create(6, "small").json()["id"]
    url = "/api/v1/chunk/" + k + "?offset="
    assert c.post(url + "0", headers=x, content=raw).status_code == 409
    ad = "/manage/api/"
    assert c.get(ad + "overview", headers=x).status_code == 401
    secret = secrets.token_hex(20)
    monkeypatch.setenv("HUB_ADMIN_HASH", s.ph.hash(secret))
    hd = {"X-Hub-Admin": "1"}
    assert c.post(
        ad + "login", json={"user": "admin", "password": secret}, headers=hd
    ).is_success
    assert c.post(ad + "approvals/" + k, json={"approve": True}, headers=hd).is_success
    assert create(6).json()["status"] == "pending_approval"
    assert c.post(url + "0", headers=x, content=raw[:2]).json()["offset"] == 2
    assert create(6, "small").json()["offset"] == 2
    assert c.post(url + "2", headers=x, content=raw[2:]).is_success
    assert c.post("/api/v1/files/" + k + "/finish", headers=x, json={}).is_success
    assert c.get("/api/v1/download/" + k, headers=y).content == raw
    assert c.get("/api/v1/download/" + k, headers=z).status_code == 403
    assert (
        c.get("/api/v1/download/" + k, headers={**y, "Range": "bytes=2-"}).content
        == raw[2:]
    )
    old = s.now()
    monkeypatch.setattr(s, "now", lambda: old + s.TTL)
    assert c.get("/api/v1/download/" + k, headers=y).status_code == 401
    s.cleanup()
    assert not (s.FILES / k).exists()


def test_site_and_logging(relay, monkeypatch):
    c, s = relay
    assert c.get("/").status_code == 200
    for route in ("/admin", "/admin/", "/admin/login", "/admin.html", "/admin.js",
                  "/admin.css", "/api/v1/admin/overview"):
        assert c.get(route, follow_redirects=False).status_code == 404
    assert c.post("/api/v1/admin/login", json={}).status_code == 404
    for route in ("/", "/index.html", "/site.js", "/style.css"):
        public = c.get(route)
        assert public.status_code == 200
        assert "/manage" not in public.text and "/admin" not in public.text
    for route in ("/manage", "/manage/login", "/manage/panel.js", "/manage/panel.css"):
        page = c.get(route)
        assert page.status_code == 200
        assert page.headers["Cache-Control"] == "no-store"
        assert "noindex" in page.headers["X-Robots-Tag"]
    assert c.get("/manage/api/overview").status_code == 401
    a, h = join(c)
    stamp = s.now() - 400
    event = dict(
        event="transfer", at=stamp, result="ok", ms=360, body="should-not-appear"
    )
    p = {"events": [event] * 20}
    for _ in range(2):
        assert c.post("/api/v1/logs/batches", json=p, headers=h).is_success
    entries = [x for x in s.db.values("logs") if x["event"] == "transfer"]
    assert len(entries) == 1 and entries[0]["count"] == 20
    assert "should-not-appear" not in str(entries)
    assert entries[0]["total_ms"] == 7200
    monkeypatch.setattr(s, "now", lambda: stamp + s.TTL)
    s.cleanup()
    assert not any(e["event"] == "transfer" for e in s.db.values("logs"))
