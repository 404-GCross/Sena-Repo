from __future__ import annotations

import os
import re
import secrets
import tempfile
from contextlib import contextmanager
from datetime import datetime, timezone
from pathlib import Path
from typing import Any

KIND = "sena_backup"
SCHEMA_VERSION = 5
JSON_NAME = "backup.json"
MEDIA_KINDS = ("covers", "backgrounds", "avatars")
# Media file names are content hashes produced by this module; anything else is
# rejected so a crafted archive cannot write outside the media directory.
MEDIA_KEY_RE = re.compile(
    r"^[A-Za-z0-9_-]{8,64}\.(?:jpg|jpeg|png|gif|webp)$", re.IGNORECASE
)
SCOPE_ALL = "all"
SCOPE_PATCH = "patch"
SCOPE_LIBRARY = "library"
EXPORT_SCOPES = (SCOPE_ALL, SCOPE_LIBRARY, SCOPE_PATCH)
MODE_MERGE = "merge"
MODE_REPLACE = "replace"
MEDIA_SKIP = "skip"
MEDIA_OVERWRITE = "overwrite"

ENTRY_SOURCES = ("library", "manual", "metadata")
LIBRARY_SECTIONS = (
    "roots",
    "games",
    "versions",
    "tags",
    "game_tags",
    "platform_categories",
    "companies",
    "ignore_list",
)


def _has_library_section(library: dict[str, Any]) -> bool:
    """Patch-only archives carry file sources but no library sections."""
    return any(key in library for key in LIBRARY_SECTIONS)


def utc_timestamp() -> str:
    return datetime.now(timezone.utc).strftime("%Y%m%d-%H%M%S")


def utc_iso() -> str:
    return datetime.now(timezone.utc).replace(microsecond=0).isoformat().replace("+00:00", "Z")


def _iso(value: datetime | None) -> str | None:
    if value is None:
        return None
    if value.tzinfo is not None:
        value = value.astimezone(timezone.utc).replace(tzinfo=None)
    return value.replace(microsecond=0).isoformat() + "Z"


def _parse_dt(value: Any) -> datetime | None:
    if not value:
        return None
    text = str(value).strip()
    try:
        parsed = datetime.fromisoformat(text.replace("Z", "+00:00"))
    except ValueError:
        return None
    if parsed.tzinfo is not None:
        parsed = parsed.astimezone(timezone.utc).replace(tzinfo=None)
    return parsed


def _basename(value: Any) -> str | None:
    text = str(value or "").replace("\\", "/").strip()
    if not text:
        return None
    return text.rsplit("/", 1)[-1] or None


def private_directory(path: Path) -> Path:
    path.mkdir(mode=0o700, parents=True, exist_ok=True)
    if os.name == "posix":
        fd = os.open(path, os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW)
        try:
            os.fchmod(fd, 0o700)
        finally:
            os.close(fd)
    return path


def backups_root(config) -> Path:
    return private_directory(Path(config.data_path or "/data") / "backups")


def backup_dir(config) -> Path:
    return private_directory(backups_root(config) / "sena-backup")


@contextmanager
def staged_backup(destination: Path):
    destination.parent.mkdir(parents=True, exist_ok=True)
    with tempfile.NamedTemporaryFile(dir=destination.parent, prefix=".sena-backup-", delete=False) as tmp:
        path = Path(tmp.name)
    try:
        yield path
        path.replace(destination)
    finally:
        path.unlink(missing_ok=True)


def backup_file_name(suffix: str, scope: str = SCOPE_ALL) -> str:
    """Unique backup file name; the random tail avoids same-second collisions."""
    return f"sena-backup-{utc_timestamp()}-{scope}-{secrets.token_hex(3)}{suffix}"


def new_backup_path(config, suffix: str, scope: str = SCOPE_ALL) -> Path:
    return backup_dir(config) / backup_file_name(suffix, scope)


def media_dirs(config) -> dict[str, Path]:
    return {
        "covers": Path(config.covers_path),
        "backgrounds": Path(config.backgrounds_path),
        "avatars": Path(config.data_path or "/data") / "avatars",
    }
