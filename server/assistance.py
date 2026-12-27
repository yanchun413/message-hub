"""One-to-one Android sharing. Only grants survive a server restart."""
import hashlib
import re
from fastapi import HTTPException
from argon2 import PasswordHasher
from argon2.exceptions import VerificationError

from .store import db, now, new

LIFETIME = 12 * 3600
pin_hash = PasswordHasher()
FIELDS = ("source_uuid", "target_uuid", "ai_tool", "session_id", "state", "expires", "files")
STATUS_KEYS = ("model", "android", "battery_percent", "charging", "memory_free",
               "memory_total", "storage_free", "storage_total")


def need(ok, text="没有权限", code=403):
    if not ok:
        raise HTTPException(code, text)


def parties(c):
    return (c["source_uuid"], c["target_uuid"])


def room(c):
    return ".".join(sorted(parties(c)))


def same_window(c, p):
    return c["ai_tool"] == p.get("ai_tool") and c["session_id"] == p.get("session_id")


def valid_code(p):
    pin = p.get("verification_code")
    need(isinstance(pin, str) and re.fullmatch("[0-9]{8}", pin), "请输入八位验证码", 422)
    return pin


class PhoneLinks:
    def __init__(self, active, notify, limit, log):
        self.active, self.notify, self.limit, self.log = active, notify, limit, log
        self.online = {}
        self.tasks = {}

    def prune(self):
        for k, t in list(self.tasks.items()):
            if t["expires"] <= now():
                del self.tasks[k]
        for cid, (_, end) in list(self.online.items()):
            if end <= now():
                self.stop(cid)

    def connected(self, c):
        return (c["id"] in self.online and c["expires"] > now()
                and all(self.active.get(k, 0) > 0 for k in parties(c)))

    def stop(self, cid):
        self.online.pop(cid, None)
        for k, t in list(self.tasks.items()):
            if t["connection_id"] == cid:
                del self.tasks[k]
        # Pending file reservations must not survive a closed grant.
        for a in db.values("upload"):
            if a.get("connection") == cid and a["status"] in ("uploading", "pending_approval"):
                db.put("upload", dict(a, status="cancelled", expires=now()))

    def lost(self, u):
        for cid, (devices, _) in list(self.online.items()):
            if u in devices:
                self.stop(cid)
                self.notify(devices)

    def unfriend(self, pair):
        for c in db.values("remote"):
            if room(c) == pair:
                self.stop(c["id"])
                db.delete("remote", c["id"])

    def view(self, c, u):
        out = {k: c[k] for k in FIELDS}
        out["connection_id"] = c["id"]
        if out["state"] == "connected" and not self.connected(c):
            out["state"] = "disconnected"
        if u == c["target_uuid"] and out["state"] == "connected":
            for t in self.tasks.values():
                if (t["connection_id"] == c["id"] and t["expires"] > now()
                        and t["status"] == "waiting"):
                    out["task"] = {k: t[k] for k in ("kind", "id", "item", "offset")}
                    break
        return out

    def visible(self, u, window=None):
        return [self.view(c, u) for c in db.values("remote")
                if u in parties(c) and c["expires"] > now()
                and (window is None or (u == c["source_uuid"] and same_window(c, window)))]

    def create(self, u, p):
        to, tool, sid = p.get("target_uuid"), p.get("ai_tool"), p.get("session_id")
        need(isinstance(to, str) and u != to and tool in ("codex", "dsh", "zcode")
             and isinstance(sid, str) and re.fullmatch("[!-~]{1,128}",sid), "窗口信息错误", 422)
        c = dict(id=new(), source_uuid=u, target_uuid=to, ai_tool=tool, session_id=sid,
                 files=False, state="requested", expires=now()+600)
        need(db.get("relation", room(c), {}).get("state") == "friend", "仅限已添加的好友设备")
        need(db.get("device", u)["platform"] == "Windows"
             and db.get("device", to)["platform"] == "Android", "仅支持电脑连接 Android 手机", 422)
        need(all(self.active.get(i, 0) for i in parties(c)), "请先在两端打开客户端", 409)
        self.limit(("phone.request", u), 8)
        need(len(self.visible(to)) < 24 and len(self.visible(u)) < 24,"连接过多，请先关闭旧连接",429)
        db.put("remote", c)
        self.notify(parties(c))
        self.log("phone.request")
        return self.view(c, u)

    def handle(self, u, p):
        self.prune()
        op, cid = p.get("op"), p.get("connection_id")
        if op == "request":
            return self.create(u, p)
        if op == "mine":
            return {"items": self.visible(u, p)}
        need(isinstance(cid, str) and re.fullmatch("[0-9a-f]{32}",cid), "无效的连接 ID",422)
        c = db.get("remote", cid)
        if not c and op == "revoke" and p.get("device_ui") is True:
            return {"ok": True}
        need(c and u in parties(c), "没有对应的连接", 404)
        need(c["expires"] > now(), "连接已过期",410)
        phone = u == c["target_uuid"]
        ui = p.get("device_ui") is True and op in ("revoke", "disconnect")
        if not phone and not ui:
            need(same_window(c,p) and c["target_uuid"] == p.get("target_uuid"),"设备或窗口不匹配")
        need(db.get("relation",room(c),{}).get("state")=="friend","好友关系已解除")
        if op in ("disconnect", "revoke"):
            if op == "disconnect":
                need(c["state"] != "requested","尚未授权",409)
                db.put("remote",dict(c,state="disconnected"))
            else:
                db.delete("remote",cid)
            self.stop(cid)
            self.notify(parties(c))
            self.log("phone."+op)
            return {"ok":True}
        if op == "allow":
            need(phone and c["state"] == "requested" and type(p.get("files")) is bool)
            c.update(pin_hash=pin_hash.hash(valid_code(p)), files=p["files"], state="ready",
                     expires=now()+LIFETIME)
            db.put("remote",c)
            self.notify(parties(c))
            self.log("phone.allow")
            return self.view(c,u)
        if op == "connect":
            need(not phone and "pin_hash" in c, "请先在手机上确认申请",409)
            need(all(self.active.get(i,0) for i in parties(c)), "请先在两端打开客户端",409)
            self.limit(("phone.pin",cid), 6, 120)
            try:
                pin_hash.verify(c["pin_hash"],valid_code(p))
            except VerificationError:
                raise HTTPException(403,"验证码不匹配")
            need(c["expires"]>now(),"连接已过期",410)
            self.online[cid]=(parties(c),c["expires"])
            c["state"]="connected"
            db.put("remote",c)
            self.notify(parties(c))
            self.log("phone.connect")
            return self.view(c,u)
        need(self.connected(c),"连接已断开，请使用原验证码重连",409)
        if op in ("status","list","download"):
            need(not phone and (op=="status" or c["files"]),"手机未授权文件共享")
            item,offset=p.get("item",""),p.get("offset",0)
            need(isinstance(item,str) and (not item and op!="download" or
                 re.fullmatch("[0-9a-f]{8}(-[0-9a-f]{4}){3}-[0-9a-f]{12}",item))
                 and type(offset) is int and 0<=offset<=1000000, "请输入有效的文件编号或分页位置",422)
            self.limit(("phone.task",cid), 45)
            need(not any(t["connection_id"]==cid and t["status"]=="waiting" for t in self.tasks.values()),
                 "当前连接还有待处理请求",409)
            need(len(self.tasks)<512,"请稍后再试",429)
            key=new()
            self.tasks[key]=dict(id=key, connection_id=cid,kind=op,item=item,offset=offset,
                                 created=now(), expires=min(c["expires"],now()+(600 if op=="download" else 90)),status="waiting")
            self.notify([c["target_uuid"]])
            return {"task_id":key,"status":"waiting"}
        task_id=p.get("task_id")
        t=self.tasks.get(task_id) if isinstance(task_id,str) else None
        need(t and t["connection_id"]==cid, "任务不存在或已过期",404)
        if op == "answer":
            need(phone and t["status"]=="waiting")
            result=p.get("result",{})
            need(isinstance(result,dict),"手机返回值不正确",422)
            if p.get("failed") is True:
                t.update(status="failed",error="请刷新目录或检查手机授权和存储空间")
            elif t["kind"]=="download":
                need(result.get("ready") is True)
                t.update(status="preparing",file_id=hashlib.sha256(f"{u}:share-{task_id}".encode()).hexdigest())
            elif t["kind"]=="list":
                entries=result.get("items")
                need(isinstance(entries,list) and len(entries)<=50 and all(isinstance(e,dict) for e in entries))
                t.update(status="complete",result=dict(items=[
                    {k:e.get(k) for k in ("item","name","size","folder","modified_ms")} for e in entries
                ],next_offset=result.get("next_offset")))
            else:
                t.update(status="complete",result={k:result[k] for k in STATUS_KEYS if k in result})
            t["expires"]=min(c["expires"],now()+ (LIFETIME if "file_id" in t else 180))
            self.log("phone."+t["kind"],"failed" if t["status"]=="failed" else "ok",
                     elapsed=1000*(now()-t["created"]))
            self.notify([u])
            return {"ok":True}
        need(op=="result" and not phone,"请求不支持",400)
        out={k:t[k] for k in ("status","result","error","kind") if k in t}
        out["task_id"]=task_id
        if "file_id" in t:
            a=db.get("upload",t["file_id"])
            if a and a.get("connection")==cid:
                out.update({k:a[k] for k in ("status","name","size","offset","sha256")})
                if a["status"]=="complete":
                    out["file_id"]=a["id"]
            elif now()-t["created"]>1800:
                out["status"]="failed"
        return out

    def check_upload(self,u,a):
        cid=a.get("connection")
        if cid is None:
            return
        need(isinstance(cid,str))
        c=db.get("remote",cid)
        need(c and c["target_uuid"]==u and c["files"] and self.connected(c)
             and a["room"]==room(c),"共享连接已关闭")
        key=a.get("key","")
        t=self.tasks.get(key[6:]) if isinstance(key,str) and key.startswith("share-") else None
        need(t and t["connection_id"]==cid and t["status"]=="preparing"
             and t["expires"]>now() and t["kind"]=="download","文件请求已失效")
