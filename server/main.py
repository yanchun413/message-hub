"""Message Hub private relay. Run one worker so each mutation is serialized."""

import asyncio
import base64
import hashlib
import os
import re
import secrets
import shutil
import subprocess
import sys
import time
import uuid
from contextlib import asynccontextmanager
from pathlib import Path

from argon2 import PasswordHasher
from argon2.exceptions import VerificationError
from cryptography.hazmat.primitives.asymmetric.ed25519 import Ed25519PublicKey
from fastapi import (
    Depends,
    FastAPI,
    HTTPException,
    Request,
    WebSocket,
    WebSocketDisconnect,
)
from fastapi.responses import FileResponse, Response

from .store import FILES, RELEASES, ROOT, TTL, db, new, now
from . import releases as archive
from .assistance import PhoneLinks
from .preview_cache import PreviewCache, MAX_BYTES

WEB = Path(__file__).resolve().parent.parent / "web"
ADMIN = "/manage"
ADMIN_API = ADMIN + "/api"
AUTO = 500_000_000
MAX = 10_000_000_000
CHUNK = 4 * 1024 * 1024
sessions = {}
admins = {}
nonces = {}
limits = {}
revision = {}
active = {}
ph = PasswordHasher()


def require(ok, msg="无权访问", code=403):
    if not ok:
        raise HTTPException(code, msg)


def valid_text(value, n):
    require(
        isinstance(value, str) and 0 < len(value.strip()) <= n, "请检查输入内容", 422
    )
    return value.strip()


def get(k, i):
    value = db.get(k, i)
    require(value, "记录不存在", 404)
    return value


def notify(ids):
    for i in ids:
        revision[i] = new()


def limit(key, n, seconds=60):
    a, t = limits.get(key, (0, 0))
    if t <= now():
        a, t = 0, now() + seconds
    limits[key] = (a + 1, t)
    require(a < n, "请求太频繁，请稍后再试", 429)


def log(
    event,
    result="ok",
    ref="",
    elapsed=0,
    detail="",
    level="INFO",
    source="server",
    timestamp=None,
):
    t = timestamp or now()
    k = new() if ref else f"{source}:{event}:{result}:{detail}:{t // 300}"
    entry = db.get("logs", k) or dict(
        id=k,
        at=t,
        event=event,
        result=result,
        level=level,
        source=source,
        ref=ref,
        detail=detail,
        count=0,
        total_ms=0,
        max_ms=0,
        bins=[0] * 8,
    )
    entry["count"] += 1
    entry["total_ms"] += elapsed
    entry["max_ms"] = max(entry["max_ms"], elapsed)
    entry["bins"][sum(elapsed > x for x in [0, 50, 100, 250, 500, 1000, 3000])] += 1
    db.put("logs", entry)


def past(item):
    return item["expires"] <= now()


def cleanup():
    with db.tx():
        links.prune()
        for k in ["upload", "logs", "remote", "batch"]:
            for o in db.values(k):
                if k in ("logs", "batch"):
                    if o["at"] <= now() - TTL:
                        db.delete(k, o["id"])
                elif k == "remote":
                    if past(o):
                        db.delete(k, o["id"])
                elif past(o):
                    try:
                        (FILES / o["id"]).unlink(missing_ok=True)
                    except OSError:
                        log("cleanup", "failed", level="ERROR")
                        continue
                    db.delete(k, o["id"])
                    log("cleanup", "ok")
        # Limit retained detail even during a prolonged failure storm.
        extra = db.execute(
            "SELECT id FROM hub WHERE kind='logs' ORDER BY updated DESC LIMIT 50000 OFFSET 24000"
        ).fetchall()
        for (i,) in extra:
            db.delete("logs", i)
        for cache in (nonces, sessions, admins, limits):
            for k, v in list(cache.items()):
                if v[1] <= now():
                    cache.pop(k, None)


async def janitor():
    while True:
        try:
            cleanup()
            app.state.previews.prune()
        except Exception:
            print("Cleanup failed. Check database and storage.", flush=True)
        await asyncio.sleep(120)


@asynccontextmanager
async def life(app):
    app.state.preview_lock = asyncio.Lock()
    app.state.previews = PreviewCache(ROOT / "previews", now)
    task = asyncio.create_task(janitor())
    yield
    task.cancel()


app = FastAPI(docs_url=None, redoc_url=None, openapi_url=None, lifespan=life)


@app.middleware("http")
async def guard(req, call):
    length = req.headers.get("content-length", "0")
    if not length.isdigit() or int(length) > (
        CHUNK if "/chunk/" in req.url.path else 128 * 1024
    ):
        return Response(status_code=413)
    if req.method == "POST" and "content-length" not in req.headers:
        return Response(status_code=411)
    started = time.monotonic()
    res = await call(req)
    route = req.scope.get("route")
    template = getattr(route, "path", "")
    # Never log arbitrary URL fragments, names, request bodies or credentials.
    if template in {
        "/api/v1/action",
        "/api/v1/send",
        "/api/v1/files",
        "/api/v1/files/{k}/finish",
        "/api/v1/ack",
    }:
        bucket = (
            "ok"
            if res.status_code < 400
            else "rejected"
            if res.status_code < 500
            else "failed"
        )
        log(
            "request",
            bucket,
            elapsed=round((time.monotonic() - started) * 1000),
            detail=template.split("/")[-1],
            level="ERROR" if bucket == "failed" else "INFO",
        )
    res.headers["X-Content-Type-Options"] = "nosniff"
    res.headers["Referrer-Policy"] = "no-referrer"
    res.headers["Content-Security-Policy"] = (
        "default-src 'self'; img-src 'self' data:; frame-ancestors 'none'; base-uri 'none'; form-action 'self'"
    )
    if req.url.path == ADMIN or req.url.path.startswith(ADMIN + "/"):
        res.headers["X-Robots-Tag"] = "noindex, nofollow"
        res.headers["Cache-Control"] = "no-store"
    elif req.url.path.startswith("/api/"):
        res.headers["Cache-Control"] = "no-store"
    return res


def bearer(h):
    s = sessions.get(h.get("authorization", "").removeprefix("Bearer "))
    require(s and s[1] > now(), "登录已过期", 401)
    return s[0]


async def auth(req: Request):
    return bearer(req.headers)


def public(d):
    return dict(
        id=d["id"],
        name=d["name"],
        platform=d["platform"],
        online=active.get(d["id"], 0) > 0,
    )


def peer(req):
    return req.client.host if req.client else "unknown"


@app.post("/api/v1/challenge")
async def challenge(req: Request, p: dict):
    limit(("challenge", peer(req)), 100)
    try:
        i = str(uuid.UUID(p["id"]))
    except Exception:
        raise HTTPException(422, "设备 ID 无效")
    n = new()
    nonces[n] = (i, now() + 60)
    return {"nonce": n}


@app.post("/api/v1/login")
async def login(p: dict):
    n = p.get("nonce", "")
    v = nonces.pop(n, None)
    require(v and v[1] > now(), "挑战已失效", 401)
    i = v[0]
    with db.tx():
        d = db.get("device", i)
        try:
            key = d["pub"] if d else p["pub"]
            Ed25519PublicKey.from_public_bytes(
                base64.b64decode(key, validate=True)
            ).verify(base64.b64decode(p["sig"], validate=True), f"hub:{i}:{n}".encode())
        except Exception:
            raise HTTPException(401, "签名无效")
        if not d:
            require(p.get("platform") in ("Windows", "Android"), "设备类型无效", 422)
            d = db.put(
                "device",
                dict(
                    id=i,
                    name=valid_text(p.get("name"), 60),
                    pub=key,
                    platform=p["platform"],
                    created=now(),
                ),
            )
            log("register")
    token = secrets.token_urlsafe(32)
    sessions[token] = (i, now() + 43200)
    return {"token": token, "me": public(d)}


links = PhoneLinks(active, notify, limit, log)


@app.post("/api/v1/assist")
async def phone_assist(p: dict, u=Depends(auth)):
    with db.tx():
        return links.handle(u, p)


@app.websocket("/ws")
async def ws(sock: WebSocket):
    try:
        u = bearer(sock.headers)
    except HTTPException:
        await sock.close(code=4401)
        return
    await sock.accept()
    active[u] = active.get(u, 0) + 1
    notify(friends(u))
    last = ""
    try:
        while True:
            if revision.get(u, "start") != last:
                last = revision.get(u, "start")
                await sock.send_text("sync")
            try:
                await asyncio.wait_for(sock.receive_text(), timeout=0.25)
            except asyncio.TimeoutError:
                pass
            bearer(sock.headers)
    except (WebSocketDisconnect, RuntimeError, HTTPException, OSError):
        pass
    finally:
        active[u] -= 1
        if not active[u]:
            with db.tx():
                links.lost(u)
        notify(friends(u))


def pair(a, b):
    return ".".join(sorted([a, b]))


def friends(u):
    return [
        i
        for r in db.values("relation")
        if u in r["users"] and r["state"] == "friend"
        for i in r["users"]
        if i != u
    ]


def allowed(u, r):
    require(u in r["members"], "不在当前会话中")
    if not r["group"]:
        require(get("relation", r["id"])["state"] == "friend", "请先添加好友")


def visible(u, m, r):
    return u in m["audience"] and u in r["members"] and m["seq"] >= r["members"][u]


def available_rooms(u):
    return [r for r in db.values("room") if u in r["members"]]


@app.get("/api/v1/state")
async def state(after: int = 0, u=Depends(auth)):
    with db.tx():
        rooms = available_rooms(u)
        ids = {u}
        rel = [r for r in db.values("relation") if u in r["users"]]
        for r in rel:
            ids.update(r["users"])
        for r in rooms:
            ids.update(r["members"])
        for r in db.values("room"):
            if u in r["invites"]:
                rooms.append(r)
        joined = {r["id"]: r for r in rooms if u in r["members"]}
        msgs = []
        for row in db.execute(
            "SELECT body FROM hub WHERE kind='message' AND updated>? ORDER BY updated",
            after,
        ):
            import json

            m = json.loads(row[0])
            if m["room"] in joined and visible(u, m, joined[m["room"]]):
                ids.add(m["sender"])
                msgs.append(m)
                if len(msgs) >= 3000:
                    break
        # Pending acknowledgements also change on already synced outgoing messages.
        ack = {
            m["id"]: m["acks"]
            for m in db.values("message", 3000)
            if m["sender"] == u and m["room"] in joined
        }
        invites = [
            {"id": r["id"], "title": r["title"]} for r in rooms if u in r["invites"]
        ]
        uploads = [
            a
            for a in db.values("upload")
            if a["owner"] == u and a["status"] != "complete"
        ]
        return dict(
            me=public(get("device", u)),
            connections=links.visible(u),
            devices={i: public(get("device", i)) for i in ids},
            relations=rel,
            rooms=list(joined.values()),
            invites=invites,
            messages=msgs,
            acks=ack,
            uploads=uploads,
        )


@app.get("/api/v1/find/{i}")
async def find(i: str, u=Depends(auth)):
    limit(("find", u), 30)
    return public(get("device", i))


@app.post("/api/v1/action")
async def action(p: dict, u=Depends(auth)):
    op = p.get("op")
    i = p.get("id", "")
    with db.tx():
        if op == "rename":
            d = get("device", u)
            d["name"] = valid_text(p.get("name"), 60)
            db.put("device", d)
            notify(
                {u, *friends(u), *(i for r in available_rooms(u) for i in r["members"])}
            )
        elif op in ("request", "accept", "decline", "remove"):
            require(u != i, "不能添加自己", 400)
            get("device", i)
            k = pair(u, i)
            rel = db.get("relation", k)
            if op == "request":
                limit(("friend", u), 30)
                pending = dict(id=k, users=[u, i], state="pending")
                if "via_group" in p:
                    group_id = p["via_group"]
                    require(isinstance(group_id, str) and group_id, "群聊编号无效", 422)
                    group = get("room", group_id)
                    require(group["group"] and u in group["members"] and i in group["members"],
                            "双方必须是当前群成员")
                    require(group.get("allow_friend_requests", True), "群主已关闭群内互加好友")
                    pending["group_title"] = group["title"]
                require(not rel, "已经是好友或等待确认", 409)
                db.put("relation", pending)
            elif op == "remove":
                require(rel and rel["state"] == "friend")
                db.delete("relation", k)
                links.unfriend(k)
                r = get("room", k)
                r["members"] = {}
                db.put("room", r)
            else:
                require(rel and rel["users"] == [i, u] and rel["state"] == "pending")
                if op == "decline":
                    db.delete("relation", k)
                else:
                    rel["state"] = "friend"
                    rel.pop("group_title", None)
                    db.put("relation", rel)
                    db.put(
                        "room",
                        dict(
                            id=k,
                            title="",
                            group=False,
                            owner="",
                            members={u: 0, i: 0},
                            invites=[],
                        ),
                    )
                    log("conversation", "private", new())
            notify([u, i])
        elif op == "group_friend_requests":
            r = get("room", i)
            require(r["group"] and r["owner"] == u and u in r["members"], "仅群主可修改")
            require(type(p.get("enabled")) is bool, "请指定是否允许群内互加好友", 422)
            r["allow_friend_requests"] = p["enabled"]
            db.put("room", r)
            notify(r["members"])
        elif op in ("group", "invite", "join", "reject", "leave", "kick"):
            if op == "group":
                r = dict(
                    id=new(),
                    group=True,
                    allow_friend_requests=True,
                    owner=u,
                    title=valid_text(p.get("title"), 40),
                    members={u: 0},
                    invites=[],
                )
                log("conversation", "group", r["id"])
            else:
                r = get("room", i)
                require(r["group"])
            if op in ("group", "invite"):
                allowed(u, r)
                proposed = set(p.get("users", []))
                require(proposed and proposed <= set(friends(u)), "请选择好友", 422)
                r["invites"] = list((set(r["invites"]) | proposed) - set(r["members"]))
            elif op in ("join", "reject"):
                require(u in r["invites"])
                r["invites"].remove(u)
                if op == "join":
                    r["members"][u] = counter() + 1
            else:
                allowed(u, r)
                target = u if op == "leave" else p.get("user")
                require(
                    target != r["owner"]
                    and target in r["members"]
                    and (target == u or u == r["owner"]),
                    "群主不能直接退出",
                    409,
                )
                del r["members"][target]
                notify([target])
            db.put("room", r)
            notify([u, *r["members"], *r["invites"]])
            return {"room": r["id"]}
        else:
            raise HTTPException(422, "未知操作")
    return {"ok": True}


def counter():
    return db.get("meta", "messages", {"seq": 0})["seq"]


def postmessage(u, p, a=None):
    r = get("room", p["room"])
    allowed(u, r)
    mid = hashlib.sha256((u + ":" + valid_text(p.get("key"), 128)).encode()).hexdigest()
    m = db.get("message", mid)
    if m:
        require(
            m["room"] == r["id"] and m.get("file") == (a and a["id"]),
            "重复请求标识冲突",
            409,
        )
        return m
    seq = counter() + 1
    db.put("meta", dict(id="messages", seq=seq))
    m = dict(
        id=mid,
        seq=seq,
        sender=u,
        room=r["id"],
        audience=list(r["members"]),
        acks=[],
        at=now(),
        type="text",
        text="",
    )
    if a:
        m.update(
            file=a["id"],
            text=a["name"],
            type=a["type"],
            size=a["size"],
            expires=a["expires"],
        )
    else:
        m["text"] = valid_text(p.get("text"), 12000)
    db.put("message", m)
    # The monotonically increasing sequence is the sync cursor, not wall time.
    db.execute("UPDATE hub SET updated=? WHERE kind='message' AND id=?", seq, mid)
    notify(r["members"])
    log("message", m["type"], detail="群聊" if r["group"] else "私聊")
    return m


@app.post("/api/v1/send")
async def send(p: dict, u=Depends(auth)):
    limit(("send", u), 240)
    with db.tx():
        return postmessage(u, p)


@app.post("/api/v1/ack")
async def ack(p: dict, u=Depends(auth)):
    with db.tx():
        for i in p.get("ids", [])[:3000]:
            m = db.get("message", i)
            if not m or m["sender"] == u or u in m["acks"]:
                continue
            r = get("room", m["room"])
            if not visible(u, m, r):
                continue
            m["acks"].append(u)
            db.put("message", m)
            db.execute(
                "UPDATE hub SET updated=? WHERE kind='message' AND id=?", m["seq"], i
            )
            notify([m["sender"]])
            log("delivery", elapsed=max(0, (now() - m["at"]) * 1000))
    return {"ok": True}


def capacity():
    reserved = sum(
        max(0, a["size"] - a["offset"])
        for a in db.values("upload")
        if a["status"] == "uploading" and not past(a)
    )
    return dict(free=shutil.disk_usage(FILES).free, reserved=reserved)


def reserve(size):
    s = capacity()
    require(
        s["free"] - s["reserved"] >= size + 512 * 1024**2, "服务器剩余空间不足", 507
    )


@app.post("/api/v1/files")
async def start_upload(p: dict, u=Depends(auth)):
    size = p.get("size")
    require(type(size) == int and 0 <= size <= MAX, "单文件不能超过 10 GB", 413)
    name = valid_text(p.get("name"), 240)
    require(
        not re.search(r"[\\/\x00-\x1f:]", name) and name not in (".", ".."),
        "文件名无效",
        400,
    )
    sha = valid_text(p.get("sha256"), 64)
    require(re.fullmatch("[a-f0-9]{64}", sha), "文件校验值无效", 422)
    limit(("file", u), 60)
    with db.tx():
        r = get("room", p["room"])
        allowed(u, r)
        key = valid_text(p.get("key"), 128)
        links.check_upload(u,p)
        k = hashlib.sha256((u + ":" + key).encode()).hexdigest()
        old = db.get("upload", k)
        if old:
            require(
                (old["size"], old["sha256"], old["room"]) == (size, sha, r["id"]),
                "原任务与新文件不匹配",
                409,
            )
            return old
        require(not db.get("message", k), "任务已结束", 409)
        status = "pending_approval" if size > AUTO else "uploading"
        if size <= AUTO:
            reserve(size)
        a = dict(
            id=k,
            owner=u,
            room=r["id"],
            name=name,
            size=size,
            offset=0,
            status=status,
            expires=now() + TTL,
            created=now(),
            sha256=sha,
            key=key,
            connection=p.get("connection"),
            type="image" if p.get("type") == "image" else "file",
        )
        return db.put("upload", a)


def own(k, u):
    a = get("upload", k)
    require(u == a["owner"])
    require(not past(a), "任务已过期", 410)
    return a


@app.get("/api/v1/files/{k}")
async def task(k: str, u=Depends(auth)):
    return own(k, u)


@app.post("/api/v1/files/{k}/cancel")
async def cancel(k: str, u=Depends(auth)):
    with db.tx():
        a = own(k, u)
        require(a["status"] != "complete", "文件已发送", 409)
        a.update(status="cancelled", expires=now())
        notify([u])
        return db.put("upload", a)


@app.post("/api/v1/chunk/{k}")
async def chunk(k: str, offset: int, req: Request, u=Depends(auth)):
    raw = await req.body()
    with db.tx():
        a = own(k, u)
        links.check_upload(u,a)
        require(a["status"] == "uploading", "未批准或已结束", 409)
        allowed(u, get("room", a["room"]))
        require(
            offset == a["offset"]
            and 0 < len(raw) <= CHUNK
            and offset + len(raw) <= a["size"],
            "请重新查询续传位置",
            409,
        )
        path = FILES / k
        with path.open("r+b" if path.exists() else "wb") as f:
            f.seek(offset)
            f.write(raw)
            f.truncate()
        a.update(offset=offset + len(raw), expires=now() + TTL)
        db.put("upload", a)
    return {"offset": a["offset"]}


hashing = set()


def digest(path):
    checksum = hashlib.sha256()
    with path.open("rb") as f:
        while block := f.read(1024 * 1024):
            checksum.update(block)
    return checksum.hexdigest()


@app.post("/api/v1/files/{k}/finish")
async def finish(k: str, u=Depends(auth)):
    a = own(k, u)
    if a["status"] == "complete":
        return get("message", k)
    links.check_upload(u,a)
    require(
        a["status"] == "uploading" and a["offset"] == a["size"] and k not in hashing,
        "文件未就绪",
        409,
    )
    hashing.add(k)
    try:
        path = FILES / k
        if not a["size"]:
            path.touch()
        value = await asyncio.to_thread(digest, path)
        with db.tx():
            a = own(k, u)
            links.check_upload(u,a)
            require(a["status"] == "uploading", "传输已中止", 409)
            if a["sha256"] == value:
                a.update(status="complete", expires=now() + TTL)
                db.put("upload", a)
                m = postmessage(u, a, a)
                log("upload", "ok", k, 1000 * (now() - a["created"]))
                return m
            a.update(status="corrupt", expires=now())
            db.put("upload", a)
            log("upload", "corrupt", k, level="ERROR")
        raise HTTPException(422, "完整性校验失败")
    finally:
        hashing.discard(k)


def readable_message(u, k):
    m = get("message", k)
    r = get("room", m["room"])
    allowed(u, r)
    require(visible(u, m, r))
    return m


def readable_file(u, k):
    a = get("upload", k)
    require(a["status"] == "complete" and not past(a), "文件已过期", 410)
    require(readable_message(u, k).get("file") == k)
    require((FILES / a.get("blob", k)).is_file(), "文件已过期", 410)
    return a


@app.post("/api/v1/forward")
async def forward(p: dict, u=Depends(auth)):
    ids, rooms = p.get("messages"), p.get("rooms")
    for values in (ids, rooms):
        require(isinstance(values, list) and values and
                all(isinstance(k, str) and k for k in values) and
                len(set(values)) == len(values), "请检查所选消息和会话", 422)
    require(len(ids) * len(rooms) <= 100, "每批最多转发 100 条（按会话累加）", 422)
    token = valid_text(p.get("key"), 80)
    limit(("forward", u), 20)
    with db.tx():
        sources = [readable_message(u, k) for k in ids]
        sources.sort(key=lambda m: m["seq"])
        attachments = {m["id"]: readable_file(u, m["id"]) for m in sources if m.get("file")}
        for room_id in rooms:
            allowed(u, get("room", room_id))
        pending = []
        for room_id in rooms:
            for m in sources:
                tag = hashlib.sha256(f"{token}:{m['id']}:{room_id}".encode()).hexdigest()
                key = "forward-" + tag
                k = hashlib.sha256(f"{u}:{key}".encode()).hexdigest()
                if db.get("message", k):
                    continue
                if m["id"] not in attachments:
                    postmessage(u, dict(room=room_id, key=key, text=m["text"]))
                    continue
                src = attachments[m["id"]]
                a = db.get("upload", k)
                if a:
                    require(a.get("forward_source") == m["id"] and a["room"] == room_id
                            and a["status"] == "pending_approval", "转发任务已结束", 409)
                else:
                    # Each copy has independent recipients. No new file bytes or extra lifetime.
                    a = dict(id=k, key=key, room=room_id, owner=u, created=now(),
                             forward_source=m["id"], blob=src.get("blob", src["id"]),
                             expires=src["expires"], size=src["size"], name=src["name"],
                             sha256=src["sha256"], type=src["type"], offset=src["size"],
                             status="pending_approval" if src["size"] > AUTO else "complete")
                    db.put("upload", a)
                if a["status"] == "pending_approval":
                    pending.append(k)
                else:
                    postmessage(u, a, a)
        return {"pending": pending, "sent": len(ids) * len(rooms) - len(pending)}


def make_preview(path):
    try:
        proc = subprocess.run(
            [sys.executable, "-I", "-B", str(Path(__file__).with_name("preview_worker.py")), str(path)],
            stdin=subprocess.DEVNULL, stdout=subprocess.PIPE, stderr=subprocess.DEVNULL,
            timeout=10, check=True,
        )
    except (OSError, subprocess.SubprocessError):
        return None
    return proc.stdout if 0 < len(proc.stdout) <= MAX_BYTES else None


@app.get("/api/v1/preview/{k}")
async def preview(k: str, u=Depends(auth)):
    a = readable_file(u, k)
    require(a["type"] == "image" or Path(a["name"]).suffix.lower() in {
        ".png", ".jpg", ".jpeg", ".webp", ".gif", ".bmp", ".avif", ".heic", ".heif",
    }, "此附件不是图片", 415)
    blob = a.get("blob", k)
    cache = app.state.previews
    # Share preview bytes across forwards, never the permission check.
    async with app.state.preview_lock:
        readable_file(u, k)
        data = cache.get(blob, a["expires"])
        if data is None:
            limit(("preview", u), 90)
            data = await asyncio.to_thread(make_preview, FILES / blob)
            readable_file(u, k)
            require(data, "预览不可用，请查看原图", 415)
            try:
                reserve(len(data))
                cache.put(blob, a["expires"], data)
            except (HTTPException, OSError):
                # Under disk pressure, serve the preview without caching it.
                pass
    return Response(data, media_type="image/jpeg", headers={
        "Cache-Control": "private, no-store",
        "X-Content-Type-Options": "nosniff",
        "X-File-SHA256": hashlib.sha256(data).hexdigest(),
    })


@app.get("/api/v1/download/{k}")
async def download(k: str, u=Depends(auth)):
    a = readable_file(u, k)
    return FileResponse(
        FILES / a.get("blob", k),
        filename=a["name"],
        media_type="application/octet-stream",
        headers={
            "X-File-SHA256": a["sha256"],
            "Content-Security-Policy": "default-src 'none'; sandbox",
        },
    )


@app.post("/api/v1/logs/batches")
async def logs(p: dict, u=Depends(auth)):
    limit(("log", u), 25)
    with db.tx():
        batch = hashlib.sha256((u + repr(p)).encode()).hexdigest()
        if db.get("batch", batch):
            return {"ok": True}
        db.put("batch", {"id": batch, "at": now()})
        for e in p.get("events", [])[:50]:
            if not isinstance(e, dict) or e.get("event") not in (
                "download",
                "transfer",
                "cmd.first_response",
                "conversation.open",
                "sync",
                "approval.wait",
            ):
                continue
            if e.get("result") not in ("ok", "error", "timeout", "mismatch"):
                continue
            t = int(e.get("at", now()))
            if t < now() - TTL or t > now() + 30:
                continue
            ref = e.get("ref", "")
            if not isinstance(ref, str) or not re.fullmatch("[0-9a-f]{16,64}", ref):
                ref = ""
            log(
                e["event"],
                e["result"],
                ref if e["event"] == "cmd.first_response" else "",
                max(0, min(int(e.get("ms", 0)), 172800000)),
                source=get("device", u)["platform"],
                level="INFO" if e["result"] == "ok" else "WARN",
                timestamp=t,
            )
    return {"ok": True}


def admin(req: Request):
    token = req.cookies.get("mhadmin", "")
    x = admins.get(token)
    require(x and x[1] > now(), "请先登录", 401)
    if req.method == "POST":
        require(req.headers.get("x-hub-admin") == "1")
    return token


@app.post(ADMIN_API + "/login")
async def admin_login(p: dict, req: Request, res: Response):
    require(req.headers.get("x-hub-admin") == "1")
    limit(("admin", peer(req)), 8, 120)
    secret = os.getenv("HUB_ADMIN_HASH", "")
    if not secret and (ROOT / "admin.hash").exists():
        secret = (ROOT / "admin.hash").read_text().strip()
    require(secret, "尚未初始化管理员", 503)
    try:
        valid = await asyncio.to_thread(
            ph.verify, secret, valid_text(p.get("password"), 256)
        )
    except VerificationError:
        valid = False
    if not valid or p.get("user") != "admin":
        log("admin.login", "denied", level="WARN")
        raise HTTPException(401, "账号或密码不正确")
    token = secrets.token_urlsafe(36)
    admins[token] = (True, now() + 7200)
    res.set_cookie(
        "mhadmin",
        token,
        max_age=7200,
        httponly=True,
        samesite="strict",
        secure=req.url.hostname not in ("localhost", "127.0.0.1", "testserver"),
        path=ADMIN_API,
    )
    log("admin.login")
    return {"ok": True}


@app.post(ADMIN_API + "/logout")
async def logout(res: Response, t=Depends(admin)):
    admins.pop(t, None)
    res.delete_cookie("mhadmin", path=ADMIN_API)
    return {"ok": True}


@app.get(ADMIN_API + "/overview")
async def overview(t=Depends(admin)):
    # Only message IDs and audience counts are needed for this bounded window.
    traffic = dict(expected=0, received=0, pending=0, lost_access=0, oldest=0)
    for m in db.values("message", 3000):
        if m["at"] <= now() - TTL:
            continue
        receivers = set(m["audience"]) - {m["sender"]}
        receipts = set(m["acks"])
        traffic["expected"] += len(receivers)
        traffic["received"] += len(receipts & receivers)
        missing = receivers - receipts
        if missing:
            r = get("room", m["room"])
            for i in missing:
                if visible(i, m, r):
                    traffic["pending"] += 1
                    traffic["oldest"] = max(traffic["oldest"], now() - m["at"])
                else:
                    traffic["lost_access"] += 1
    return dict(
        traffic=traffic,
        packages=archive.usage(RELEASES),
        **capacity(),
        online=sum(n > 0 for n in active.values()),
        devices=db.execute("select count(*) from hub where kind='device'").fetchone()[
            0
        ],
        transfers=[
            dict(
                id=a["id"],
                size=a["size"],
                owner=get("device", a["owner"])["name"],
                target=get("room", a["room"])["title"]
                or get(
                    "device", next(i for i in a["room"].split(".") if i != a["owner"])
                )["name"],
                room=a["room"],
                created=a["created"],
                expires=a["expires"],
                offset=a["offset"],
                status=a["status"],
            )
            for a in db.values("upload")
            if not past(a)
        ],
        logs=[l for l in db.values("logs") if l["at"] > now() - TTL],
    )


@app.post(ADMIN_API + "/approvals/{k}")
async def approve(k: str, p: dict, t=Depends(admin)):
    with db.tx():
        a = get("upload", k)
        require(
            not past(a)
            and a["status"] == "pending_approval"
            and AUTO < a["size"] <= MAX,
            "任务已处理或过期",
            409,
        )
        require(type(p.get("approve")) == bool, "请选择审批结果", 422)
        if p["approve"]:
            allowed(a["owner"], get("room", a["room"]))
            links.check_upload(a["owner"],a)
            if "forward_source" in a:
                readable_file(a["owner"], a["forward_source"])
                a["status"] = "complete"
                postmessage(a["owner"], a, a)
            else:
                reserve(a["size"])
                a.update(status="uploading", expires=now() + TTL)
        else:
            a.update(status="rejected", expires=min(a["expires"], now() + TTL))
        db.put("upload", a)
        log(
            "approval",
            "approved" if p["approve"] else "rejected",
            k,
            1000 * (now() - a["created"]),
        )
        notify([a["owner"]])
    return {"status": a["status"]}


@app.get("/health")
async def health():
    return {"ok": db.execute("select 1").fetchone()[0] == 1}


def selected_package(target, build=None):
    require(target in archive.FILES, "暂未发布", 404)
    rows = archive.catalogue(RELEASES)
    if build is None:
        if not rows:
            return RELEASES / archive.FILES[target]
        item = archive.latest(rows, target)
    else:
        item = next((r for r in rows if r["platform"] == target and r["build"] == build), None)
    require(item, "此版本已下架，请重新检查更新", 404)
    return archive.package_path(RELEASES, item)


@app.get("/api/releases")
async def releases():
    data = {}
    for target in archive.FILES:
        path = selected_package(target)
        if path.is_file():
            data[target] = path.stat().st_size
    return data


@app.get("/api/updates/{target}")
async def updates(target: str):
    item = archive.latest(archive.catalogue(RELEASES), target)
    require(item, "此平台尚无版本信息", 404)
    path = archive.package_path(RELEASES, item)
    require(path.is_file() and path.stat().st_size == item["size"], "安装包暂不可用", 503)
    return {key: item[key] for key in ("platform", "version", "build", "size", "sha256", "notes", "signature")}


@app.get("/downloads/{target}/{build}")
async def versioned_package(target: str, build: int):
    return package_response(target, build)


@app.get("/downloads/{target}")
async def package(target: str):
    return package_response(target)


def package_response(target, build=None):
    path = selected_package(target, build)
    require(path.is_file(), "暂未发布", 404)
    return FileResponse(
        path, filename=archive.FILES[target], media_type="application/octet-stream",
        headers={"Cache-Control": "no-store"},
    )


def serve_file(route, filename):
    async def respond():
        return FileResponse(WEB / filename)

    app.add_api_route(route, respond, methods=["GET", "HEAD"], include_in_schema=False)


# Only the listed assets are public. Never expose the entire web directory.
serve_file("/", "index.html")
for asset in ("index.html", "site.js", "style.css", "mark.svg", "android-qr.png",
              "desktop.png", "inbox.png", "phone.png"):
    serve_file("/" + asset, asset)
serve_file(ADMIN, "admin.html")
serve_file(ADMIN + "/login", "admin.html")
serve_file(ADMIN + "/panel.css", "admin.css")
serve_file(ADMIN + "/panel.js", "admin.js")
