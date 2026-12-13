"""Lightweight per-item organize assist: local, explainable, off by default.

Everything here is derived from data already in this library — existing tag
vocabulary, link domains, filenames and OCR book candidates — never from an
external model or an unfounded guess. Suggestions only get saved after the
user accepts them and hits save; related records are computed on demand when
the section expands, same library only, excluding deleted rows and the item
itself, under bounded scans so big libraries never pay on first paint.
"""

import json
import re
from urllib.parse import urlsplit
from uuid import UUID

from fastapi import APIRouter

from .content import visible
from .items import committed_version, current_parts
from .store import db

router = APIRouter()

SCAN_LIMIT = 8000
RELATED_LIMIT = 20
SUGGESTION_LIMIT = 12
TOKEN = re.compile(r"[\s\-_·.()（)\[\]【】,，、/\\]+")
KIND_LABEL = {"items": "Item", "captures": "Capture", "thoughts": "Thought", "cards": "Card"}


def tags_of(raw):
    try:
        value = json.loads(raw or "[]")
        return [tag for tag in value if isinstance(tag, str)] if isinstance(value, list) else []
    except (TypeError, ValueError):
        return []


def domain(url):
    if not url:
        return None
    try:
        host = urlsplit(url).hostname or ""
    except ValueError:
        return None
    return host[4:] if host.startswith("www.") else host or None


def corpus(item, parts):
    words = [item["clue"] or "", item["note"] or "", item["source"] or ""]
    for p in parts:
        words.extend(v for v in (p["text"], p["url"], p["filename"], p["candidate"]) if v)
    return " ".join(words)


def library_tags(conn, exclude):
    """Tag vocabulary already in this library, most-used first."""
    counts = {}
    for table in ("items", "captures", "thoughts", "cards"):
        for r in conn.execute(
            "SELECT id,tags FROM " + table + " WHERE deleted=0 LIMIT ?", (SCAN_LIMIT,)
        ):
            if table == "items" and r["id"] == exclude:
                continue
            for tag in tags_of(r["tags"]):
                counts[tag] = counts.get(tag, 0) + 1
    return sorted(counts, key=lambda t: (-counts[t], t))


def suggestions(conn, item, parts, current):
    body = corpus(item, parts)
    out, seen = [], set(current)

    def offer(tag, reason):
        tag = tag.strip()
        if tag and 0 < len(tag) <= 80 and tag not in seen:
            seen.add(tag)
            out.append({"tag": tag, "reason": reason})

    # Library vocabulary — only where it literally appears in this record.
    for tag in library_tags(conn, item["id"]):
        if len(out) >= SUGGESTION_LIMIT:
            break
        if tag in body:
            offer(tag, "An existing tag appears in this record.")
    for part in parts:
        if len(out) >= SUGGESTION_LIMIT:
            break
        host = domain(part["url"])
        if host:
            offer(host, "Source domain")
        stem = (part["filename"] or "").rsplit(".", 1)[0]
        for token in TOKEN.split(stem):
            if len(token) >= 2:
                offer(token, "Filename")
        if part["candidate"]:
            offer(part["candidate"], "Book title detected in the image")
    return out[:SUGGESTION_LIMIT]


def item_title(conn, item_id, version):
    part = conn.execute(
        "SELECT text,url,filename FROM item_parts WHERE item_id=? AND version=? "
        "ORDER BY position LIMIT 1",
        (item_id, version),
    ).fetchone()
    text = (part["text"] or part["url"] or part["filename"]) if part else None
    return (text or "Item " + item_id[:8])[:80]


def related(conn, item_id, item_tags, parts):
    found = {}

    def add(kind, key, reason):
        entry = found.setdefault((kind, key), {"kind": kind, "id": key,
                                               "reasons": []})
        if reason not in entry["reasons"]:
            entry["reasons"].append(reason)

    if item_tags:
        wanted = set(item_tags)
        for table in ("items", "captures", "thoughts", "cards"):
            for r in conn.execute(
                "SELECT id,tags FROM " + table + " WHERE deleted=0 LIMIT ?",
                (SCAN_LIMIT,),
            ):
                if table == "items" and r["id"] == item_id:
                    continue
                shared = wanted & set(tags_of(r["tags"]))
                if shared:
                    add(table, r["id"],
                        "Shared tag " + "、".join(sorted(shared)[:4]))

    domains = {d for d in (domain(p["url"]) for p in parts) if d}
    if domains:
        for r in conn.execute(
            "SELECT p.item_id,p.url FROM item_parts p "
            "JOIN items i ON i.id=p.item_id "
            "WHERE i.deleted=0 AND p.url IS NOT NULL "
            "AND p.version=(SELECT MAX(v.version) FROM item_versions v WHERE v.item_id=i.id) LIMIT ?",
            (SCAN_LIMIT,),
        ):
            host = domain(r["url"])
            if r["item_id"] != item_id and host in domains:
                add("items", r["item_id"], "Same domain " + host)
        for r in conn.execute(
            "SELECT id,url FROM captures WHERE deleted=0 AND url IS NOT NULL LIMIT ?",
            (SCAN_LIMIT,),
        ):
            host = domain(r["url"])
            if host in domains:
                add("captures", r["id"], "Same domain " + host)

    candidates = {p["candidate"] for p in parts if p["candidate"]}
    if candidates:
        for r in conn.execute(
            "SELECT p.item_id,p.candidate FROM item_parts p "
            "JOIN items i ON i.id=p.item_id "
            "WHERE i.deleted=0 AND p.candidate IS NOT NULL "
            "AND p.version=(SELECT MAX(v.version) FROM item_versions v WHERE v.item_id=i.id) LIMIT ?",
            (SCAN_LIMIT,),
        ):
            if r["item_id"] != item_id and r["candidate"] in candidates:
                add("items", r["item_id"], "Matching book title " + r["candidate"])
        for r in conn.execute(
            "SELECT id,candidate FROM captures WHERE deleted=0 "
            "AND candidate IS NOT NULL LIMIT ?",
            (SCAN_LIMIT,),
        ):
            if r["candidate"] in candidates:
                add("captures", r["id"], "Matching book title " + r["candidate"])

    ordered = sorted(
        found.values(),
        key=lambda e: (-len(e["reasons"]), e["kind"], e["id"]),
    )[:RELATED_LIMIT]
    for entry in ordered:
        entry["title"] = title_of(conn, entry["kind"], entry["id"])
        entry["reason"] = "；".join(entry.pop("reasons"))
        entry["label"] = KIND_LABEL[entry["kind"]]
    return ordered


def title_of(conn, kind, key):
    if kind == "items":
        version = committed_version(conn, key)
        return item_title(conn, key, version) if version else "Item " + key[:8]
    if kind == "captures":
        r = conn.execute(
            "SELECT caption,candidate,url,filename,ocr_text FROM captures WHERE id=?",
            (key,),
        ).fetchone()
        return ((r["caption"] or r["candidate"] or r["url"] or r["filename"]
                 or r["ocr_text"] or "Capture")[:80] if r else "Capture")
    if kind == "thoughts":
        r = conn.execute("SELECT text FROM thoughts WHERE id=?", (key,)).fetchone()
        return (r["text"][:80] if r else "Thought")
    r = conn.execute("SELECT title FROM cards WHERE id=?", (key,)).fetchone()
    return (r["title"][:80] if r else "Card")


@router.get("/api/items/{item_id}/assist")
def assist(item_id: UUID):
    key = str(item_id)
    with db() as conn:
        item = visible(conn, "items", item_id)
        parts = current_parts(conn, key)
        tags = tags_of(item["tags"])
        return {
            "clue": item["clue"],
            "tags": tags,
            "suggestions": suggestions(conn, item, parts, tags),
            "related": related(conn, key, tags, parts),
        }
