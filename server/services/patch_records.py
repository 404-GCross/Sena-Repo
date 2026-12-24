from __future__ import annotations

import json
from pathlib import Path

from config import load_config
from fastapi import HTTPException
from models.file_source import SteamPatchRoot
from services.file_source import (
    SourceUnavailable,
)
from services.patch_index import patch_identity, patch_index_lock, write_index_locked
from sqlalchemy import select
from sqlalchemy.ext.asyncio import AsyncSession


PATCH_ANALYSIS_MODES = {"auto", "manual"}


def get_patches_dir(config=None):
    if config is None:
        config = load_config()
    return Path(config.patch_dir or "/steam_patch")


def get_patch_index_dir(config=None):
    if config is None:
        config = load_config()
    return Path(config.data_path or "/data") / "steam_patch_index"


def normalize_analysis_mode(value: str | None, source_type: str = "local") -> str:
    normalized = (value or "").strip().lower()
    if normalized in PATCH_ANALYSIS_MODES:
        return normalized
    return "manual" if source_type == "openlist" else "auto"


async def patch_roots(session: AsyncSession) -> list[SteamPatchRoot]:
    result = await session.execute(select(SteamPatchRoot).order_by(SteamPatchRoot.id))
    roots = result.scalars().all()
    if roots:
        return roots
    config = load_config()
    default_dir = str(get_patches_dir(config))
    return [SteamPatchRoot(id=0, source_type="local", analysis_mode="auto", path=default_dir)]


def load_all_patches(patches_dir: Path) -> list[dict]:
    """Load ALL patches from patches.json, including those with null app_id."""
    idx_path = patches_dir / "patches.json"
    from services.patch_index import load_existing

    data = load_existing(idx_path)
    return normalize_patch_records(data['patches']) if data is not None else []


def normalize_patch_record(patch: dict) -> dict:
    item = dict(patch)
    item.pop("strip_components", None)
    item.pop("target_mode", None)
    source_type = str(item.get("source_type") or "local")
    item["source_type"] = source_type
    item["analysis_mode"] = normalize_analysis_mode(
        item.get("analysis_mode"),
        source_type,
    )
    return item


def normalize_patch_records(patches: list[dict]) -> list[dict]:
    return [normalize_patch_record(patch) for patch in patches]


_METADATA_RESET_KEEP_KEYS = (
    "manifest_sha256",
    "patch_dir",
    "target_dir",
    "manifest_status",
    "manifest_updated_at",
)


def merge_metadata_reset(
    existing_patches: list[dict], scanned: list[dict]
) -> list[dict]:
    """Rebuild metadata from the scan while keeping rules and locks."""
    existing_by_file = {p.get("file", ""): p for p in existing_patches}
    merged: list[dict] = []
    for item in scanned:
        old = existing_by_file.get(item["file"])
        if old is None:
            merged.append(item)
            continue
        if old.get("locked"):
            # Locked entries stay untouched, like every other scan mode.
            merged.append(old)
            continue
        fresh = dict(item)
        for key in _METADATA_RESET_KEEP_KEYS:
            if old.get(key) is not None:
                fresh[key] = old[key]
        merged.append(fresh)
    return merged


def patches_index_needs_autoscan(json_path: Path) -> bool:
    if not json_path.is_file():
        return True
    try:
        with open(json_path, "r", encoding="utf-8") as f:
            data = json.load(f)
    except Exception:
        return False
    for patch in normalize_patch_records(data.get("patches", [])):
        if patch.get("source_type") == "openlist" and not patch.get("size"):
            return True
    return False


def valid_app_id(value) -> bool:
    text = str(value or "").strip()
    return bool(text and text.lower() not in {"none", "null", "0"})


def make_patch_id(patch: dict) -> str:
    existing = str(patch.get("patch_id") or "").strip()
    if existing:
        return existing
    source_type = str(patch.get("source_type") or "local")
    path = str(patch.get("source_path") or patch.get("file") or patch.get("display_file") or "")
    return patch_identity(source_type, patch.get("source_id"), path)


def patch_display_file(patch: dict) -> str:
    value = patch.get("display_file") or patch.get("source_path") or patch.get("file") or ""
    return str(value)


def manifest_status(patch: dict) -> str:
    status = str(patch.get("manifest_status") or "").strip().lower()
    if status in {"confirmed", "pending", "error"}:
        return status
    return "pending"


def patch_lookup_matches(patch: dict, lookup_key: str) -> bool:
    if make_patch_id(patch) == lookup_key:
        return True
    if str(patch.get("lookup_key", "")) == lookup_key:
        return True
    if str(patch.get("app_id", "")) == lookup_key:
        return True
    if patch.get("file", "") == lookup_key:
        return True
    if patch.get("display_file", "") == lookup_key:
        return True
    if patch.get("source_path", "") == lookup_key:
        return True
    return False


def find_patch_entry(index_dir: Path, lookup_key: str, fallback_dir: Path | None = None) -> dict | None:
    for patch in load_all_patches(index_dir):
        if patch_lookup_matches(patch, lookup_key):
            return patch
    fallback = find_patch_fallback(fallback_dir, lookup_key) if fallback_dir else None
    if fallback:
        return {
            "app_id": lookup_key,
            "file": fallback.name,
            "source_type": "local",
            "analysis_mode": "auto",
            "source_path": str(fallback),
            "size": fallback.stat().st_size,
        }
    return None


def update_patch_record(
    index_dir: Path,
    lookup_key: str,
    values: dict,
    file_hint: str | None = None,
    *, expected: dict | None = None,
) -> dict:
    json_path = index_dir / "patches.json"
    try:
        with patch_index_lock(json_path):
            return _edit_patch_locked(json_path, lookup_key, values, file_hint, expected)
    except SourceUnavailable as exc:
        raise HTTPException(409, str(exc)) from None


def _edit_patch_locked(json_path, lookup_key, values, file_hint, expected):
    if not json_path.is_file():
        raise HTTPException(status_code=404, detail="patches.json not found")
    try:
        with open(json_path, "r", encoding="utf-8") as f:
            data = json.load(f)
    except Exception:
        raise HTTPException(status_code=400, detail="patches.json 格式错误")

    patches = data.get("patches", [])
    for patch in patches:
        matched = patch_lookup_matches(patch, lookup_key)
        if not matched and file_hint and patch.get("file", "") == file_hint:
            matched = True
        if not matched:
            continue
        if expected is not None and normalize_patch_record(patch) != expected:
            raise HTTPException(409, "分析期间补丁配置已变化，请刷新")
        if not patch.get("patch_id"):
            patch["patch_id"] = make_patch_id(patch)
        for key, value in values.items():
            if value is None:
                continue
            if key == "app_id" and value != "":
                patch[key] = int(value) if str(value).isdigit() else value
            elif key != "app_id":
                patch[key] = value
        normalized = normalize_patch_record(patch)
        patch.clear()
        patch.update(normalized)
        write_index_locked(json_path, data)
        return patch

    raise HTTPException(status_code=404, detail=f"未找到补丁: {lookup_key}")


async def local_patch_file_from_entry(
    entry: dict,
    patches_dir: Path,
    session: AsyncSession,
) -> Path | None:
    roots = await patch_roots(session)
    allowed_roots = [patches_dir.resolve()]
    for root in roots:
        if root.source_type == "local":
            allowed_roots.append(Path(root.path).resolve())

    for raw in (entry.get("source_path"), entry.get("file")):
        if not raw:
            continue
        candidate = Path(str(raw))
        if not candidate.is_absolute():
            candidate = patches_dir / candidate
        try:
            resolved = candidate.resolve()
        except OSError:
            continue
        if not resolved.is_file():
            continue
        for root in allowed_roots:
            try:
                resolved.relative_to(root)
                return resolved
            except ValueError:
                continue
    return None


def patch_in_root(entry, root, default_dir):
    if (entry.get("source_type") or "local") != root.source_type:
        return False
    location = entry.get("source_path") or entry["file"]
    if root.source_type == "openlist":
        from pathlib import PurePosixPath

        if entry.get("source_id") != root.source_id:
            return False
        return PurePosixPath(
            location.removeprefix(f"openlist://{root.source_id}")
        ).is_relative_to(root.path)
    return (default_dir / location).is_relative_to(Path(root.path))


def nextmoe_mode_enabled() -> bool:
    config = load_config()
    enabled = [
        str(source).strip().lower()
        for source in (config.scrapers.enabled_scrapers or [])
    ]
    return enabled == ["nextmoe"]


def find_patch_fallback(patches_dir: Path, app_id: str) -> Path | None:
    # Only use basename of app_id to prevent path traversal
    safe_name = Path(app_id.replace("\\", "/")).name
    if not safe_name or safe_name in (".", ".."):
        return None
    for ext in (".zip", ".rar", ".7z", ".tar", ".gz"):
        candidate = patches_dir / f"{safe_name}{ext}"
        if candidate.is_file():
            return candidate
    app_dir = patches_dir / safe_name
    if app_dir.is_dir():
        for ext in (".zip", ".rar", ".7z"):
            for f in app_dir.iterdir():
                if f.is_file() and f.suffix.lower() == ext:
                    return f
    return None
