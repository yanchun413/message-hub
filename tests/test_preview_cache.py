from server.preview_cache import MAX_PREVIEWS, PreviewCache


def test_heic_and_transparent_webp(tmp_path):
    from PIL import Image
    import io
    import pillow_heif
    from server.preview_worker import render

    pillow_heif.register_heif_opener()
    for fmt in ["HEIF", "WEBP"]:
        source = tmp_path / "blob"
        Image.new("RGBA", (200, 260), (0, 0, 0, 0)).save(source, format=fmt)
        with Image.open(io.BytesIO(render(source))) as result:
            assert result.size == (200, 260)
            assert result.getpixel((100, 100)) == (255, 255, 255)


def test_preview_capacity_restart_and_absolute_expiry(tmp_path):
    now = 1_820_000_000
    expiry = now + 48 * 3600
    folder = tmp_path / "previews"
    cache = PreviewCache(folder, lambda: now)
    assert MAX_PREVIEWS == 2000
    jpeg = b"\xff\xd8data\xff\xd9"

    def key(n):
        return f"{n:064x}"

    for n in range(2000):
        cache.put(key(n), expiry, jpeg)
    assert cache.get(key(0), expiry) == jpeg
    cache.put(key(2000), expiry, jpeg)
    assert len(cache) == len(list(folder.glob("*.jpg"))) == 2000
    assert cache.get(key(1), expiry) is None
    now = expiry - 1
    reopened = PreviewCache(folder, lambda: now)
    assert len(reopened) == 2000
    assert reopened.get(key(0), expiry) == jpeg
    now = expiry
    assert reopened.get(key(0), expiry) is None
    reopened.prune()
    assert len(reopened) == 0 and not list(folder.iterdir())
