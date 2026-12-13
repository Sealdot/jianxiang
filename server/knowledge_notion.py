"""Notion adapter for the 2026-12-01 API: fixed origin, pinned version, staged
uploads and read-back verification.

Only https://api.notion.com is ever contacted. Redirects are never followed, so
the integration bearer token cannot leak to another origin. Temporary download
URLs returned by Notion are fetched without credentials, restricted to Notion's
published file hosts, read with a hard byte bound, and are never logged or
persisted. Secrets never reach argv or SQLite — callers supply a token string
resolved by knowledge.py's credential store.

Tests inject `transport=` — a callable(method, path, headers, body) ->
(status, headers, bytes). There is deliberately no endpoint override: the
adapter has no switch that could point the product at an arbitrary address.
"""

from __future__ import annotations

import hashlib
import json
import re
import secrets
import time
import urllib.error
import urllib.request
from urllib.parse import urlsplit

BASE = "https://api.notion.com/v1"
NOTION_VERSION = "2026-12-01"
HOST = "api.notion.com"
RICH_TEXT_LIMIT = 2000        # Notion rich_text segment cap in UTF-16 units
RICH_TEXT_ELEMENTS = 100      # max elements per rich_text array
CHILDREN_LIMIT = 100          # max block children per request
SINGLE_UPLOAD_LIMIT = 20 * 1024 * 1024   # single-part file_upload ceiling (R2 §4.3)
PART_SIZE = 10 * 1024 * 1024
READBACK_LIMIT = 100 * 1024 * 1024        # hard cap when downloading an attachment back
# Temporary download hosts published by Notion for uploaded files.
DOWNLOAD_HOST_SUFFIXES = (".amazonaws.com", ".notion.so", ".notion.site")
_URL = re.compile(r"https?://\S+")
_MIME = re.compile(r"^[a-zA-Z0-9][a-zA-Z0-9.+-]*/[a-zA-Z0-9][a-zA-Z0-9.+-]*$")
_FILENAME_BAD = re.compile(r'["\r\n\\;]')
TIMEOUT = 30


class NotionError(Exception):
    """Failure with the endpoint stage and reason; never carries URLs/tokens.

    `committed` carries a 503's additional_data.committed_resource_id (and a
    PATCH's committed_child_ids) so callers can recover a write whose response
    was lost instead of retrying blindly."""

    def __init__(self, stage: str, status: int, reason: str, committed=None):
        self.stage = stage
        self.status = status
        self.committed = committed or {}
        super().__init__(reason)

    @property
    def code(self) -> str:
        return f"notion_{self.stage}_{self.status or 'connect'}"


def _stage(path: str) -> str:
    return path.strip("/").split("/")[0] or "api"


def _clean(reason: str) -> str:
    return _URL.sub("<url>", str(reason))[:200]


class _NoRedirect(urllib.request.HTTPRedirectHandler):
    """Never re-send an Authorization-bearing request to a redirect target."""

    def redirect_request(self, req, fp, code, msg, headers, newurl):
        return None


def http_transport(method: str, path: str, headers: dict, body):
    """Pinned transport: https to api.notion.com only, no redirects."""
    url = BASE + path
    parts = urlsplit(url)
    if parts.scheme != "https" or parts.hostname != HOST:
        raise NotionError(_stage(path), 0, "Unexpected archive redirect.")
    request = urllib.request.Request(url, data=body, method=method, headers=headers)
    opener = urllib.request.build_opener(_NoRedirect)
    try:
        with opener.open(request, timeout=TIMEOUT) as response:
            return response.status, dict(response.headers), response.read()
    except urllib.error.HTTPError as error:
        return error.code, dict(error.headers or {}), error.read()
    except (urllib.error.URLError, OSError) as error:
        raise NotionError("connect", 0, "Cannot connect to Notion: " + _clean(error))


def _utf16_len(text: str) -> int:
    return len(text.encode("utf-16-le", "surrogatepass")) // 2


def chunk_text(text: str, limit: int = RICH_TEXT_LIMIT):
    parts, units = [], 0
    for char in text:
        length = 2 if ord(char) > 0xffff else 1
        if units + length > limit:
            yield "".join(parts)
            parts, units = [], 0
        parts.append(char)
        units += length
    if parts or not text:
        yield "".join(parts)


def rich_text(text: str):
    chunks = list(chunk_text(text))
    if len(chunks) > RICH_TEXT_ELEMENTS:
        raise NotionError("prepare", 422, "A selected property exceeds the Notion text limit.")
    return [{"type": "text", "text": {"content": piece}} for piece in chunks]


def paragraphs(text: str):
    chunks = list(chunk_text(text))
    return [{"object": "block", "type": "paragraph", "paragraph": {
        "rich_text": [{"type": "text", "text": {"content": piece}}
                      for piece in chunks[start:start + RICH_TEXT_ELEMENTS]]}}
            for start in range(0, len(chunks), RICH_TEXT_ELEMENTS)]


def paragraph(text: str):
    return {
        "object": "block",
        "type": "paragraph",
        "paragraph": {"rich_text": rich_text(text)},
    }


def heading(level: int, text: str):
    kind = f"heading_{level}"
    return {"object": "block", "type": kind, kind: {"rich_text": rich_text(text)}}


def safe_filename(filename: str) -> str:
    """A multipart Content-Disposition filename cannot carry quotes, CR/LF,
    semicolons or backslashes without breaking the header or confusing the
    receiver."""
    cleaned = _FILENAME_BAD.sub("_", (filename or "").strip())
    return cleaned[:180] or "original"


def safe_mime(mime: str) -> str:
    return mime if _MIME.match(mime or "") else "application/octet-stream"


def _multipart(filename: str, mime: str, data: bytes, number=None):
    boundary = "jx" + secrets.token_hex(16)
    head = (
        f"--{boundary}\r\n"
        f'Content-Disposition: form-data; name="file"; filename="{safe_filename(filename)}"\r\n'
        f"Content-Type: {safe_mime(mime)}\r\n\r\n"
    ).encode()
    tail = f"\r\n--{boundary}--\r\n".encode()
    if number is not None:
        head = (f'--{boundary}\r\nContent-Disposition: form-data; name="part_number"\r\n\r\n{number}\r\n').encode() + head
    return head + data + tail, f"multipart/form-data; boundary={boundary}"


class NotionClient:
    def __init__(self, token: str, transport=None, download=None):
        if not token:
            raise NotionError("auth", 0, "Configure the Notion integration credential.")
        self._token = token
        self._transport = transport or http_transport
        # Injectable fetcher for read-back bytes — the host allowlist above is
        # still enforced on the URL before this callable ever runs.
        self._download = download or self._fetch

    def _call(self, method: str, path: str, payload=None, raw=None, mime=None):
        headers = {
            "Authorization": "Bearer " + self._token,
            "Notion-Version": NOTION_VERSION,
        }
        body = None
        if raw is not None:
            headers["Content-Type"] = mime or "application/octet-stream"
            body = raw
        elif payload is not None:
            headers["Content-Type"] = "application/json"
            body = json.dumps(payload, ensure_ascii=False).encode()
        for attempt in range(3):
            status, response_headers, data = self._transport(method, path, headers, body)
            if status != 429 or attempt == 2:
                break
            delay = next((v for k, v in response_headers.items() if k.lower() == "retry-after"), "1")
            try:
                retry_after = int(delay)
            except (TypeError, ValueError):
                break
            if not 0 <= retry_after <= 30:
                break
            time.sleep(retry_after)
        try:
            result = json.loads(data) if data else {}
        except ValueError:
            result = {}
        if status >= 300:
            committed = {}
            extra = result.get("additional_data") or {}
            if extra.get("committed_resource_id"):
                committed["resource_id"] = extra["committed_resource_id"]
            if extra.get("committed_child_ids"):
                committed["child_ids"] = list(extra["committed_child_ids"])
            reason = result.get("message") or f"HTTP {status}"
            raise NotionError(_stage(path), status, _clean(reason), committed)
        return result

    # --- authorization / mapping probes -------------------------------------

    def verify(self):
        """GET /users/me: proves the token and names the workspace/bot."""
        return self._call("GET", "/users/me")

    def data_source(self, data_source_id: str):
        return self._call("GET", f"/data_sources/{data_source_id}")

    def query_marker(self, data_source_id: str, prop: str, marker: str):
        return self._call(
            "POST",
            f"/data_sources/{data_source_id}/query",
            {
                "filter": {
                    "property": prop,
                    "rich_text": {"equals": marker},
                },
                "page_size": 3,
            },
        )

    def query_title(self, data_source_id: str, prop: str, title: str):
        return self._call(
            "POST",
            f"/data_sources/{data_source_id}/query",
            {
                "filter": {
                    "property": prop,
                    "title": {"equals": title},
                },
                "page_size": 3,
            },
        )

    # --- pages and blocks ----------------------------------------------------

    def create_page(self, body: dict):
        return self._call("POST", "/pages", body)

    def retrieve_page(self, page_id: str):
        return self._call("GET", f"/pages/{page_id}")

    def block_children(self, block_id: str, cursor: str | None = None):
        path = f"/blocks/{block_id}/children?page_size=100"
        if cursor:
            path += "&start_cursor=" + cursor
        return self._call("GET", path)

    def all_children(self, block_id: str):
        out, cursor, seen = [], None, set()
        while True:
            page = self.block_children(block_id, cursor)
            out += page.get("results", [])
            if not page.get("has_more"):
                return out
            cursor = page.get("next_cursor")
            if not cursor or cursor in seen or len(out) > CHILDREN_LIMIT:
                raise NotionError("readback", 409, "Page structure changed. Verify the archive.")
            seen.add(cursor)

    def append_children(self, block_id: str, children: list):
        if len(children) > CHILDREN_LIMIT:
            raise NotionError("prepare", 0, "Append at most 100 blocks at a time.")
        return self._call("PATCH", f"/blocks/{block_id}/children", {"children": children})

    # --- file uploads ---------------------------------------------------------

    def file_upload_create(self, filename: str, mime: str, parts: int = 1):
        params = {"mode": "single_part" if parts == 1 else "multi_part",
                  "filename": safe_filename(filename), "content_type": safe_mime(mime)}
        if parts > 1:
            params["number_of_parts"] = parts
        return self._call("POST", "/file_uploads", params)

    def file_upload_send(self, upload_id, data, filename, mime, number=None):
        body, content_type = _multipart(filename, mime, data, number)
        return self._call("POST", f"/file_uploads/{upload_id}/send", raw=body, mime=content_type)

    def complete_upload(self, upload_id):
        return self._call("POST", f"/file_uploads/{upload_id}/complete", {})

    def retrieve_file_upload(self, upload_id: str):
        return self._call("GET", f"/file_uploads/{upload_id}")

    # --- guarded temporary download readback ---------------------------------

    @staticmethod
    def file_url(upload: dict) -> str:
        """Where the uploaded bytes can be read back: file_uploads/{id} exposes
        file.url once attached, and a page file block shows file.url."""
        f = (upload or {}).get("file") or {}
        return f.get("url") or ""

    def readback_file(self, url: str, max_bytes: int, expect_size: int | None = None):
        """Fetch a temporary download URL without credentials and with a hard
        byte bound; returns (sha256, bytes_read). The URL itself is never
        logged or stored; only https URLs on Notion's published file hosts are
        fetched, and redirects are not followed."""
        parts = urlsplit(url or "")
        host = parts.hostname or ""
        allowed = (
            parts.scheme == "https"
            and parts.port in (None, 443) and not (parts.username or parts.password)
            and any(host == h.lstrip(".") or host.endswith(h) for h in DOWNLOAD_HOST_SUFFIXES)
        )
        if not allowed:
            raise NotionError("readback", 0, "Download host differs from the approved destination.")
        cap = min(max_bytes, READBACK_LIMIT)
        digest = hashlib.sha256()
        total = 0
        try:
            for chunk in self._download(url):
                total += len(chunk)
                if total > cap:
                    raise NotionError("readback", 0, "The retrieved file exceeds the expected size.")
                digest.update(chunk)
        except NotionError:
            raise
        except (urllib.error.URLError, OSError, urllib.error.HTTPError) as error:
            raise NotionError("readback", 0, "Could not verify the original: " + _clean(error))
        if expect_size is not None and total != expect_size:
            raise NotionError("readback", 0, "Retrieved file size differs from the selected original.")
        return digest.hexdigest(), total

    @staticmethod
    def _fetch(url: str):
        """Credentialless, redirect-free streaming fetch of an allowed URL."""
        request = urllib.request.Request(url, method="GET")
        opener = urllib.request.build_opener(_NoRedirect)
        with opener.open(request, timeout=TIMEOUT) as response:
            while True:
                chunk = response.read(65536)
                if not chunk:
                    return
                yield chunk
