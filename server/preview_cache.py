"""Bounded relay disk cache. Keys refer to the original blob, not its forwards."""
import re
from collections import OrderedDict

MAX_PREVIEWS = 2000
MAX_BYTES = 180_000


class PreviewCache:
    def __init__(self, folder, now):
        self.folder = folder
        self.clock = now
        self.entries = OrderedDict()
        folder.mkdir(exist_ok=True, parents=True)
        records = []
        for path in folder.iterdir():
            match = re.fullmatch(r"[a-f0-9]{64}-(\d{1,12})\.jpg(\.part)?", path.name)
            if not match or path.is_symlink() or not path.is_file():
                continue
            if match[2] or not 0 < path.stat().st_size <= MAX_BYTES:
                path.unlink(missing_ok=True)
                continue
            records.append((path.stat().st_mtime_ns, path, int(match[1])))
        for _, path, expiry in sorted(records):
            self.entries[path] = expiry
        self.prune()

    def __len__(self):
        return len(self.entries)

    def discard(self, path):
        path.unlink(missing_ok=True)
        self.entries.pop(path, None)

    def prune(self, reserve=0):
        now = self.clock()
        for path, expiry in list(self.entries.items()):
            if expiry <= now:
                self.discard(path)
        while len(self.entries) + reserve > MAX_PREVIEWS:
            self.discard(next(iter(self.entries)))

    def path(self, blob, expiry):
        if not re.fullmatch(r"[a-f0-9]{64}", blob):
            raise ValueError("Invalid preview key")
        return self.folder / f"{blob}-{expiry}.jpg"

    def get(self, blob, expiry):
        path = self.path(blob, expiry)
        if path not in self.entries:
            return None
        if expiry <= self.clock():
            self.discard(path)
            return None
        try:
            data = path.read_bytes()
        except FileNotFoundError:
            self.entries.pop(path, None)
            return None
        if not data.startswith(b"\xff\xd8") or not data.endswith(b"\xff\xd9"):
            self.discard(path)
            return None
        self.entries.move_to_end(path)
        return data

    def put(self, blob, expiry, data):
        if expiry <= self.clock() or not 0 < len(data) <= MAX_BYTES:
            return
        path = self.path(blob, expiry)
        self.prune(reserve=int(path not in self.entries))
        tmp = path.with_suffix(".jpg.part")
        try:
            tmp.write_bytes(data)
            tmp.replace(path)
            self.entries[path] = expiry
            self.entries.move_to_end(path)
        finally:
            tmp.unlink(missing_ok=True)
