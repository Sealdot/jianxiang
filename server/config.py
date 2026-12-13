"""Validated profiles. Personal and production data require a paired device."""

import os
from pathlib import Path
from urllib.parse import urlsplit
from .storage_privacy import protect_new_files, warn_permissions

ROOT = Path(__file__).resolve().parents[1]
PROFILE = os.getenv("JX_PROFILE", "local")
DATA = Path(os.getenv("JX_DATA", ROOT / ".data")).expanduser().resolve()
BACKUPS = (
    Path(os.getenv("JX_BACKUPS", DATA.parent / (DATA.name + "-backups")))
    .expanduser()
    .resolve()
)
PUBLIC = os.getenv("JX_PUBLIC_URL", "")
MODEL_MODE = os.getenv(
    "JX_MODEL_PROVIDER", "mock" if PROFILE != "production" else "http"
)
MODEL = os.getenv("JX_MODEL_NAME", "local-example" if MODEL_MODE == "mock" else "")
ENDPOINT = os.getenv("JX_MODEL_ENDPOINT", "")
TIMEOUT = float(os.getenv("JX_TASK_TIMEOUT", "15"))
MOCK_ORIGIN = os.getenv("JX_FIXTURE_ORIGIN", "").rstrip("/")
PURCHASE = os.getenv(
    "JX_BOOK_SEARCH_URL",
    "https://search.douban.com/book/subject_search?search_text={title}",
)


def validate():
    if PROFILE not in {"local", "demo", "test", "production"} or MODEL_MODE not in {
        "http",
        "mock",
        "off",
    }:
        raise ValueError("Check JX_PROFILE and JX_MODEL_PROVIDER.")
    if (
        os.getenv("JX_STORAGE", "filesystem") != "filesystem"
        or not 0.2 <= TIMEOUT <= 120
    ):
        raise ValueError("Use filesystem storage and a timeout between 0.2 and 120 seconds.")
    if MOCK_ORIGIN and (
        PROFILE != "test" or urlsplit(MOCK_ORIGIN).hostname != "127.0.0.1"
    ):
        raise ValueError("Only isolated tests may use a local fixture site.")
    if PROFILE == "production":
        if not PUBLIC.startswith("https://") or not urlsplit(PUBLIC).hostname:
            raise ValueError("Set JX_PUBLIC_URL to an HTTPS URL for production.")
        if (
            MODEL_MODE == "mock"
            or not os.getenv("JX_DATA")
            or not os.getenv("JX_BACKUPS")
        ):
            raise ValueError("Configure persistent data, backups and a live model or explicitly set off")
        if len(os.getenv("JX_OWNER_KEY", "")) < 24:
            raise ValueError("Set JX_OWNER_KEY to at least 24 characters for production.")
    if MODEL_MODE == "http":
        dest = urlsplit(ENDPOINT)
        if (
            not dest.hostname
            or dest.username
            or dest.password
            or dest.fragment
            or dest.query
            or not (
                dest.scheme == "https"
                or (
                    PROFILE == "test"
                    and dest.scheme == "http"
                    and dest.hostname == "127.0.0.1"
                )
            )
            or not MODEL
            or not os.getenv("JX_MODEL_KEY")
        ):
            raise ValueError("Configure JX_MODEL_ENDPOINT, JX_MODEL_NAME and JX_MODEL_KEY.")
    if urlsplit(PURCHASE).scheme != "https" or "{title}" not in PURCHASE:
        raise ValueError("Use an HTTPS book search URL containing {title}.")
    if DATA == BACKUPS or DATA in BACKUPS.parents or BACKUPS in DATA.parents:
        raise ValueError("Keep the library and backup directories separate.")
    protect_new_files()
    warn_permissions(DATA, "Library directory")
    if not (DATA / "files").is_symlink():
        warn_permissions(DATA / "files", "Originals directory")
    warn_permissions(BACKUPS, "Backup directory")
    warn_permissions(DATA / "library.sqlite3", "Existing database (SQLite journal files inherit its permissions)")
