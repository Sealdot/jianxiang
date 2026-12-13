"""Local, reversible annotations. Never edit original parts or enqueue a model job."""
import re
from typing import Literal
from urllib.parse import urlsplit
from uuid import UUID

from fastapi import APIRouter, HTTPException
from pydantic import BaseModel, ConfigDict, Field

from .content import visible
from .store import db

router = APIRouter()
REASONS = {
    "reading": "Book title detected",
    "idea": "Marked as an idea",
    "plan": "Marked as a plan",
    "reference": "Link or attachment",
    "pending": "You can sort this later",
    "ambiguous": "Several books mentioned. No automatic link.",
    "manual": "Your choice",
    "exact": "Same book",
    "suggested": "Shared keyword",
    "confirmed": "You confirmed this link",
    "unique": "Matching card title",
    "duplicate": "Several cards share this title",
    "original": "Original",
    "stale": "This entry has changed. Refresh and try again.",
    "invalid": "Check the category and link target",
}

# Keep language-specific input markers independent of display translations.
OPEN, CLOSE = "\u300a", "\u300b"
BOOKS = re.compile(r"\u300a([^\u300a\u300b\n]{1,82})\u300b")
WORDS = re.compile(r"[a-z]{4,}|[\u3400-\u9fff]{2,}")
STOP = set("idea plan https http with that have from this will then next about".split())
STOP.update("\u4e0b\u6b21 \u8fd9\u4e2a \u65f6\u5019 \u6211\u4eec \u4eca\u5929 \u53ef\u4ee5 \u4e00\u4e2a \u8ba1\u5212 \u60f3\u6cd5 \u660e\u5929 \u4ed6\u4eec \u8fd8\u662f \u4ee5\u540e \u5982\u679c".split())


def keywords(source):
    tokens = set()
    for word in WORDS.findall(source[:140].casefold()):
        if word.isascii():
            tokens.add(word)
        else:
            tokens.update(word[i:i + 2] for i in range(len(word) - 1))
    return sorted(tokens - STOP)[:32]


def web_url(value):
    try:
        info = urlsplit(value)
        return (info.scheme in ("http", "https") and bool(info.hostname)
                and not any(c.isspace() for c in value))
    except ValueError:
        return False


def classify(parts):
    def values(field):
        return [p[field] for p in parts if p[field]]

    raw = "\n".join(values("text")).strip()
    ocr = "\n".join(values("ocr_text"))
    source = raw + "\n" + ocr
    titles = set()
    for value in values("candidate") + BOOKS.findall(source):
        title = value.strip().strip(OPEN + CLOSE).strip()
        if 0 < len(title) <= 80 and "://" not in title and OPEN not in title and CLOSE not in title:
            titles.add(title)
        if len(titles) > 1:
            break
    book = next(iter(titles)) if len(titles) == 1 else None
    attachments = values("url") + values("filename")
    label = raw or book or next(iter(attachments), ocr) or REASONS["original"]
    label = re.sub(r"^(?:idea|plan|\u60f3\u6cd5|\u8ba1\u5212)[:\uff1a]", "", label, flags=re.I).strip() or label
    clauses = re.split(r"[\n\r\u3002\uff01\uff1f!?;\uff1b\uff0c,]", label[:240])
    lead = next((s.strip() for s in clauses if s.strip()), label)
    summary = lead if len(lead) <= 40 else lead[:39] + "…"
    folded = raw.casefold().replace("\uff1a", ":")
    if len(titles) > 1:
        kind = "ambiguous"
    elif book:
        kind = "reading"
    elif folded.startswith(("idea:", "\u60f3\u6cd5:")):
        kind = "idea"
    elif folded.startswith(("plan:", "\u8ba1\u5212:")):
        kind = "plan"
    elif (not raw and attachments) or web_url(raw):
        kind = "reference"
    else:
        kind = "pending"
    tokens = [] if kind in ("ambiguous", "reference") else keywords(source)
    return ("pending" if kind == "ambiguous" else kind, summary, book, kind, tokens)


def refresh(conn, key):
    parts = conn.execute("""SELECT text,ocr_text,candidate,url,filename FROM item_parts WHERE item_id=?
        AND version=(SELECT MAX(version) FROM item_versions WHERE item_id=?) ORDER BY position""", (key, key))
    category, summary, book, reason, tokens = classify(list(parts))
    conn.execute("""INSERT INTO timeline_facts VALUES(?,?,?,?,?) ON CONFLICT(item_id) DO UPDATE SET
        category=excluded.category, summary=excluded.summary, book=excluded.book, reason=excluded.reason""",
                 (key, category, summary, book, reason))
    conn.execute("DELETE FROM timeline_terms WHERE item_id=?", (key,))
    conn.executemany("INSERT INTO timeline_terms VALUES(?,?)", ((key, t) for t in tokens))


def setup():
    # Additive indexes and decisions live in the library's own SQLite backup.
    with db(write=True) as conn:
        conn.execute("""CREATE TABLE IF NOT EXISTS timeline_facts(
            item_id TEXT PRIMARY KEY REFERENCES items, category TEXT, summary TEXT, book TEXT, reason TEXT)""")
        conn.execute("CREATE INDEX IF NOT EXISTS timeline_books ON timeline_facts(book)")
        conn.execute("""CREATE TABLE IF NOT EXISTS timeline_terms(
            item_id TEXT REFERENCES items, token TEXT, PRIMARY KEY(item_id,token))""")
        conn.execute("CREATE INDEX IF NOT EXISTS timeline_tokens ON timeline_terms(token,item_id)")
        conn.execute("""CREATE TABLE IF NOT EXISTS timeline_edits(
            item_id TEXT PRIMARY KEY REFERENCES items, category TEXT, revision INTEGER NOT NULL)""")
        conn.execute("""CREATE TABLE IF NOT EXISTS timeline_links(
            item_id TEXT REFERENCES items, kind TEXT, target TEXT, action TEXT, PRIMARY KEY(item_id,kind,target))""")
        for row in conn.execute("""SELECT id FROM items WHERE NOT EXISTS (
                SELECT 1 FROM timeline_facts WHERE item_id=items.id)""").fetchall():
            refresh(conn, row["id"])


def metadata(conn, key):
    row = conn.execute("""SELECT f.*,e.category AS chosen,COALESCE(e.revision,0) AS revision
        FROM timeline_facts f LEFT JOIN timeline_edits e USING(item_id) WHERE f.item_id=?""", (key,)).fetchone()
    if not row:
        raise HTTPException(404, REASONS["invalid"])
    manual = row["chosen"] is not None
    result = dict(category=row["chosen"] or row["category"], manual=manual, summary=row["summary"],
                  reason=REASONS["manual" if manual else row["reason"]], revision=row["revision"], related=[])
    seen = {("items", key)}

    def add(kind, target, title, relation, reason):
        pair = (kind, target)
        if pair not in seen:
            result["related"].append(dict(kind=kind, id=target, title=title, relation=relation, reason=REASONS[reason]))
            seen.add(pair)

    for link in conn.execute("SELECT * FROM timeline_links WHERE item_id=? ORDER BY kind,target", (key,)):
        kind, target = link["kind"], link["target"]
        if link["action"] == "hide":
            seen.add((kind, target))
            continue
        sql = ("SELECT title FROM cards WHERE deleted=0 AND id=?" if kind == "cards" else
               "SELECT summary FROM items JOIN timeline_facts ON item_id=id WHERE deleted=0 AND id=?")
        found = conn.execute(sql, (target,)).fetchone()
        if found:
            add(kind, target, found[0], "confirmed", "confirmed")
    if row["book"]:
        cards = conn.execute("SELECT id,title FROM cards WHERE deleted=0 AND title=? ORDER BY id LIMIT 6",
                             (row["book"],)).fetchall()
        for card in cards:
            unique = len(cards) == 1
            add("cards", card["id"], card["title"], "exact" if unique else "suggested",
                "unique" if unique else "duplicate")
        for item in conn.execute("""SELECT id,summary FROM timeline_facts JOIN items ON item_id=id
                WHERE book=? AND deleted=0 AND id<>? ORDER BY captured_at DESC,id LIMIT 6""", (row["book"], key)):
            add("items", item["id"], item["summary"], "exact", "exact")
    if len(result["related"]) < 3:
        for item in conn.execute("""SELECT i.id,f.summary FROM timeline_terms a
                JOIN timeline_terms b ON b.token=a.token JOIN timeline_facts f ON f.item_id=b.item_id
                JOIN items i ON i.id=b.item_id WHERE a.item_id=? AND i.deleted=0 AND i.id<>?
                AND (? IS NULL OR f.book IS NULL)
                GROUP BY i.id ORDER BY COUNT(*) DESC,i.captured_at DESC,i.id LIMIT 3""", (key, key, row["book"])):
            add("items", item["id"], item["summary"], "suggested", "suggested")
    return result


class Target(BaseModel):
    model_config = ConfigDict(extra="forbid")
    kind: Literal["items", "cards"]
    id: UUID
    action: Literal["link", "hide", "reset"]


class Edit(BaseModel):
    model_config = ConfigDict(extra="forbid")
    revision: int = Field(ge=0, strict=True)
    category: Literal["reading", "idea", "plan", "reference", "keep"] | None = None
    target: Target | None = None


@router.get("/api/items/{key}/timeline")
def show(key: UUID):
    with db() as conn:
        visible(conn, "items", key)
        return metadata(conn, str(key))


@router.put("/api/items/{key}/timeline")
def edit(key: UUID, change: Edit):
    target = change.target
    if ("category" not in change.model_fields_set and target is None) or (
            target and target.kind == "items" and target.id == key):
        raise HTTPException(422, REASONS["invalid"])
    key = str(key)
    with db(write=True) as conn:
        visible(conn, "items", key)
        current = conn.execute("SELECT * FROM timeline_edits WHERE item_id=?", (key,)).fetchone()
        if change.revision != (current["revision"] if current else 0):
            raise HTTPException(409, REASONS["stale"])
        category = change.category if "category" in change.model_fields_set else current["category"] if current else None
        if target:
            if target.action == "reset":
                conn.execute("DELETE FROM timeline_links WHERE item_id=? AND kind=? AND target=?",
                             (key, target.kind, str(target.id)))
            else:
                visible(conn, target.kind, target.id)
                conn.execute("INSERT OR REPLACE INTO timeline_links VALUES(?,?,?,?)",
                             (key, target.kind, str(target.id), target.action))
        conn.execute("INSERT OR REPLACE INTO timeline_edits VALUES(?,?,?)", (key, category, change.revision + 1))
        return metadata(conn, key)
