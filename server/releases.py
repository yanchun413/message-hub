"""Signed installer catalogue. Only the local publisher writes to this directory."""
import base64
import hashlib
import json
import os
import re
import sys
import time
from pathlib import Path

from cryptography.hazmat.primitives.asymmetric.ed25519 import Ed25519PublicKey

KEY = "dtNmrCmFTIt+5YnM95ZDOKPKK2HAVC3U9sE4wTft69c="
FILES = {"windows": "MessageHub-Setup.exe", "android": "MessageHub.apk"}
MAX_COUNT = 20
MAX_BYTES = 500_000_000


def signed_bytes(r):
    return "\n".join(("MessageHub-v1", r["platform"], r["version"], str(r["build"]),
                      str(r["size"]), r["sha256"], r["notes"])).encode("utf-8")


def verify(r):
    if not (r["platform"] in FILES and re.fullmatch(r"\d+\.\d+\.\d+", r["version"])
            and type(r["build"]) is int and 1 <= r["build"] <= 2_100_000_000
            and type(r["size"]) is int and 0 < r["size"] <= MAX_BYTES
            and re.fullmatch("[0-9a-f]{64}", r["sha256"])
            and isinstance(r["notes"], str) and len(r["notes"].encode("utf-16-le")) <= 2000):
        raise ValueError("invalid release")
    Ed25519PublicKey.from_public_bytes(base64.b64decode(KEY)).verify(
        base64.b64decode(r["signature"], validate=True), signed_bytes(r))


def package_path(root, r):
    name = FILES[r["platform"]]
    if not r.get("stock"):
        name = f'{r["platform"]}-{int(r["build"])}{Path(name).suffix}'
    return root / name


def catalogue(root):
    index = root / "packages.json"
    if not index.exists():
        return []
    return json.loads(index.read_text(encoding="utf8"))


def latest(rows, platform):
    return max((r for r in rows if r["platform"] == platform),
               key=lambda r: r["build"], default=None)


def usage(root):
    rows = catalogue(root)
    active = [latest(rows, p) for p in FILES]
    return dict(max_count=MAX_COUNT, max_bytes=MAX_BYTES,
                count=len(rows), bytes=sum(r["size"] for r in rows),
                entries=[dict(platform=r["platform"], version=r["version"], build=r["build"],
                              size=r["size"], published=r["published"], current=r in active)
                         for r in reversed(rows)])


def plan(rows, incoming):
    # Do not remove either working download while a new package is in transit.
    live = [latest(rows, p) for p in FILES]
    keep, drop = list(rows), []
    for r in sorted(rows, key=lambda a: a["published"]):
        if len(keep) + 1 <= MAX_COUNT and sum(a["size"] for a in keep) + incoming <= MAX_BYTES:
            break
        if r not in live:
            keep.remove(r)
            drop.append(r)
    if incoming <= 0 or len(keep) + 1 > MAX_COUNT or sum(r["size"] for r in keep) + incoming > MAX_BYTES:
        raise ValueError("not enough room to publish while preserving current installers")
    return keep, drop


def _commit(root, rows):
    tmp = root / ".index.tmp"
    tmp.write_text(json.dumps(rows, ensure_ascii=False, indent=2), encoding="utf8")
    tmp.chmod(0o644)
    os.replace(tmp, root / "packages.json")


def _digest(path):
    sha = hashlib.sha256()
    with path.open("rb") as file:
        while block := file.read(1024 * 1024):
            sha.update(block)
    return sha.hexdigest()


def bootstrap(root, entries):
    if (root / "packages.json").exists():
        raise ValueError("catalogue already initialized")
    if len(entries) != 2 or {e["platform"] for e in entries} != set(FILES):
        raise ValueError("both platforms required")
    if sum(e["size"] for e in entries) > MAX_BYTES:
        raise ValueError("initial packages exceed quota")
    rows = []
    for item in entries:
        verify(item)
        path = root / FILES[item["platform"]]
        if path.stat().st_size != item["size"] or _digest(path) != item["sha256"]:
            raise ValueError("initial file mismatch")
        rows.append(dict(item, stock=True, published=int(path.stat().st_mtime)))
    _commit(root, sorted(rows, key=lambda a:a["published"]))


def publish(root, item, stream):
    verify(item)
    rows = catalogue(root)
    current = latest(rows, item["platform"])
    if not current:
        raise ValueError("bootstrap both packages first")
    if current["build"] >= item["build"]:
        if current["build"] == item["build"] and current["sha256"] == item["sha256"]:
            return False
        raise ValueError("build must increase")
    # Reject unsigned, unmanaged binaries instead of deleting an unknown file.
    partial = root / ".incoming.part"
    partial.unlink(missing_ok=True)
    known = {package_path(root, r) for r in rows}
    for path in root.iterdir():
        if path.suffix.lower() in {".exe", ".apk"} and path not in known:
            raise ValueError("unmanaged binary in release directory")
    for r in rows:
        path = package_path(root, r)
        if path.is_symlink() or path.stat().st_size != r["size"]:
            raise ValueError("inventory mismatch")
    retained, drop = plan(rows, item["size"])
    if drop:
        _commit(root, retained)
        for r in drop:
            package_path(root, r).unlink()
    new = dict(item, stock=False, published=int(time.time()))
    dest = package_path(root, new)
    sha = hashlib.sha256()
    try:
        with partial.open("xb") as f:
            remaining = item["size"]
            while remaining:
                chunk = stream.read(min(1024 * 1024, remaining))
                if not chunk:
                    raise ValueError("incomplete installer")
                f.write(chunk)
                sha.update(chunk)
                remaining -= len(chunk)
            f.flush()
            os.fsync(f.fileno())
        if stream.read(1) or sha.hexdigest() != item["sha256"]:
            raise ValueError("installer digest mismatch")
        partial.chmod(0o644)
        os.replace(partial, dest)
        try:
            _commit(root, retained + [new])
        except BaseException:
            dest.unlink(missing_ok=True)
            raise
        return True
    finally:
        partial.unlink(missing_ok=True)


def main():
    # Linux publisher invoked over authenticated SSH. No public write route.
    import fcntl
    root = Path(os.environ.get("HUB_RELEASES", "releases")).resolve()
    with (root / ".publish.lock").open("a") as lock:
        fcntl.flock(lock, fcntl.LOCK_EX)
        payload = json.loads(sys.stdin.buffer.readline(32768))
        if sys.argv[1:] == ["bootstrap"]:
            bootstrap(root, payload)
        elif sys.argv[1:] == ["publish"]:
            publish(root, payload, sys.stdin.buffer)
        else:
            raise ValueError("expected bootstrap or publish")
        print(json.dumps(usage(root)))


if __name__ == "__main__":
    main()
