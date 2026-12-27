"""One relay worker. SQLite for local use, PostgreSQL in compose."""

import json
import os
import secrets
import sqlite3
import time
from contextlib import contextmanager
from pathlib import Path
from threading import RLock

ROOT = Path(os.getenv("HUB_DATA", "state")).resolve()
FILES = ROOT / "files"
FILES.mkdir(exist_ok=True, parents=True)
RELEASES = Path(os.getenv("HUB_RELEASES", "releases")).resolve()
TTL = 48 * 3600


def now():
    return int(time.time())


def new():
    return secrets.token_hex(16)


class Store:
    def __init__(self):
        self.lock = RLock()
        self.dsn = os.getenv("DATABASE_URL")
        self.open()
        with self.tx():
            self.execute(
                "CREATE TABLE IF NOT EXISTS hub (kind TEXT, id TEXT, body TEXT NOT NULL, updated BIGINT, PRIMARY KEY(kind,id))"
            )
            self.execute("CREATE INDEX IF NOT EXISTS hub_time ON hub(kind,updated)")

    def open(self):
        if self.dsn:
            import psycopg

            self.db = psycopg.connect(self.dsn, autocommit=True)
        else:
            self.db = sqlite3.connect(
                ROOT / "hub.db", check_same_thread=False, isolation_level=None
            )
            self.db.execute("PRAGMA journal_mode=WAL")

    @contextmanager
    def tx(self):
        with self.lock:
            if self.dsn and self.db.closed:
                self.open()
            self.db.execute("BEGIN")
            try:
                yield
                self.db.execute("COMMIT")
            except BaseException:
                if not self.dsn or not self.db.closed:
                    self.db.execute("ROLLBACK")
                raise

    def execute(self, sql, *args):
        return self.db.execute(sql.replace("?", "%s") if self.dsn else sql, args)

    def get(self, k, i, default=None):
        row = self.execute(
            "SELECT body FROM hub WHERE kind=? AND id=?", k, i
        ).fetchone()
        return json.loads(row[0]) if row else default

    def put(self, k, obj):
        self.execute(
            "INSERT INTO hub VALUES(?,?,?,?) ON CONFLICT(kind,id) DO UPDATE SET body=excluded.body,updated=excluded.updated",
            k,
            obj["id"],
            json.dumps(obj, separators=(",", ":"), ensure_ascii=False),
            now(),
        )
        return obj

    def values(self, k, limit=50000):
        return [
            json.loads(row[0])
            for row in self.execute(
                "SELECT body FROM hub WHERE kind=? ORDER BY updated DESC LIMIT ?",
                k,
                limit,
            )
        ]

    def delete(self, k, i):
        self.execute("DELETE FROM hub WHERE kind=? AND id=?", k, i)


db = Store()
