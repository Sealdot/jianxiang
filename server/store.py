from __future__ import annotations

import hashlib
import os
import re
import secrets
import sqlite3
import stat
import tempfile
import sys
import time
import json
from zipfile import ZipFile, ZIP_DEFLATED
from contextlib import contextmanager
from pathlib import Path

from fastapi import HTTPException, Request

from .config import ROOT, DATA, BACKUPS
from .schema import VERSION, migrate, needs_migration
FILES = DATA / "files"
DIGEST = re.compile(r"[a-f0-9]{64}")
UPLOAD_TEMP = re.compile(r"\.upload-(?:[a-z0-9_]{8}|[a-f0-9]{32})")


class StorageLayoutError(ValueError):
    pass


def original_directory():
    if FILES.is_symlink():
        raise StorageLayoutError(
            f"Originals directory {FILES} is a symlink. Stop the server and copy verified originals to the actual files directory. "
            "Alternatively, restore a full backup into a fresh 0700 directory and point JX_DATA to it."
        )
    return FILES


def original_path(digest):
    if not DIGEST.fullmatch(digest):
        raise StorageLayoutError("Invalid digest. Check the library or restore a verified backup.")
    path = original_directory() / digest
    if path.is_symlink():
        raise StorageLayoutError(f"Original {digest} is a symlink. Stop the server and restore the corresponding original from backup.")
    return path


def read_original(digest):
    path = original_path(digest)
    folder = os.open(path.parent, os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW)
    try:
        fd = os.open(path.name, os.O_RDONLY | os.O_NONBLOCK | os.O_NOFOLLOW, dir_fd=folder)
    finally:
        os.close(folder)
    if not stat.S_ISREG(os.fstat(fd).st_mode):
        os.close(fd)
        raise StorageLayoutError("Originals must be regular files. Restore a verified backup.")
    return os.fdopen(fd, "rb")


def stream_digest(src, dst=None):
    digest = hashlib.sha256()
    while chunk := src.read(1024 * 1024):
        digest.update(chunk)
        if dst is not None:
            dst.write(chunk)
    return digest.hexdigest()

IMAGE_TYPES = {"image/jpeg", "image/png", "image/gif", "image/webp", "image/tiff",
               "image/heic", "image/heif", "image/heic-sequence", "image/heif-sequence", "image/bmp", "image/avif"}
VIDEO_TYPES = {"video/mp4", "video/quicktime", "video/webm", "video/x-m4v"}
SCHEMA = """
CREATE TABLE IF NOT EXISTS files (
    digest TEXT PRIMARY KEY, mime TEXT NOT NULL, size INTEGER NOT NULL
);
CREATE TABLE IF NOT EXISTS cards (
    id TEXT PRIMARY KEY, kind TEXT NOT NULL, title TEXT NOT NULL, title_key TEXT NOT NULL,
    created_at TEXT NOT NULL, reading TEXT NOT NULL DEFAULT 'want', purchase TEXT NOT NULL DEFAULT 'unset',
    summary_status TEXT NOT NULL DEFAULT 'not_requested', summary TEXT, UNIQUE(kind, title_key)
);
CREATE TABLE IF NOT EXISTS captures (
    id TEXT PRIMARY KEY, kind TEXT NOT NULL, source TEXT NOT NULL, captured_at TEXT NOT NULL,
    url TEXT, digest TEXT REFERENCES files, filename TEXT,
    ocr_status TEXT NOT NULL, ocr_text TEXT, candidate TEXT,
    content_status TEXT NOT NULL, original_text TEXT, content_message TEXT,
    summary_status TEXT NOT NULL DEFAULT 'not_requested', summary TEXT, card_id TEXT REFERENCES cards
);
CREATE TABLE IF NOT EXISTS thoughts (
    id TEXT PRIMARY KEY, text TEXT NOT NULL, captured_at TEXT NOT NULL, source TEXT NOT NULL,
    card_id TEXT REFERENCES cards, capture_id TEXT REFERENCES captures,
    CHECK(card_id IS NULL OR capture_id IS NULL)
);
CREATE TABLE IF NOT EXISTS materials (
    id TEXT PRIMARY KEY, capture_id TEXT NOT NULL REFERENCES captures, kind TEXT NOT NULL,
    text TEXT, digest TEXT REFERENCES files, filename TEXT, created_at TEXT NOT NULL
);
CREATE INDEX IF NOT EXISTS captures_card ON captures(card_id);
CREATE INDEX IF NOT EXISTS thoughts_card ON thoughts(card_id);
CREATE INDEX IF NOT EXISTS thoughts_capture ON thoughts(capture_id);
CREATE INDEX IF NOT EXISTS materials_capture ON materials(capture_id);
"""


@contextmanager
def db(write=False):
    conn = sqlite3.connect(DATA / "library.sqlite3", timeout=10)
    conn.row_factory = sqlite3.Row
    conn.execute("PRAGMA foreign_keys=ON")
    try:
        if write:
            conn.execute("BEGIN IMMEDIATE")
        else:
            conn.execute("BEGIN")
        yield conn
        conn.commit()
    except BaseException:
        conn.rollback()
        raise
    finally:
        conn.close()


def preserve_previous(conn):
    version=conn.execute("PRAGMA user_version").fetchone()[0]
    if version>VERSION:raise RuntimeError("This database requires a newer version.")
    fresh=not conn.execute("SELECT 1 FROM sqlite_master WHERE type='table' AND name='captures'").fetchone()
    if fresh or not needs_migration(conn):return
    print("The pre-upgrade ZIP is unencrypted and includes the old database, originals, personal notes and recognized text. "
          "It excludes configured pairing codes and model keys. Keep the backup private and encrypt it for transfer.",
          file=sys.stderr, flush=True)
    BACKUPS.mkdir(parents=True,exist_ok=True,mode=0o700)
    with tempfile.TemporaryDirectory(dir=BACKUPS) as tmp:
        database=Path(tmp)/"library.sqlite3"
        with sqlite3.connect(database) as copy:conn.backup(copy)
        output=Path(tmp)/"pre-upgrade.zip"
        with sqlite3.connect(database) as copy,ZipFile(output,"w",ZIP_DEFLATED) as archive:
            archive.write(database,"library.sqlite3")
            entries=[r[0] for r in copy.execute("SELECT digest FROM files ORDER BY digest")]
            staged=[]
            if copy.execute("SELECT 1 FROM sqlite_master WHERE type='table' AND name='item_staging'").fetchone():
                staged=[r[0] for r in copy.execute(
                    """SELECT DISTINCT digest FROM item_staging
                       WHERE digest IS NOT NULL AND digest NOT IN (SELECT digest FROM files)
                       ORDER BY digest""")]
            for digest in entries+staged:
                with read_original(digest) as src, archive.open("files/"+digest,"w") as dst:
                    if stream_digest(src, dst)!=digest:raise ValueError("Migration stopped because an original failed verification.")
            with database.open("rb") as src:
                db_digest = stream_digest(src)
            archive.writestr("legacy.json",json.dumps(
                {"schemaVersion":version,"files":entries,"stagingFiles":staged,"databaseSHA256":db_digest}))
        os.chmod(output,0o600)
        os.link(output,BACKUPS/("pre-upgrade-"+str(time.time_ns())+".zip"))

def sweep_files():
    cutoff = time.time() - 86400
    folder = os.open(original_directory(), os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW)
    try:
        with db(write=True) as conn:
            known = {r[0] for r in conn.execute("SELECT digest FROM files")}
            known.update(
                r[0]
                for r in conn.execute(
                    "SELECT digest FROM item_staging WHERE digest IS NOT NULL"
                )
            )
            for name in os.listdir(folder):
                is_digest = DIGEST.fullmatch(name)
                if name in known or not (is_digest or UPLOAD_TEMP.fullmatch(name)):
                    continue
                try:
                    info = os.stat(name, dir_fd=folder, follow_symlinks=False)
                    if not stat.S_ISREG(info.st_mode) or info.st_nlink != 1 or info.st_mtime >= cutoff:
                        continue
                    if is_digest:
                        with read_original(name) as src:
                            if stream_digest(src) != name:
                                continue
                    current = os.stat(name, dir_fd=folder, follow_symlinks=False)
                    if os.path.samestat(info, current):
                        os.unlink(name, dir_fd=folder)
                except FileNotFoundError:
                    continue
    finally:
        os.close(folder)

def initialize():
    original_directory().mkdir(parents=True, exist_ok=True)
    with sqlite3.connect(DATA / "library.sqlite3") as conn:
        conn.row_factory = sqlite3.Row
        preserve_previous(conn)
        conn.execute("PRAGMA journal_mode=WAL")
        conn.executescript(SCHEMA)
        migrate(conn)
    sweep_files()


def rows(conn, sql, args=()):
    return [dict(item) for item in conn.execute(sql, args)]


def required(conn, table, identifier):
    row = conn.execute(f"SELECT * FROM {table} WHERE id=?", (str(identifier),)).fetchone()
    if row is None:
        raise HTTPException(404, "Record not found.")
    return dict(row)


async def save_file(request: Request, allowed, limit=None):
    mime = request.headers.get("content-type", "").split(";")[0].lower()
    if allowed is None:
        if len(mime)>127 or not re.fullmatch(r"[a-z0-9][a-z0-9!#$&^_.+-]*/[a-z0-9][a-z0-9!#$&^_.+-]*",mime):
            mime="application/octet-stream"
    elif mime not in allowed:
        raise HTTPException(415, "Unsupported file format.")
    cap = limit if limit is not None else (200 if mime in VIDEO_TYPES else 40) * 1024 * 1024
    folder = os.open(original_directory(), os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW)
    name = ".upload-" + secrets.token_hex(16)
    created = False
    digest, size = hashlib.sha256(), 0
    try:
        fd = os.open(name, os.O_CREAT | os.O_EXCL | os.O_WRONLY, 0o600, dir_fd=folder)
        created = True
        with os.fdopen(fd, "wb") as out:
            async for chunk in request.stream():
                size += len(chunk)
                if size > cap:
                    raise HTTPException(413, f"File exceeds {cap // 1024 // 1024} MB")
                digest.update(chunk)
                out.write(chunk)
            out.flush()
            os.fsync(out.fileno())
        if not size:
            raise HTTPException(422, "Empty file.")
        key = digest.hexdigest()
        try:
            os.link(name, key, src_dir_fd=folder, dst_dir_fd=folder, follow_symlinks=False)
        except FileExistsError:
            with read_original(key) as previous:
                if stream_digest(previous) != key:
                    raise StorageLayoutError("Digest mismatch. Keep the file and restore originals from backup into a dedicated directory.")
        return key, mime, size
    finally:
        try:
            if created:
                os.unlink(name, dir_fd=folder)
        finally:
            os.close(folder)
