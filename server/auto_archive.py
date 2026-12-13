"""Forward-only, bounded consent for one registered target and an exact source."""

import json
import logging
import re
from datetime import datetime, timezone
import sqlite3
from uuid import UUID, uuid4

from fastapi import APIRouter, Depends, HTTPException, Request
from pydantic import BaseModel, ConfigDict, Field

from . import auth, knowledge
from .content import pack, stamp
from .store import db, required, rows

LOG = logging.getLogger("uvicorn.error")
ready = False


def ensure_ready():
    if not ready:
        raise HTTPException(503, "Automatic archiving is unavailable. You can still save and archive manually.")


router = APIRouter(dependencies=[Depends(knowledge.known_library), Depends(ensure_ready)])
PART_KINDS = {"text", "link", "image", "pdf", "file"}
SENSITIVE_OPTS = {"clue", "tags"}
ISO_INSTANT = re.compile(r"(\d{4}-\d{2}-\d{2}[T ]\d{2}:\d{2}:\d{2})(?:\.(\d{1,24}))?(Z|[+-](?:[01]\d|2[0-3]):[0-5]\d)", re.ASCII)


def instant(value):
    """Compare the UTC second and its exact decimal fraction. Ambiguous or damaged timestamps grant no scope."""
    stamp_match = ISO_INSTANT.fullmatch(value) if isinstance(value, str) else None
    if stamp_match is None:
        return None
    second, fraction, zone = stamp_match.groups()
    try:
        at = datetime.fromisoformat(second + ("+00:00" if zone == "Z" else zone)).astimezone(timezone.utc)
    except (OverflowError, ValueError):
        return None
    return at, (fraction or "").rstrip("0")

SCHEMA = """
CREATE TABLE IF NOT EXISTS auto_rules(
    id TEXT PRIMARY KEY, library TEXT NOT NULL, instance TEXT NOT NULL,
    device TEXT NOT NULL, target TEXT NOT NULL REFERENCES knowledge_targets,
    target_revision INTEGER NOT NULL, source TEXT NOT NULL,
    part_kinds TEXT NOT NULL, match_kinds TEXT, sensitive TEXT NOT NULL,
    max_items INTEGER NOT NULL, enqueued INTEGER NOT NULL DEFAULT 0,
    boundary INTEGER NOT NULL, authorized_at TEXT NOT NULL,
    status TEXT NOT NULL, created TEXT NOT NULL, updated TEXT NOT NULL, hold_reason TEXT NOT NULL DEFAULT '');
CREATE INDEX IF NOT EXISTS auto_rule_match ON auto_rules(library,instance,status,source);
CREATE TABLE IF NOT EXISTS auto_deliveries(
    id TEXT PRIMARY KEY, rule TEXT NOT NULL REFERENCES auto_rules,
    item_id TEXT NOT NULL, operation TEXT NOT NULL REFERENCES knowledge_operations,
    created TEXT NOT NULL, UNIQUE(rule,item_id));
CREATE INDEX IF NOT EXISTS auto_delivery_operation ON auto_deliveries(operation);
"""


def setup():
    global ready
    ready = False
    try:
        with db(write=True) as conn:
            initialize_rules(conn)
    except (sqlite3.Error, ValueError, KeyError, HTTPException):
        LOG.exception("Automatic archiving could not start. Manual archiving is still available.")
        return
    ready = True


def initialize_rules(conn):
    for statement in SCHEMA.split(";"):
        if statement.strip():
            conn.execute(statement)
    cols = {row["name"] for row in conn.execute("PRAGMA table_info(auto_rules)")}
    if "hold_reason" not in cols:
        conn.execute("ALTER TABLE auto_rules ADD COLUMN hold_reason TEXT NOT NULL DEFAULT ''")
    check_enabled(conn)


def boundary(conn):
    return conn.execute("SELECT COALESCE(MAX(rowid),0) FROM item_versions").fetchone()[0]


def require_scope(conn, request):
    ids = knowledge._ids(conn)
    if (request.headers.get("x-jx-library") != ids["libraryId"] or
            request.headers.get("x-jx-instance") != ids["serverInstanceId"]):
        raise HTTPException(409, "The library or server instance has changed. Reconnect to continue.")
    return ids


def scoped_rule(conn, key):
    ids = knowledge._ids(conn)
    rule = conn.execute("SELECT * FROM auto_rules WHERE id=? AND library=? AND instance=?",
                        (str(key), ids["libraryId"], ids["serverInstanceId"])).fetchone()
    if not rule:
        raise HTTPException(404, "Rule not found in this library.")
    return dict(rule)


def rule_view(conn, rule, viewer):
    target = required(conn, "knowledge_targets", rule["target"])
    counts = conn.execute("""SELECT o.status,COUNT(*) c FROM auto_deliveries d
        JOIN knowledge_operations o ON o.id=d.operation WHERE d.rule=? GROUP BY o.status""", (rule["id"],))
    return {**{k: rule[k] for k in ("id", "status", "device", "target", "target_revision", "source",
                                      "enqueued", "boundary", "authorized_at", "created", "updated")},
            "part_kinds": json.loads(rule["part_kinds"]), "match_kinds": json.loads(rule["match_kinds"] or "null"),
            "sensitive": json.loads(rule["sensitive"]), "limit": rule["max_items"],
            "target_status": target["status"], "target_display": target["display"], "target_kind": target["kind"],
            "target_live_revision": target["revision"], "can_manage": viewer == rule["device"],
            "device_active": knowledge.authority.active(conn, rule["device"]),
            "hold_reason": rule["hold_reason"], "deliveries": {r["status"]: r["c"] for r in counts}}


class Consent(BaseModel):
    model_config = ConfigDict(extra="forbid")
    confirmed: bool
    target_revision: int = Field(ge=1)


class RuleBody(Consent):
    authorization_id: UUID
    target: UUID
    source: str = Field(min_length=1, max_length=100)
    part_kinds: list[str] = Field(min_length=1, max_length=len(PART_KINDS))
    match_kinds: list[str] | None = Field(default=None, max_length=len(PART_KINDS))
    sensitive: list[str] = Field(default_factory=list, max_length=len(SENSITIVE_OPTS))
    limit: int = Field(ge=1, le=100)


def check_consent(conn, device, target, consent):
    if not consent.confirmed:
        raise HTTPException(422, "Review the destination and selected material before confirming.")
    if not knowledge.authority.active(conn, device):
        raise HTTPException(401, "Device access expired.")
    if target["status"] != "active" or consent.target_revision != target["revision"]:
        raise HTTPException(409, "Destination authorization changed. Review the latest revision.")
    knowledge.authority.target_roles(conn, target, knowledge._ids(conn))


@router.get("/api/knowledge/auto/rules")
def list_rules(request: Request):
    viewer = auth.device(request)["id"]
    with db(write=True) as conn:
        ids = require_scope(conn, request)
        refresh_rules(conn)
        rules = rows(conn, "SELECT * FROM auto_rules WHERE library=? AND instance=? ORDER BY created",
                     (ids["libraryId"], ids["serverInstanceId"]))
        return [rule_view(conn, r, viewer) for r in rules]


@router.post("/api/knowledge/auto/rules", status_code=201)
def create_rule(body: RuleBody, request: Request):
    source = body.source.strip()
    kinds, sensitive = set(body.part_kinds), set(body.sensitive)
    match = set(body.match_kinds) if body.match_kinds is not None else None
    if not source or kinds - PART_KINDS or sensitive - SENSITIVE_OPTS or (
            match is not None and (not match or match - PART_KINDS)):
        raise HTTPException(422, "Choose a specific source and a valid selection or type filter.")
    device = auth.device(request)["id"]
    with db(write=True) as conn:
        ids = require_scope(conn, request)
        target = required(conn, "knowledge_targets", str(body.target))
        check_consent(conn, device, target, body)
        key, now = str(body.authorization_id), stamp()
        frozen = (ids["libraryId"], ids["serverInstanceId"], device, target["id"], body.target_revision, source,
                  pack(sorted(kinds)), pack(sorted(match)) if match else None, pack(sorted(sensitive)), body.limit)
        old = conn.execute("SELECT * FROM auto_rules WHERE id=?", (key,)).fetchone()
        if old:
            fields = ("library", "instance", "device", "target", "target_revision", "source", "part_kinds",
                      "match_kinds", "sensitive", "max_items")
            if tuple(old[k] for k in fields) != frozen:
                raise HTTPException(409, "The scope of this authorization request changed. Review it first.")
            return rule_view(conn, old, device)
        conn.execute("""INSERT INTO auto_rules(id,library,instance,device,target,target_revision,source,
            part_kinds,match_kinds,sensitive,max_items,boundary,authorized_at,status,created,updated)
            VALUES(?,?,?,?,?,?,?,?,?,?,?,?,?,'enabled',?,?)""",
            (key, *frozen, boundary(conn), now, now, now))
        return rule_view(conn, scoped_rule(conn, key), device)


@router.get("/api/knowledge/auto/rules/{rule}")
def get_rule(rule: UUID, request: Request):
    viewer = auth.device(request)["id"]
    with db(write=True) as conn:
        require_scope(conn, request)
        refresh_rules(conn)
        return rule_view(conn, scoped_rule(conn, rule), viewer)


@router.get("/api/knowledge/auto/rules/{rule}/deliveries")
def rule_deliveries(rule: UUID, request: Request):
    with db() as conn:
        require_scope(conn, request)
        scoped_rule(conn, rule)
        ops = rows(conn, """SELECT o.*,t.display AS target_display,t.kind AS target_kind FROM auto_deliveries d
            JOIN knowledge_operations o ON o.id=d.operation JOIN knowledge_targets t ON t.id=o.target
            WHERE d.rule=? ORDER BY o.created,o.id""", (str(rule),))
        return [knowledge.operation_view(o, conn) for o in ops]


def manage_rule(conn, key, device):
    rule = scoped_rule(conn, key)
    if rule["device"] != device or not knowledge.authority.active(conn, device):
        raise HTTPException(403, "Use the device that approved the rule to change its permissions.")
    return rule


def adopt_operation(conn, op, device, origin, reason):
    """Only an independently confirmed, byte-identical grant may adopt a deduplicated operation."""
    unknown = op["status"] == "uncertain" or knowledge.authority.could_have_published(op) or (
        op["executor_device"] and op["status"] == "running")
    state = "uncertain" if unknown else "pending"
    phase = "reconciling" if unknown and not op["executor_device"] else op["phase"]
    detail = "The destination may already contain this record. Check the receipt." if unknown else ""
    conn.execute("""UPDATE knowledge_operations SET requester_device=?,origin=?,authority_version=authority_version+1,
        status=?,phase=?,detail=?,updated=? WHERE id=?""", (device, origin, state, phase, detail, stamp(), op["id"]))
    knowledge.authority.record_grant(conn, op["id"], reason)
    if op["executor_device"] and not unknown:
        conn.execute("UPDATE knowledge_intents SET status='pending',updated=? WHERE operation=?", (stamp(), op["id"]))


def suspend(conn, rule, revoked, reason=""):
    status = "revoked" if revoked else "paused"
    conn.execute("UPDATE auto_rules SET status=?,hold_reason=?,updated=? WHERE id=?", (status, reason, stamp(), rule["id"]))
    affected = rows(conn, """SELECT * FROM knowledge_operations WHERE origin=? AND status IN ('pending','running')""",
                    (rule["id"],))
    for op in affected:
        # Another rule must already have independently selected this same item, target and byte-identical bundle.
        alternatives = rows(conn, """SELECT r.* FROM auto_deliveries d JOIN auto_rules r ON r.id=d.rule
            WHERE d.operation=? AND r.status='enabled' AND r.library=? AND r.instance=?
            AND r.target=? AND r.target_revision=? ORDER BY r.created,r.id""",
            (op["id"], op["library"], op["instance"], op["target"], op["target_revision"]))
        other = next((r for r in alternatives if knowledge.authority.active(conn, r["device"])), None)
        if other and not reason:
            adopt_operation(conn, op, other["device"], other["id"], "independent_rule_confirmation")
            continue
        unknown = knowledge.authority.could_have_published(op) or (op["executor_device"] and op["status"] == "running")
        state = "uncertain" if unknown else ("failed" if revoked else "pending")
        detail = reason or ("Automatic archiving revoked" if revoked else "Automatic archiving paused")
        conn.execute("""UPDATE knowledge_operations SET status=?,detail=?,authority_version=authority_version+1,
                     updated=? WHERE id=?""", (state, detail, stamp(), op["id"]))
        knowledge.authority.record_grant(conn, op["id"], status)
        if revoked and op["executor_device"]:
            conn.execute("UPDATE knowledge_intents SET status='done',updated=? WHERE operation=?", (stamp(), op["id"]))


@router.post("/api/knowledge/auto/rules/{rule}/pause")
def pause_rule(rule: UUID, request: Request):
    device = auth.device(request)["id"]
    with db(write=True) as conn:
        require_scope(conn, request)
        row = manage_rule(conn, rule, device)
        if row["status"] != "enabled":
            raise HTTPException(409, "This rule is disabled.")
        suspend(conn, row, False)
        return rule_view(conn, scoped_rule(conn, rule), device)


@router.post("/api/knowledge/auto/rules/{rule}/resume")
def resume_rule(rule: UUID, body: Consent, request: Request):
    device = auth.device(request)["id"]
    with db(write=True) as conn:
        require_scope(conn, request)
        row = manage_rule(conn, rule, device)
        if row["status"] != "paused" or row["target_revision"] != body.target_revision:
            raise HTTPException(409, "The rule status or approved destination changed.")
        check_consent(conn, device, required(conn, "knowledge_targets", row["target"]), body)
        now = stamp()
        conn.execute("UPDATE auto_rules SET status='enabled',hold_reason='',boundary=?,authorized_at=?,updated=? WHERE id=?",
                     (boundary(conn), now, now, str(rule)))
        conn.execute("""UPDATE knowledge_operations SET detail='',updated=? WHERE origin=? AND status='pending'
                     AND detail='Automatic archiving paused'""",(now, str(rule)))
        view = rule_view(conn, scoped_rule(conn, rule), device)
    knowledge.worker.wake.set()
    return view


@router.delete("/api/knowledge/auto/rules/{rule}")
def revoke_rule(rule: UUID, request: Request):
    device = auth.device(request)["id"]
    with db(write=True) as conn:
        require_scope(conn, request)
        row = manage_rule(conn, rule, device)
        if row["status"] != "revoked":
            suspend(conn, row, True)
        return rule_view(conn, scoped_rule(conn, rule), device)


def rule_is_valid(conn, rule, ids):
    reason = ""
    if (rule["library"], rule["instance"]) != (ids["libraryId"], ids["serverInstanceId"]):
        reason = "The library or server instance has changed"
    elif instant(rule["authorized_at"]) is None:
        reason = "Cannot verify the approval time or time zone."
    elif not knowledge.authority.active(conn, rule["device"]):
        reason = "The approving device expired or was revoked."
    else:
        target = required(conn, "knowledge_targets", rule["target"])
        if target["status"] != "active" or target["revision"] != rule["target_revision"]:
            reason = "Destination registration or revision changed."
        else:
            try:
                knowledge.authority.target_roles(conn, target, ids)
            except HTTPException as error:
                reason = error.detail
    if reason:
        suspend(conn, rule, False, reason)
        return False
    return True


def check_enabled(conn):
    ids = knowledge._ids(conn)
    for rule in rows(conn, "SELECT * FROM auto_rules WHERE status='enabled'"):
        rule_is_valid(conn, rule, ids)


def refresh_rules(conn):
    """A broken optional rule must never roll back a manual target or device revocation."""
    global ready
    if not ready:
        return
    conn.execute("SAVEPOINT auto_safety")
    try:
        check_enabled(conn)
    except (sqlite3.Error, ValueError, KeyError, HTTPException):
        conn.execute("ROLLBACK TO auto_safety")
        ready = False
        LOG.exception("Automatic archiving disabled because authorization could not be verified.")
    finally:
        conn.execute("RELEASE auto_safety")


def hold_failed_rule(conn, op_id, version):
    op = required(conn, "knowledge_operations", op_id)
    if op["origin"] == "manual" or op["authority_version"] != version:
        return
    rule = required(conn, "auto_rules", op["origin"])
    if rule["status"] == "enabled" and op["status"] in ("failed", "uncertain"):
        suspend(conn, rule, False, "Write or verification incomplete. Check the original receipt before resuming.")


def enqueue(conn, ids, item, parts, rule):
    if not rule_is_valid(conn, rule, ids):
        return False
    target = required(conn, "knowledge_targets", rule["target"])
    match = json.loads(rule["match_kinds"] or "null")
    if match and not {p["kind"] for p in parts}.intersection(match):
        return False
    kinds = set(json.loads(rule["part_kinds"]))
    sensitive = set(json.loads(rule["sensitive"]))
    selected = {p["id"] for p in parts if p["kind"] in kinds}
    if item["clue"] and "clue" in sensitive:
        selected.add("clue:0")
    if not selected:
        return False
    bundle = knowledge.record_bundle(conn, "items", item["id"], 1, selected, include_tags="tags" in sensitive)
    _, operations = knowledge.queue_sends(conn, ids, [bundle], [target], device_id=rule["device"], origin=rule["id"])
    conn.execute("INSERT INTO auto_deliveries VALUES(?,?,?,?,?)",
                 (str(uuid4()), rule["id"], item["id"], operations[0], stamp()))
    conn.execute("UPDATE auto_rules SET enqueued=enqueued+1,updated=? WHERE id=?", (stamp(), rule["id"]))
    return True


def on_item_committed(conn, key, version):
    if not ready or version != 1:
        return False
    ids = knowledge._ids(conn)
    item = required(conn, "items", key)
    event = conn.execute("SELECT rowid FROM item_versions WHERE item_id=? AND version=1", (key,)).fetchone()
    if not event:
        return False
    captured = instant(item["captured_at"])
    if captured is None:
        return False
    rules = rows(conn, """SELECT * FROM auto_rules WHERE library=? AND instance=? AND status='enabled'
        AND source=? AND boundary<? AND enqueued<max_items ORDER BY created,id""",
        (ids["libraryId"], ids["serverInstanceId"], item["source"], event["rowid"]))
    if not rules:
        return False
    parts = rows(conn, "SELECT id,kind FROM item_parts WHERE item_id=? AND version=1", (key,))
    queued = False
    for rule in rules:
        # A rule failure cannot leave an orphan job, use quota, or roll back the actual capture.
        conn.execute("SAVEPOINT auto_delivery")
        try:
            authorized = instant(rule["authorized_at"])
            if authorized is None:
                suspend(conn, rule, False, "Cannot verify the approval time or time zone.")
            elif captured >= authorized:
                queued = enqueue(conn, ids, item, parts, rule) or queued
        except Exception:
            conn.execute("ROLLBACK TO auto_delivery")
            LOG.exception("Could not queue archive rule %s", rule["id"])
            suspend(conn, rule, False, "Some materials could not be queued. Check the originals and confirm again.")
        finally:
            conn.execute("RELEASE auto_delivery")
    return queued
