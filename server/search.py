"""Literal Unicode matching, including one- and two-character Chinese clues."""

from datetime import date, datetime
from uuid import UUID
from typing import Literal
from .content import visible
from . import timeline
from fastapi.responses import PlainTextResponse
from fastapi import APIRouter, HTTPException, Query, Request
from .store import db

router = APIRouter()
FIELDS = {
    "captures": [
        ("Capture title", "caption"),
        ("Personal clue", "clue"),
        ("Book candidate", "candidate"),
        ("OCR", "ocr_text"),
        ("Original content", "original_text"),
        ("Correction", "annotation"),
        ("Tags", "tags"),
        ("Original URL", "url"),
        ("Original filename", "filename"),
    ],
    "thoughts": [
        ("Original text", "text"),
        ("Edited text", "edited_text"),
        ("Personal clue", "clue"),
        ("Tags", "tags"),
    ],
    "cards": [("Card title", "title"), ("Personal clue", "clue"), ("Tags", "tags")],
}


RecordKind = Literal["items", "captures", "thoughts", "cards"]


@router.get("/api/favorites/{kind}/{key}")
def favorite_status(kind: RecordKind, key: UUID):
    with db() as conn:
        visible(conn, kind, key)
        marked=conn.execute("SELECT 1 FROM favorites WHERE kind=? AND entity=?",(kind,str(key))).fetchone()
    return {"kind":kind, "id":str(key), "favorite":marked is not None}


@router.put("/api/favorites/{kind}/{key}")
@router.delete("/api/favorites/{kind}/{key}")
def favorite(kind: RecordKind, key: UUID, request: Request):
    with db(write=True) as conn:
        visible(conn, kind, key)
        args = (kind, str(key))
        if request.method == "PUT":
            conn.execute("INSERT OR IGNORE INTO favorites VALUES(?,?)", args)
        else:
            conn.execute("DELETE FROM favorites WHERE kind=? AND entity=?", args)
    return {"kind": kind, "id": str(key), "favorite": request.method == "PUT"}


PART_FIELDS = [("Original text", "text"), ("Link", "url"), ("OCR", "ocr_text"),
               ("Book candidate", "candidate"), ("Original filename", "filename"), ("Page content", "fetch_text")]
ITEM_FIELDS = [("Personal clue", "clue"), ("Tags", "tags"), ("Source", "source"),
               ("Category", "category"), ("Note", "note")]


def calendar_range(column, since, until, from_instant, before):
    # Date-only requests retain their existing UTC calendar semantics. Browsers
    # send local-midnight instants, so a daylight-saving day can be 23 or 25 hours.
    if any(value is not None and value.tzinfo is None for value in (from_instant, before)):
        raise HTTPException(422, "Date boundaries need a time zone.")
    first = (f"julianday({column}) >= julianday(?)", from_instant) if from_instant else (f"substr({column},1,10)>=?", since)
    last = (f"julianday({column}) < julianday(?)", before) if before else (f"substr({column},1,10)<=?", until)
    return [first, last]


def item_hits(conn, needle, media, source, since, until, topic, favorite, count, from_instant=None, before=None, pending=False):
    # Organization edits also increment items.version. Only item_versions advances the manifest.
    parts = """FROM item_parts p WHERE p.item_id=e.id AND p.version=(
        SELECT MAX(v.version) FROM item_versions v WHERE v.item_id=e.id)"""
    conditions = ["e.deleted=0"]
    if pending:
        conditions.append("""EXISTS (SELECT 1 FROM timeline_facts f LEFT JOIN timeline_edits t USING(item_id)
                          WHERE f.item_id=e.id AND COALESCE(t.category,f.category)='pending')""")
    params = []
    for condition, value in [("e.source=?", source), *calendar_range("e.captured_at", since, until, from_instant, before)]:
        if value:
            conditions.append(condition)
            params.append(str(value))
    if topic:
        conditions.append("EXISTS(SELECT 1 FROM members m WHERE m.kind='items' AND m.entity=e.id AND m.topic=?)")
        params.append(str(topic))
    if media == "mixed":
        conditions.append("(SELECT count(distinct p.kind) " + parts + ")>1")
    elif media:
        conditions.append("EXISTS(SELECT 1 " + parts + " AND p.kind=?)")
        params.append(media)
    liked = "EXISTS(SELECT 1 FROM favorites f WHERE f.kind='items' AND f.entity=e.id)"
    if favorite:
        conditions.append(liked)
    if needle:
        own = ["instr(lower(e." + col + "),lower(?))>0" for _, col in ITEM_FIELDS]
        each = ["instr(lower(p." + col + "),lower(?))>0" for _, col in PART_FIELDS]
        conditions.append("(" + " OR ".join(own + ["EXISTS(SELECT 1 " + parts +
            " AND (" + " OR ".join(each) + "))"]) + ")")
        params.extend([needle] * (len(own) + len(each)))
    records = conn.execute("SELECT e.*, julianday(e.captured_at) sort_at, " + liked + " favorite FROM items e WHERE " +
        " AND ".join(conditions) + " ORDER BY sort_at DESC, e.id DESC LIMIT ?", (*params, count))
    for item in records:
        key = item["id"]
        projection = "*" if needle else (
            "kind,substr(text,1,180) text,substr(candidate,1,180) candidate,filename,url,digest")
        details = list(conn.execute(f"""SELECT {projection} FROM item_parts WHERE item_id=? AND version=(
            SELECT MAX(version) FROM item_versions WHERE item_id=?) ORDER BY position,id""", (key,key)))
        kinds = list(dict.fromkeys(p["kind"] for p in details))
        first_text = next((p["text"] for p in details if p["text"]), None)
        title = first_text or next((p["candidate"] or p["filename"] or p["url"] for p in details
            if p["candidate"] or p["filename"] or p["url"]), None) or item["clue"] or "Item"
        candidates = [(label, p[col], p) for p in details for label,col in PART_FIELDS if p[col]] if needle else []
        candidates.extend((label, item[col], None) for label,col in ITEM_FIELDS if item[col])
        field, snippet, matched = "Item", title[:180], None
        for label, value, p in candidates:
            pos = value.lower().find(needle.lower()) if needle else -1
            if pos >= 0:
                field, snippet, matched = label, value[max(0,pos-30):pos+len(needle)+65], p
                break
        original = "/api/items/" + key
        if matched:
            if matched["digest"]:
                original = "/api/files/" + matched["digest"]
            else:
                original += "/versions/" + str(matched["version"])
        yield {"id":key, "kind":"items", "type":"mixed" if len(kinds)>1 else next(iter(kinds),"text"),
               "preview_digest":next((p["digest"] for p in details if p["kind"]=="image" and p["digest"]), None),
               "types":kinds, "title":title[:160], "at":item["captured_at"], "_order_at":item["sort_at"], "source":item["source"],
               "field":field, "snippet":snippet[:180], "version":item["version"],
               "part_id":matched["id"] if matched else None, "original_url":original,
               "favorite":bool(item["favorite"]), "part_count":len(details),
               "original_version":matched["version"] if matched else None,
               "digest":matched["digest"] if matched else None}


@router.get("/api/captures/{capture}/materials/{material}")
def source_material(capture: UUID, material: UUID, as_text: bool = False):
    with db() as conn:
        visible(conn, "captures", capture)
        row=conn.execute("SELECT * FROM materials WHERE capture_id=? AND id=?",(str(capture),str(material))).fetchone()
        if row is None:
            raise HTTPException(404, "Additional material not found.")
        if as_text and row["text"] is not None:
            return PlainTextResponse(row["text"])
        return dict(row)


# Only one concrete material can be the origin of a match.
MATERIAL_MATCH = """ FROM materials m WHERE m.capture_id=e.id AND
    (instr(lower(m.text),lower((SELECT val FROM term)))>0 OR
     instr(lower(m.filename),lower((SELECT val FROM term)))>0) ORDER BY m.created_at,m.id LIMIT 1"""
MATERIAL_VALUE = """(SELECT CASE WHEN instr(lower(m.text),lower((SELECT val FROM term)))>0
    THEN m.text ELSE m.filename END""" + MATERIAL_MATCH + ")"


@router.get("/api/search")
def search(
    q: str = Query("", max_length=250),
    type: str = "",
    source: str = "",
    since: date | None = None,
    until: date | None = None,
    from_instant: datetime | None = None,
    before: datetime | None = None,
    topic: UUID | None = None,
    favorite: bool = False,
    limit: int = Query(80, ge=1, le=250),
    offset: int = Query(0, ge=0),
    pending: bool = False,
):
    with db() as conn:
        return search_records(conn, q.strip(), type, source, since, until, topic,
                              favorite, limit, offset, from_instant, before, pending)


def search_records(conn, needle, type, source, since, until, topic, favorite,
                   limit, offset=0, from_instant=None, before=None, pending=False):
    """Return a globally ordered page within the caller's library and transaction."""
    found = []
    found.extend(item_hits(conn, needle, type, source, since, until, topic, favorite, limit + offset + 1, from_instant, before, pending))
    for table, fields in (() if pending else FIELDS.items()):
        media = {"thoughts": "'thought'", "cards": "e.kind", "captures": "e.kind"}[
            table
        ]
        title = {
            "captures": "COALESCE(NULLIF(e.caption,''),k.title,e.candidate,e.filename,e.url,e.original_text,'Capture')",
            "thoughts": "COALESCE(NULLIF(e.edited_text,''),e.text)",
            "cards": "e.title",
        }[table]
        origin = "e.source" if table != "cards" else "'Organized manually'"
        stamp = "e.created_at" if table == "cards" else "e.captured_at"
        joins = (
            " LEFT JOIN cards k ON k.id=e.card_id AND k.deleted=0"
            if table == "captures"
            else ""
        )
        conditions = ["e.deleted=0"]
        args = []
        for clause, value in [
            (media + "=?", type),
            (origin + "=?", source),
            *calendar_range(stamp, since, until, from_instant, before),
        ]:
            if value:
                conditions.append(clause)
                args.append(str(value))
        liked = "EXISTS(SELECT 1 FROM favorites f WHERE f.entity=e.id AND f.kind='" + table + "')"
        if favorite:
            conditions.append(liked)
        if topic:
            conditions.append(
                "EXISTS(SELECT 1 FROM members m WHERE m.entity=e.id AND m.kind=? AND m.topic=?)"
            )
            args.extend([table, str(topic)])
        columns = [(label, "e." + col) for label, col in fields]
        columns.append(("Source", origin))
        if table == "captures":
            columns.extend(
                [
                    ("Related book", "k.title"),
                    (
                        "Additional material",
                        MATERIAL_VALUE,
                    ),
                ]
            )
        if table == "cards" and needle:
            columns.extend(
                [
                    (
                        "Related text",
                        "(SELECT group_concat(t.text,' ') FROM thoughts t LEFT JOIN captures tc ON tc.id=t.capture_id AND tc.deleted=0 WHERE t.deleted=0 AND (t.card_id=e.id OR tc.card_id=e.id))",
                    ),
                    (
                        "Original clue",
                        "(SELECT group_concat(c.clue,' ') FROM captures c WHERE c.card_id=e.id AND c.deleted=0)",
                    ),
                ]
            )
        if needle:
            conditions.append(
                "("
                + " OR ".join(
                    "instr(lower(" + expr + "),lower(?))>0" for _, expr in columns
                )
                + ")"
            )
            args.extend([needle] * len(columns))
        extra = ",".join(
            expr + " AS f" + str(i) for i, (_, expr) in enumerate(columns)
        ) if needle else "NULL AS unused"
        original = "e.digest" if table == "captures" else "NULL"
        material = "(SELECT m.id" + MATERIAL_MATCH + ")" if table == "captures" and needle else "NULL"
        sql = (
            f"WITH term(val) AS (VALUES(?)) SELECT e.id,e.version,{material} material_id,{original} digest,{liked} favorite,{title} label,{media} type,{origin} source,{stamp} at,julianday({stamp}) sort_at,{extra} FROM {table} e"
            + joins
            + " WHERE "
            + " AND ".join(conditions)
            + f" ORDER BY sort_at DESC, e.id DESC LIMIT ?"
        )
        for row in conn.execute(sql, (needle, *args, limit + offset + 1)):
            label, snippet = "Item", row["label"]
            if needle:
                for i, (field, _) in enumerate(columns):
                    value = row["f" + str(i)] or ""
                    pos = value.lower().find(needle.lower())
                    if pos >= 0:
                        label, snippet = (
                            field,
                            value[max(0, pos - 30) : pos + len(needle) + 65],
                        )
                        break
            material_id = row["material_id"] if label=="Additional material" else None
            digest = row["digest"]
            target = f"/api/items/{table}/{row['id']}"
            if material_id:
                digest = conn.execute("SELECT digest FROM materials WHERE id=?",(material_id,)).fetchone()[0]
                target = f"/api/captures/{row['id']}/materials/{material_id}"
            if digest:
                target = "/api/files/" + digest
            found.append(
                dict(
                    id=row["id"],
                    kind=table,
                    type=row["type"],
                    title=row["label"][:160],
                    at=row["at"], _order_at=row["sort_at"],
                    source=row["source"],
                    field=label,
                    snippet=snippet[:180],
                    version=row["version"],
                    favorite=bool(row["favorite"]), part_id=None,
                    preview_digest=row["digest"] if table=="captures" and row["type"]=="image" else None,
                    original_url=target, digest=digest, material_id=material_id,
                )
            )
    # Each table contributes a prefix of this same order. Kind resolves cross-table UUID ties.
    found.sort(key=lambda x: (x["_order_at"] or 0, x["id"], x["kind"]), reverse=True)
    page = found[offset : offset + limit]
    for entry in page:
        del entry["_order_at"]
        if entry["kind"] == "items":
            entry["timeline"] = timeline.metadata(conn, entry["id"])
    return {
        "items": page,
        "more": len(found) > offset + limit,
    }
