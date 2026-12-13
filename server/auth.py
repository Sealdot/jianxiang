import hashlib
import hmac
import os
import secrets
import time
from datetime import datetime, timezone
from uuid import uuid4

from fastapi import APIRouter, HTTPException, Request, Response
from pydantic import BaseModel, Field
from . import config
from .schema import identity
from .knowledge_authority import revoke_pending
from .store import db

router = APIRouter()
failures = {}


def owner_key():
    configured = os.getenv("JX_OWNER_KEY") or os.getenv("JX_LAN_KEY")
    if configured:
        return configured
    path = config.DATA / "pairing-key"
    if not path.exists():
        config.DATA.mkdir(mode=0o700, parents=True, exist_ok=True)
        tmp = path.with_name(".owner-" + secrets.token_hex(8))
        try:
            with open(tmp, "x", opener=lambda p, f: os.open(p, f, 0o600)) as out:
                out.write(secrets.token_urlsafe(28))
            try:
                os.link(tmp, path)
            except FileExistsError:
                pass
        finally:
            tmp.unlink(missing_ok=True)
    return path.read_text().strip()


def digest(value):
    return hashlib.sha256(value.encode()).hexdigest()


def device(request):
    token = request.headers.get("authorization", "").removeprefix(
        "Bearer "
    ) or request.cookies.get("jx_device", "")
    if not token:
        return None
    with db() as conn:
        return conn.execute(
            "SELECT id FROM devices WHERE secret_hash=? AND revoked=0 AND expires>?",
            (digest(token), time.time()),
        ).fetchone()


class Pair(BaseModel):
    key: str = Field(min_length=1, max_length=512)
    name: str = Field(default="Web browser", min_length=1, max_length=80)


@router.post("/api/pair")
def pair(body: Pair, request: Request, response: Response):
    host = request.client.host if request.client else ""
    now = time.time()
    window, count = failures.get(host, (now, 0))
    if now - window >= 60:
        window, count = now, 0
    if count >= 10:
        raise HTTPException(429, "Please try again later.", headers={"Retry-After": "60"})
    if not hmac.compare_digest(owner_key().encode(), body.key.encode()):
        failures[host] = (window, count + 1)
        raise HTTPException(403, "Incorrect pairing code.")
    failures.pop(host, None)
    token = secrets.token_urlsafe(32)
    key = str(uuid4())
    with db(write=True) as conn:
        conn.execute(
            "INSERT INTO devices(id,name,secret_hash,created,expires) VALUES(?,?,?,?,?)",
            (
                key,
                body.name,
                digest(token),
                datetime.now(timezone.utc).isoformat(),
                now + 90 * 86400,
            ),
        )
        ids = identity(conn)
    response.set_cookie(
        "jx_device",
        token,
        httponly=True,
        secure=config.PROFILE == "production",
        samesite="strict",
        max_age=90 * 86400,
    )
    return {"paired": True, "deviceId": key, "token": token, **ids}


@router.get("/api/devices")
def devices():
    with db() as conn:
        return [
            dict(r)
            for r in conn.execute(
                "SELECT id,name,created,revoked FROM devices ORDER BY created DESC"
            )
        ]


@router.delete("/api/devices/{key}")
def revoke(key: str):
    with db(write=True) as conn:
        if not conn.execute("UPDATE devices SET revoked=1 WHERE id=?", (key,)).rowcount:
            raise HTTPException(404, "Device not found.")
        revoke_pending(conn, key)
        from .auto_archive import refresh_rules
        refresh_rules(conn)
    return {"revoked": True}
