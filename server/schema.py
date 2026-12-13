"""Additive migration from the first release. Editable fields have versioned snapshots."""

import json
from uuid import uuid4

VERSION = 3
FIELDS = {
    "captures": ("clue", "tags", "deleted", "caption", "annotation"),
    "thoughts": ("clue", "tags", "deleted", "edited_text", "card_id", "capture_id"),
    "cards": ("clue", "tags", "deleted", "title", "reading", "purchase"),
    "items": ("clue", "tags", "deleted", "category", "note"),
}
EXTRA = """
CREATE TABLE IF NOT EXISTS metadata(key TEXT PRIMARY KEY,value TEXT NOT NULL);
CREATE TABLE IF NOT EXISTS devices(id TEXT PRIMARY KEY,name TEXT NOT NULL,secret_hash TEXT UNIQUE NOT NULL,created TEXT NOT NULL,expires REAL NOT NULL,revoked INTEGER NOT NULL DEFAULT 0);
CREATE TABLE IF NOT EXISTS versions(kind TEXT NOT NULL,id TEXT NOT NULL,version INTEGER NOT NULL,data TEXT NOT NULL,PRIMARY KEY(kind,id,version));
CREATE TABLE IF NOT EXISTS operations(id TEXT PRIMARY KEY,kind TEXT NOT NULL,entity TEXT NOT NULL,request_hash TEXT NOT NULL,result TEXT NOT NULL,created TEXT NOT NULL);
CREATE TABLE IF NOT EXISTS conflicts(id TEXT PRIMARY KEY,kind TEXT NOT NULL,entity TEXT NOT NULL,base_version INTEGER NOT NULL,remote_version INTEGER NOT NULL,base TEXT NOT NULL,local TEXT NOT NULL,remote TEXT NOT NULL,created TEXT NOT NULL,resolved TEXT);
CREATE TABLE IF NOT EXISTS favorites(kind TEXT NOT NULL,entity TEXT NOT NULL,PRIMARY KEY(kind,entity));
CREATE TABLE IF NOT EXISTS topics(id TEXT PRIMARY KEY,name TEXT NOT NULL,query TEXT NOT NULL,preset TEXT NOT NULL,version INTEGER NOT NULL DEFAULT 1);
CREATE TABLE IF NOT EXISTS members(topic TEXT REFERENCES topics ON DELETE CASCADE,kind TEXT NOT NULL,entity TEXT NOT NULL,PRIMARY KEY(topic,kind,entity));
CREATE TABLE IF NOT EXISTS drafts(id TEXT PRIMARY KEY,kind TEXT NOT NULL,selection TEXT NOT NULL,snapshot TEXT NOT NULL,input_hash TEXT NOT NULL,params TEXT NOT NULL,provider TEXT NOT NULL,model TEXT NOT NULL,status TEXT NOT NULL,body TEXT NOT NULL DEFAULT '',reason TEXT NOT NULL DEFAULT '',revision INTEGER NOT NULL DEFAULT 1,attempts INTEGER NOT NULL DEFAULT 0,retry_at REAL NOT NULL DEFAULT 0,created TEXT NOT NULL);
CREATE TABLE IF NOT EXISTS draft_versions(draft TEXT REFERENCES drafts,id INTEGER NOT NULL,body TEXT NOT NULL,state TEXT NOT NULL,created TEXT NOT NULL,PRIMARY KEY(draft,id));
CREATE TABLE IF NOT EXISTS adopted(id TEXT PRIMARY KEY,draft TEXT UNIQUE REFERENCES drafts,kind TEXT NOT NULL,body TEXT NOT NULL,input_hash TEXT NOT NULL,created TEXT NOT NULL,card_id TEXT REFERENCES cards);
CREATE INDEX IF NOT EXISTS draft_queue ON drafts(status,retry_at);
CREATE TABLE IF NOT EXISTS items(
    id TEXT PRIMARY KEY,source TEXT NOT NULL,captured_at TEXT NOT NULL,created_at TEXT NOT NULL,
    manifest_hash TEXT NOT NULL,version INTEGER NOT NULL DEFAULT 1,
    clue TEXT NOT NULL DEFAULT '',tags TEXT NOT NULL DEFAULT '[]',deleted INTEGER NOT NULL DEFAULT 0,
    category TEXT NOT NULL DEFAULT '',note TEXT NOT NULL DEFAULT ''
);
CREATE TABLE IF NOT EXISTS item_parts(
    id TEXT NOT NULL,item_id TEXT NOT NULL REFERENCES items,version INTEGER NOT NULL,
    position INTEGER NOT NULL,kind TEXT NOT NULL,text TEXT,url TEXT,
    digest TEXT REFERENCES files,filename TEXT,mime TEXT,size INTEGER,
    fetch_status TEXT NOT NULL DEFAULT 'not_requested',fetch_text TEXT,fetch_message TEXT,
    ocr_status TEXT NOT NULL DEFAULT 'not_applicable',ocr_text TEXT,candidate TEXT,
    created_at TEXT NOT NULL,PRIMARY KEY(id,version)
);
CREATE INDEX IF NOT EXISTS item_parts_item ON item_parts(item_id,version,position);
CREATE TABLE IF NOT EXISTS item_staging(
    item_id TEXT NOT NULL,part_id TEXT NOT NULL,kind TEXT NOT NULL,
    position INTEGER NOT NULL DEFAULT 0,text TEXT,url TEXT,
    digest TEXT,filename TEXT,mime TEXT,size INTEGER,created_at TEXT NOT NULL,
    PRIMARY KEY(item_id,part_id)
);
CREATE TABLE IF NOT EXISTS item_versions(
    item_id TEXT NOT NULL REFERENCES items,version INTEGER NOT NULL,
    manifest TEXT NOT NULL,operation TEXT NOT NULL,created TEXT NOT NULL,
    PRIMARY KEY(item_id,version)
);
"""


def needs_migration(conn):
    old = conn.execute("PRAGMA user_version").fetchone()[0]
    if old > VERSION:
        raise RuntimeError("Use a newer application for this library.")
    if old < VERSION:
        return True
    additive = {
        **{table: ("version", *fields) for table, fields in FIELDS.items()},
        "favorites": ("kind", "entity"),
        "drafts": ("request_hash",),
        "materials": ("source", "version"),
        "captures": ("process_version",),
        "item_parts": ("ocr_status", "ocr_text", "candidate"),
    }
    for table, columns in additive.items():
        have = {r["name"] for r in conn.execute("PRAGMA table_info(" + table + ")")}
        if not set(columns) <= have:
            return True
    return False


def migrate(conn):
    old = conn.execute("PRAGMA user_version").fetchone()[0]
    if old > VERSION:
        raise RuntimeError("Use a newer application for this library.")
    conn.executescript(EXTRA)
    conn.execute("BEGIN IMMEDIATE")
    for key in ("libraryId", "serverInstanceId"):
        conn.execute("INSERT OR IGNORE INTO metadata VALUES(?,?)", (key, str(uuid4())))
    for table, fields in FIELDS.items():
        columns = {r["name"] for r in conn.execute("PRAGMA table_info(" + table + ")")}
        for name in ("version", *fields):
            if name in columns:
                continue
            spec = {
                "tags": "TEXT NOT NULL DEFAULT '[]'",
                "deleted": "INTEGER NOT NULL DEFAULT 0",
                "version": "INTEGER NOT NULL DEFAULT 1",
            }.get(name, "TEXT NOT NULL DEFAULT ''")
            conn.execute(f"ALTER TABLE {table} ADD COLUMN {name} {spec}")
        changed = " OR ".join(f"NEW.{f} IS NOT OLD.{f}" for f in fields)
        snapshot = ",".join(f"'{f}',OLD.{f}" for f in fields)
        conn.execute(f"""CREATE TRIGGER IF NOT EXISTS version_{table} AFTER UPDATE OF {",".join(fields)}
            ON {table} WHEN {changed} BEGIN
            INSERT OR IGNORE INTO versions VALUES('{table}',OLD.id,OLD.version,json_object({snapshot}));
            UPDATE {table} SET version=OLD.version+1 WHERE id=OLD.id; END""")
        conn.execute(f"CREATE INDEX IF NOT EXISTS active_{table} ON {table}(deleted)")
    if "request_hash" not in {r["name"] for r in conn.execute("PRAGMA table_info(drafts)")}:
        conn.execute("ALTER TABLE drafts ADD COLUMN request_hash TEXT")
    material_cols = {r["name"] for r in conn.execute("PRAGMA table_info(materials)")}
    for name, spec in (
        ("source", "TEXT NOT NULL DEFAULT 'Added by user'"),
        ("version", "INTEGER NOT NULL DEFAULT 1"),
    ):
        if name not in material_cols:
            conn.execute(f"ALTER TABLE materials ADD COLUMN {name} {spec}")
    part_cols = {r["name"] for r in conn.execute("PRAGMA table_info(item_parts)")}
    for name, spec in (
        ("ocr_status", "TEXT NOT NULL DEFAULT 'not_applicable'"),
        ("ocr_text", "TEXT"),
        ("candidate", "TEXT"),
    ):
        if name not in part_cols:
            conn.execute(f"ALTER TABLE item_parts ADD COLUMN {name} {spec}")
    if "ocr_status" not in part_cols:
        # Image parts committed before this schema join the derive-on-device OCR
        # queue; anything already recognized or the originals stay untouched.
        conn.execute(
            """UPDATE item_parts SET ocr_status='pending'
               WHERE digest IS NOT NULL
               AND (kind='image' OR (kind='file' AND mime GLOB 'image/*'))"""
        )
    if "process_version" not in {
        r["name"] for r in conn.execute("PRAGMA table_info(captures)")
    }:
        conn.execute(
            "ALTER TABLE captures ADD COLUMN process_version INTEGER NOT NULL DEFAULT 1"
        )
    conn.execute(f"PRAGMA user_version={VERSION}")


def identity(conn):
    return {
        k: v
        for k, v in conn.execute(
            "SELECT key,value FROM metadata WHERE key IN ('libraryId','serverInstanceId')"
        )
    }
