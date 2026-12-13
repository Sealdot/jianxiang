"""Current authority for a frozen outbound operation, independent of the target executor."""
import json
import time

from fastapi import HTTPException

from .schema import identity
from .content import stamp

MISSING = "This older job lacks a verified requester. Check your selection and renew access."
REVOKED = "The requesting device lost access. Check your selection and renew access."


def active(conn, device):
    return bool(device and conn.execute(
        "SELECT 1 FROM devices WHERE id=? AND revoked=0 AND expires>?", (device, time.time())
    ).fetchone())


def target_roles(conn, target, ids):
    cfg = json.loads(target["config"])
    registrar = cfg.get("device")
    if not active(conn, registrar):
        raise HTTPException(409, "The registering device lost access. Authorize this destination again.")
    if target["kind"] == "notion":
        cred = conn.execute("SELECT * FROM knowledge_credentials WHERE id=?", (cfg.get("credential"),)).fetchone()
        if (not cred or cred["device"] != registrar or cred["library"] != ids["libraryId"]
                or cred["instance"] != ids["serverInstanceId"] or cred["bot_id"] != cfg.get("bot_id")):
            raise HTTPException(409, "Credential registration, library or integration mismatch.")
        return registrar, ""
    return registrar, registrar


def check(conn, op, target=None):
    ids = identity(conn)
    target = target or conn.execute("SELECT * FROM knowledge_targets WHERE id=?", (op["target"],)).fetchone()
    if (not target or target["status"] != "active" or target["revision"] != op["target_revision"]
            or op["library"] != ids["libraryId"] or op["instance"] != ids["serverInstanceId"]):
        raise HTTPException(409, "The destination, library or authorization changed. Refresh the preview.")
    if not op["requester_device"]:
        raise HTTPException(409, MISSING)
    if not active(conn, op["requester_device"]):
        raise HTTPException(409, REVOKED)
    registrar, executor = target_roles(conn, target, ids)
    if op["registrar_device"] != registrar or op["executor_device"] != executor:
        raise HTTPException(409, "The registering or executing device changed. Select a destination again.")
    if op["origin"] != "manual":
        from .auto_archive import ensure_ready, instant
        ensure_ready()
        rule = conn.execute("""SELECT authorized_at FROM auto_rules WHERE id=? AND status='enabled' AND device=?
            AND library=? AND instance=? AND target=? AND target_revision=?""",
            (op["origin"], op["requester_device"], op["library"], op["instance"], op["target"], op["target_revision"])).fetchone()
        if not rule:
            raise HTTPException(409, "Automatic archive permissions were paused, revoked or changed.")
        if instant(rule["authorized_at"]) is None:
            raise HTTPException(409, "Cannot verify the approval time or time zone.")
    return target


def could_have_published(op):
    return bool(op["remote_ref"]) or op["phase"] in (
        "creating", "created", "verifying", "located", "appending", "reconciling", "verified",
    )


def record_grant(conn, operation, reason):
    conn.execute("""INSERT OR IGNORE INTO knowledge_grants(operation,version,requester,registrar,executor,reason,confirmed_at)
        SELECT id,authority_version,requester_device,registrar_device,executor_device,?,? FROM knowledge_operations WHERE id=?""",
        (reason, stamp(), operation))


def revoke_pending(conn, device):
    # Keep proofs, manifests, original files and dedup keys. A low-level response arriving
    # after revocation must never reopen a task or erase uncertainty about a completed write.
    conn.execute("""UPDATE knowledge_operations SET status=CASE
        WHEN remote_ref IS NOT NULL OR phase IN ('creating','created','verifying','located','appending','reconciling','verified')
          OR (executor_device<>'' AND status='running') THEN 'uncertain' ELSE 'failed' END,
        detail=CASE WHEN requester_device=? THEN ? ELSE 'Registering or executing device lost access' END,
        updated=? WHERE (requester_device=? OR registrar_device=? OR executor_device=?) AND status IN ('pending','running')""",
        (device, REVOKED, stamp(), device, device, device))
