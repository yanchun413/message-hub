import base64
import hashlib
from io import BytesIO

import pytest
from cryptography.exceptions import InvalidSignature
from cryptography.hazmat.primitives.asymmetric.ed25519 import Ed25519PrivateKey
from fastapi.testclient import TestClient

from server import releases as ar


@pytest.fixture
def catalog(tmp_path, monkeypatch):
    key = Ed25519PrivateKey.generate()
    monkeypatch.setattr(ar, 'KEY', base64.b64encode(key.public_key().public_bytes_raw()).decode())

    def signed(platform, build, data):
        item = dict(platform=platform, version=f"1.{build}.0", build=build,
                    sha256=hashlib.sha256(data).hexdigest(), size=len(data), notes="测试更新")
        item['signature'] = base64.b64encode(key.sign(ar.signed_bytes(item))).decode()
        return item

    init = []
    for platform, name in ar.FILES.items():
        (tmp_path / name).write_bytes(b"v1")
        init.append(signed(platform, 1, b"v1"))
    ar.bootstrap(tmp_path, init)
    return tmp_path, signed


def test_limit_count_across_platforms(catalog):
    root, signed = catalog
    for i in range(2, 25):
        data = bytes([i])
        ar.publish(root, signed("android", i, data), BytesIO(data))
    report = ar.usage(root)
    assert report["count"] == 20
    assert len(list(root.glob("*.apk"))) == 19
    assert {r["build"] for r in report["entries"] if r["platform"] == "android"} == set(range(6, 25))
    assert (root / "MessageHub-Setup.exe").read_bytes() == b"v1"
    assert sum(r["current"] for r in report["entries"]) == 2


def test_byte_boundary_and_current_protection(catalog, monkeypatch):
    root, signed = catalog
    assert ar.MAX_BYTES == 500_000_000
    assert ar.plan([], 500_000_000) == ([], [])
    with pytest.raises(ValueError):
        ar.plan([], 500_000_001)
    monkeypatch.setattr(ar, "MAX_BYTES", 9)
    for i in range(2, 4):
        data = b"abc" if i == 2 else b"abcd"
        ar.publish(root, signed("android", i, data), BytesIO(data))
    assert ar.usage(root)["bytes"] == 9
    assert not (root / "MessageHub.apk").exists()
    data = b"hello"
    with pytest.raises(ValueError):
        ar.publish(root, signed('android', 4, data), BytesIO(data))
    assert ar.usage(root)["bytes"] == 9
    assert ar.latest(ar.catalogue(root), "android")["build"] == 3


def test_bad_signature_incomplete_and_duplicate(catalog):
    root, signed = catalog
    item = signed("windows", 2, b"abc")
    with pytest.raises(InvalidSignature):
        ar.publish(root, dict(item, notes="modified"), BytesIO(b"abc"))
    for data in (b"a", b"abcd", b"xyz"):
        with pytest.raises(ValueError):
            ar.publish(root, item, BytesIO(data))
        assert ar.usage(root)["count"] == 2
        assert not (root/".incoming.part").exists()
    assert ar.publish(root, item, BytesIO(b"abc"))
    assert not ar.publish(root, item, BytesIO(b"abc"))
    with pytest.raises(ValueError):
        ar.publish(root, signed("windows", 1, b"xyz"), BytesIO(b"xyz"))
    assert ar.usage(root)["count"] == 3


def test_version_routes(catalog, monkeypatch):
    root, signed = catalog
    monkeypatch.setenv("HUB_DATA", str(root/"data"))
    from server import main
    monkeypatch.setattr(main,"RELEASES",root)
    info=signed("android", 2, b"new")
    ar.publish(root, info, BytesIO(b"new"))
    with TestClient(main.app) as client:
        assert client.get("/api/updates/android").json()==info
        assert client.get("/api/releases").json()=={"windows":2,"android":3}
        assert client.get("/downloads/android").content==b"new"
        assert client.get("/downloads/android/1").content==b"v1"
        assert client.get("/downloads/android/2").content==b"new"
        assert client.get("/downloads/windows/2").status_code==404
        assert client.get("/api/updates/invalid").status_code==404
        assert client.get("/manage/api/overview").status_code==401
