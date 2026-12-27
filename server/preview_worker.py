"""Decode a single untrusted image in a memory- and time-bounded child process."""
import io
import sys


def render(path):
    from PIL import Image, ImageOps

    # High-resolution phone JPEGs can be downsampled by the decoder before allocation.
    Image.MAX_IMAGE_PIXELS = 210_000_000
    formats = ["JPEG", "PNG", "WEBP", "GIF", "BMP", "AVIF"]
    with open(path, "rb") as source:
        if source.read(12)[4:8] == b"ftyp":
            from pillow_heif import register_heif_opener

            register_heif_opener(decode_threads=1, thumbnails=False)
            formats.append("HEIF")
    with Image.open(path, formats=formats) as im:
        if im.width * im.height > Image.MAX_IMAGE_PIXELS or max(im.size) > 65535:
            raise ValueError()
        im.draft("RGB", (1280, 1280))
        if im.width * im.height > 34_000_000:
            raise ValueError()
        im.thumbnail((1280, 1280), Image.Resampling.LANCZOS, reducing_gap=2.0)
        img = ImageOps.exif_transpose(im)
        if img.has_transparency_data:
            rgba = img.convert("RGBA")
            img = Image.new("RGB", rgba.size, "white")
            img.paste(rgba, mask=rgba.getchannel("A"))
        else:
            img = img.convert("RGB")
        img.info.clear()
        for edge, quality in [(1280, 82), (1080, 70), (800, 60), (512, 50)]:
            img.thumbnail((edge, edge), Image.Resampling.LANCZOS)
            data = io.BytesIO()
            img.save(data, format="JPEG", quality=quality)
            if data.tell() <= 180_000:
                return data.getvalue()
    raise ValueError()


if __name__ == "__main__":
    if sys.platform == "linux":
        import resource

        cap = 200 * 1024 * 1024
        resource.setrlimit(resource.RLIMIT_AS, (cap, cap))
        resource.setrlimit(resource.RLIMIT_CPU, (7, 8))
    try:
        sys.stdout.buffer.write(render(sys.argv[1]))
    except Exception:
        sys.exit(1)
