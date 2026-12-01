"""Steam patch injection API - PC client feature."""
from __future__ import annotations

import asyncio, hashlib, json, logging, re, shutil, subprocess, tempfile, threading, time, zipfile
from copy import deepcopy
from datetime import datetime, timezone
from pathlib import Path
from typing import Annotated

from fastapi import APIRouter, Depends, HTTPException, Query, Request
from fastapi.responses import FileResponse
from fastapi.routing import APIRoute
from pydantic import BaseModel, Field, field_validator
from sqlalchemy import select
from sqlalchemy.ext.asyncio import AsyncSession

from config import load_config
from database import get_session
from models.user import User
from models.file_source import FileSource, SteamPatchRoot
from api.auth import get_current_user, require_admin, require_request_session
from api.download import build_signed_patch_url, patch_download_ttl, verify_patch_download_signature, signed_download_session
from services.file_source import SourceUnavailable, adapter_from_source, normalize_base_url, normalize_remote_path
from utils.log_redaction import redact_exception
from services.task_stop import TaskStopped, checkpoint, run_id, signal_stop, stop_scope
from utils.secrets import encrypt_secret
from scan_patches import patch_index_lock, write_index_locked
from services.steam_names import (
    MAX_APP_ID, MAX_BATCH_IDS, MAX_BODY_BYTES,
    SteamNameResolver, SteamNamesLimited, SteamNamesUnavailable,
)

logger = logging.getLogger(__name__)

router = APIRouter(prefix="/api/steam", tags=["steam-patch"])

PATCH_ANALYSIS_MODES = {"auto", "manual"}


def _get_patches_dir(config=None):
    if config is None:
        config = load_config()
    return Path(config.patch_dir or "/steam_patch")


def _get_patch_index_dir(config=None):
    if config is None:
        config = load_config()
    return Path(config.data_path or "/data") / "steam_patch_index"


def _normalize_analysis_mode(value: str | None, source_type: str = "local") -> str:
    normalized = (value or "").strip().lower()
    if normalized in PATCH_ANALYSIS_MODES:
        return normalized
    return "manual" if source_type == "openlist" else "auto"


async def _patch_roots(session: AsyncSession) -> list[SteamPatchRoot]:
    result = await session.execute(select(SteamPatchRoot).order_by(SteamPatchRoot.id))
    roots = result.scalars().all()
    if roots:
        return roots
    config = load_config()
    default_dir = str(_get_patches_dir(config))
    return [SteamPatchRoot(id=0, source_type="local", analysis_mode="auto", path=default_dir)]


class PatchRootCreate(BaseModel):
    path: str = Field(min_length=1, max_length=1024)
    source_type: str = "local"
    source_id: int | None = None
    source_name: str | None = None
    analysis_mode: str | None = None
    base_url: str | None = None
    username: str | None = None
    password: str | None = None


class PatchRootOut(BaseModel):
    id: int
    path: str
    source_type: str = "local"
    source_id: int | None = None
    source_name: str | None = None
    analysis_mode: str = "auto"

    model_config = {"from_attributes": True}


@router.get("/patch-roots", response_model=list[PatchRootOut])
async def list_patch_roots(user: User = Depends(require_admin), session: AsyncSession = Depends(get_session)):
    return await _patch_roots(session)


@router.post("/patch-roots", response_model=PatchRootOut, status_code=201)
async def add_patch_root(
    body: PatchRootCreate,
    user: User = Depends(require_admin),
    session: AsyncSession = Depends(get_session),
):
    source_type = body.source_type if body.source_type in {"local", "openlist"} else "local"
    analysis_mode = _normalize_analysis_mode(body.analysis_mode, source_type)
    source_id = body.source_id
    source_name = body.source_name
    path = body.path if source_type == "local" else normalize_remote_path(body.path)
    if source_type == "openlist":
        source = None
        if source_id:
            result = await session.execute(select(FileSource).where(FileSource.id == source_id))
            source = result.scalar_one_or_none()
            if source is None:
                raise HTTPException(status_code=404, detail="OpenList source not found")
        else:
            if not body.base_url:
                raise HTTPException(status_code=400, detail="OpenList URL is required")
            source = FileSource(
                name=source_name or body.base_url,
                type="openlist",
                base_url=normalize_base_url(body.base_url),
                username=body.username,
                password=encrypt_secret(body.password),
            )
            session.add(source)
            await session.flush()
            source_id = source.id
        adapter = adapter_from_source(source, "openlist")
        if not await asyncio.to_thread(adapter.exists, path):
            raise HTTPException(status_code=404, detail="OpenList path not found")
        source_name = source.name
    root = SteamPatchRoot(
        source_type=source_type,
        source_id=source_id,
        source_name=source_name,
        analysis_mode=analysis_mode,
        path=path,
    )
    session.add(root)
    await session.commit()
    await session.refresh(root)
    logger.info(
        "Patch root added: id=%s type=%s path=%s",
        root.id,
        root.source_type,
        root.path,
    )
    return root


@router.put("/patch-roots/{root_id}", response_model=PatchRootOut)
async def update_patch_root(
    root_id: int,
    body: PatchRootCreate,
    user: User = Depends(require_admin),
    session: AsyncSession = Depends(get_session),
):
    result = await session.execute(select(SteamPatchRoot).where(SteamPatchRoot.id == root_id))
    root = result.scalar_one_or_none()
    if root is None:
        raise HTTPException(status_code=404, detail="Patch root not found")

    source_type = body.source_type if body.source_type in {"local", "openlist"} else "local"
    analysis_mode = _normalize_analysis_mode(body.analysis_mode, source_type)
    source_id = body.source_id
    source_name = body.source_name
    path = body.path if source_type == "local" else normalize_remote_path(body.path)
    if source_type == "openlist":
        source = None
        if source_id:
            result = await session.execute(select(FileSource).where(FileSource.id == source_id))
            source = result.scalar_one_or_none()
            if source is None:
                raise HTTPException(status_code=404, detail="OpenList source not found")
        else:
            if not body.base_url:
                raise HTTPException(status_code=400, detail="OpenList source must be selected first")
            source = FileSource(
                name=source_name or body.base_url,
                type="openlist",
                base_url=normalize_base_url(body.base_url),
                username=body.username,
                password=encrypt_secret(body.password),
            )
            session.add(source)
            await session.flush()
            source_id = source.id
        adapter = adapter_from_source(source, "openlist")
        if not await asyncio.to_thread(adapter.exists, path):
            raise HTTPException(status_code=404, detail="OpenList path not found")
        source_name = source.name

    root.source_type = source_type
    root.source_id = source_id
    root.source_name = source_name
    root.analysis_mode = analysis_mode
    root.path = path
    await session.commit()
    await session.refresh(root)
    logger.info(
        "Patch root updated: id=%s type=%s path=%s",
        root.id,
        root.source_type,
        root.path,
    )
    return root


@router.delete("/patch-roots/{root_id}")
async def delete_patch_root(root_id: int, user: User = Depends(require_admin), session: AsyncSession = Depends(get_session)):
    result = await session.execute(select(SteamPatchRoot).where(SteamPatchRoot.id == root_id))
    root = result.scalar_one_or_none()
    if root is None:
        raise HTTPException(status_code=404, detail="Patch root not found")
    root_id_value, root_path = root.id, root.path
    await session.delete(root)
    await session.commit()
    logger.info("Patch root removed: id=%s path=%s", root_id_value, root_path)
    return {"message": "Patch root removed"}


def _load_patches_index(patches_dir: Path) -> dict[str, dict] | None:
    """Load patches.json; returns dict keyed by app_id string (only for patches with valid app_id)."""
    idx_path = patches_dir / "patches.json"
    if not idx_path.is_file():
        return None
    try:
        with open(idx_path, "r", encoding="utf-8") as f:
            data = json.load(f)
        patches = data.get("patches", [])
        idx = {}
        for p in patches:
            aid = p.get("app_id")
            if aid is not None and str(aid) != "None" and aid != 0:
                idx[str(aid)] = p
        return idx
    except Exception as exc:
        logger.error("Failed to read patch index %s: %s", idx_path, redact_exception(exc))
        return None


def _load_all_patches(patches_dir: Path) -> list[dict]:
    """Load ALL patches from patches.json, including those with null app_id."""
    idx_path = patches_dir / "patches.json"
    from scan_patches import load_existing

    data = load_existing(idx_path)
    return _normalize_patch_records(data['patches']) if data is not None else []


def _normalize_patch_record(patch: dict) -> dict:
    item = dict(patch)
    item.pop("strip_components", None)
    item.pop("target_mode", None)
    source_type = str(item.get("source_type") or "local")
    item["source_type"] = source_type
    item["analysis_mode"] = _normalize_analysis_mode(
        item.get("analysis_mode"),
        source_type,
    )
    return item


def _normalize_patch_records(patches: list[dict]) -> list[dict]:
    return [_normalize_patch_record(patch) for patch in patches]


_METADATA_RESET_KEEP_KEYS = (
    "manifest_sha256",
    "patch_dir",
    "target_dir",
    "manifest_status",
    "manifest_updated_at",
)


def _merge_metadata_reset(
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


def _patches_index_needs_autoscan(json_path: Path) -> bool:
    if not json_path.is_file():
        return True
    try:
        with open(json_path, "r", encoding="utf-8") as f:
            data = json.load(f)
    except Exception:
        return False
    for patch in _normalize_patch_records(data.get("patches", [])):
        if patch.get("source_type") == "openlist" and not patch.get("size"):
            return True
    return False


# Patch-type keyword matching

DEFAULT_TYPE_KEYWORDS = {
    "translation": ["_Steam_Chinese_Patch"],
    "voice": ["_Steam_Voice_Patch"],
    "story": ["_Steam_Story_Patch"],
    "extra": ["_Steam_Extra_Patch"],
    "misc": [],
}


def _get_type_keywords_path(patches_dir: Path) -> Path:
    return patches_dir / "patch_type_keywords.json"


def _load_type_keywords(patches_dir: Path) -> dict[str, list[str]]:
    """Load patch_type_keywords.json; create with defaults if missing or unreadable."""
    kw_path = _get_type_keywords_path(patches_dir)
    if kw_path.is_file():
        try:
            with open(kw_path, "r", encoding="utf-8") as f:
                data = json.load(f)
            if isinstance(data, dict):
                return {k: v for k, v in data.items() if isinstance(v, list)}
        except Exception as exc:
            logger.warning(
                "Patch type keywords at %s are unreadable (%s), recreating defaults",
                kw_path,
                redact_exception(exc),
            )
    # Create with current defaults
    patches_dir.mkdir(parents=True, exist_ok=True)
    with open(kw_path, "w", encoding="utf-8") as f:
        json.dump(DEFAULT_TYPE_KEYWORDS, f, ensure_ascii=False, indent=2)
    return dict(DEFAULT_TYPE_KEYWORDS)


def _guess_type_by_keywords(filename: str, keywords: dict[str, list[str]]) -> str | None:
    """Match filename (case-insensitive) against keyword dict; return first matching type."""
    lower = filename.lower()
    for ptype, words in keywords.items():
        if ptype == "misc":
            continue
        for w in words:
            if w.lower() in lower:
                return ptype
    return None


def _save_type_keywords(patches_dir: Path, keywords: dict[str, list[str]]):
    patches_dir.mkdir(parents=True, exist_ok=True)
    with open(_get_type_keywords_path(patches_dir), "w", encoding="utf-8") as f:
        json.dump(keywords, f, ensure_ascii=False, indent=2)


_MAX_TREE_ENTRIES = 2500
_MAX_OPENLIST_TREE_SCAN_BYTES = 2 * 1024 * 1024 * 1024


def _valid_app_id(value) -> bool:
    text = str(value or "").strip()
    return bool(text and text.lower() not in {"none", "null", "0"})


def _make_patch_id(patch: dict) -> str:
    existing = str(patch.get("patch_id") or "").strip()
    if existing:
        return existing
    source_type = str(patch.get("source_type") or "local")
    source_id = str(patch.get("source_id") or "")
    path = str(patch.get("source_path") or patch.get("file") or patch.get("display_file") or "")
    identity = f"{source_type}|{source_id}|{path}"
    digest = hashlib.sha1(identity.encode("utf-8")).hexdigest()[:16]
    return f"sp_{digest}"


def _patch_display_file(patch: dict) -> str:
    value = patch.get("display_file") or patch.get("source_path") or patch.get("file") or ""
    return str(value)


def _patch_lookup_key(patch: dict) -> str:
    return _make_patch_id(patch)


def _manifest_status(patch: dict) -> str:
    status = str(patch.get("manifest_status") or "").strip().lower()
    if status in {"confirmed", "pending", "error"}:
        return status
    return "pending"


def _enrich_patch_record(patch: dict) -> dict:
    item = _normalize_patch_record(patch)
    item["patch_id"] = _make_patch_id(item)
    item["lookup_key"] = _patch_lookup_key(item)
    item["display_file"] = item.get("display_file") or _patch_display_file(item)
    status = _manifest_status(item)
    item["manifest_status"] = status
    item["manifest_ready"] = status == "confirmed"
    item["display_name"] = _patch_display_name(item)
    return item


def _patch_display_name(item: dict) -> str:
    """Prefer the scraped game name, then the label, then the filename."""
    game_name = str(item.get("game_name") or "").strip()
    if game_name:
        return game_name
    label = str(item.get("label") or "").strip()
    if label:
        return label
    try:
        from scan_patches import _extract_game_name

        return _extract_game_name(
            str(item.get("display_file") or item.get("file") or "")
        ).strip()
    except Exception:
        return ""


def _basename_without_archive_ext(value: str) -> str:
    name = Path(value.replace("\\", "/")).name
    lower = name.lower()
    for ext in (".tar.xz", ".tar.gz", ".zip", ".rar", ".7z", ".tar", ".gz", ".xz"):
        if lower.endswith(ext):
            return name[: -len(ext)]
    return name


def _normalized_title(value: str) -> str:
    text = _basename_without_archive_ext(value)
    try:
        from scan_patches import _extract_game_name

        text = _extract_game_name(text)
    except Exception:
        pass
    text = text.lower()
    text = re.sub(r"[_\-\[\]【】()（）+]+", " ", text)
    text = re.sub(r"\b(steam|patch|chinese|translation|voice|extra|dlc|r18|r18dlc)\b", " ", text)
    return re.sub(r"\s+", "", text).strip()


async def _game_name_values_for_app_id_change(
    index_dir: Path,
    patches_dir: Path,
    lookup_key: str,
    new_app_id: str | None,
) -> dict:
    """Refresh game_name when a patch is pointed at another Steam app.

    Anything else (a manual label, the patch dirs) stays as the user set it; a
    failed lookup keeps the stored name and only logs a warning.
    """
    if not new_app_id or not str(new_app_id).strip().isdigit():
        return {}
    current = _find_patch_entry(index_dir, lookup_key, fallback_dir=patches_dir) or {}
    same_app_id = str(current.get("app_id") or "") == str(new_app_id)
    if same_app_id and current.get("game_name"):
        return {}
    name = await _game_name_for_app_id(new_app_id)
    if not name:
        logger.warning(
            "game_name refresh skipped: lookup_key=%s app_id=%s (lookup failed)",
            lookup_key,
            new_app_id,
        )
        return {}
    logger.info(
        "game_name refreshed: lookup_key=%s app_id=%s name=%s",
        lookup_key,
        new_app_id,
        name,
    )
    return {"game_name": name}


def _nextmoe_patch_name_source() -> str:
    """Patch game name source in NextMoe mode: "nextmoe" or "steam"."""
    try:
        from scan_patches import _patch_name_source

        return _patch_name_source()
    except Exception:
        return "nextmoe"


async def _preferred_patch_name(app_id: str, nextmoe_title: str) -> tuple[str, str]:
    """Name plus its source: Steam name first when configured, else NextMoe."""
    if _nextmoe_patch_name_source() != "steam" or not str(app_id or "").isdigit():
        return nextmoe_title, ("nextmoe" if nextmoe_title else "")
    from scan_patches import _fetch_game_name

    try:
        steam_name = await asyncio.to_thread(_fetch_game_name, int(app_id))
    except Exception:
        steam_name = ""
    if steam_name:
        return steam_name, "steam"
    return nextmoe_title, ("nextmoe" if nextmoe_title else "")


async def _game_name_for_app_id(app_id: str) -> str | None:
    if _nextmoe_mode_enabled():
        from scan_patches import _nextmoe_name_for_app_id

        if _nextmoe_patch_name_source() == "steam":
            name, _ = await _preferred_patch_name(str(app_id), "")
            if name:
                return name
        try:
            name = await asyncio.to_thread(_nextmoe_name_for_app_id, str(app_id))
        except Exception as exc:
            logger.warning("NextMoe name lookup failed for app_id=%s: %s", app_id, redact_exception(exc))
            return None
        return name or None
    from scan_patches import _fetch_game_name

    try:
        name = await asyncio.to_thread(_fetch_game_name, int(app_id))
    except Exception as exc:
        logger.warning("Steam name lookup failed for app_id=%s: %s", app_id, redact_exception(exc))
        return None
    return name or None


def _patch_title_candidates(patch: dict) -> set[str]:
    values = {
        str(patch.get("label") or ""),
        str(patch.get("game_name") or ""),
        _patch_display_file(patch),
        str(patch.get("file") or ""),
    }
    return {normalized for value in values if (normalized := _normalized_title(value))}


def _patch_matches_game(patch: dict, game: SteamGameInfo) -> bool:
    app_id = str(patch.get("app_id") or "")
    if _valid_app_id(app_id) and app_id == str(game.app_id):
        return True
    if _valid_app_id(app_id):
        return False
    game_names = {
        _normalized_title(game.name),
        _normalized_title(game.install_dir),
    }
    candidates = _patch_title_candidates(patch)
    for game_name in game_names:
        if len(game_name) < 4:
            continue
        for candidate in candidates:
            if len(candidate) < 4:
                continue
            if game_name == candidate or game_name in candidate or candidate in game_name:
                return True
    return False


def _find_patch_entry_for_game(patches: list[dict], game: SteamGameInfo) -> dict | None:
    for patch in patches:
        if str(patch.get("app_id") or "") == str(game.app_id):
            return patch
    for patch in patches:
        if _patch_matches_game(patch, game):
            return patch
    return None


def _patch_lookup_matches(patch: dict, lookup_key: str) -> bool:
    if _make_patch_id(patch) == lookup_key:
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


def _find_patch_entry(index_dir: Path, lookup_key: str, fallback_dir: Path | None = None) -> dict | None:
    for patch in _load_all_patches(index_dir):
        if _patch_lookup_matches(patch, lookup_key):
            return patch
    index = _load_patches_index(index_dir)
    if index and lookup_key in index:
        return index[lookup_key]
    fallback = _find_patch_fallback(fallback_dir, lookup_key) if fallback_dir else None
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


def _update_patch_record(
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
        matched = _patch_lookup_matches(patch, lookup_key)
        if not matched and file_hint and patch.get("file", "") == file_hint:
            matched = True
        if not matched:
            continue
        if expected is not None and _normalize_patch_record(patch) != expected:
            raise HTTPException(409, "分析期间补丁配置已变化，请刷新")
        if not patch.get("patch_id"):
            patch["patch_id"] = _make_patch_id(patch)
        for key, value in values.items():
            if value is None:
                continue
            if key == "app_id" and value != "":
                patch[key] = int(value) if str(value).isdigit() else value
            elif key != "app_id":
                patch[key] = value
        normalized = _normalize_patch_record(patch)
        patch.clear()
        patch.update(normalized)
        write_index_locked(json_path, data)
        return patch

    raise HTTPException(status_code=404, detail=f"未找到补丁: {lookup_key}")


def _is_relative_safe_archive_path(path: str) -> bool:
    cleaned = path.replace("\\", "/").strip()
    if not cleaned or cleaned.startswith("/"):
        return False
    if re.match(r"^[A-Za-z]:", cleaned):
        return False
    return ".." not in [part for part in cleaned.split("/") if part]


def _safe_archive_member_path(path: str) -> str:
    cleaned = path.replace("\\", "/").strip()
    while cleaned.startswith("./"):
        cleaned = cleaned[2:]
    return cleaned.rstrip("/") if cleaned != "/" else ""


def _seven_zip_executable() -> str | None:
    for name in ("7zz", "7z", "7za"):
        exe = shutil.which(name)
        if exe:
            return exe
    return None


def _parse_7z_slt(output: str, archive_path: Path) -> tuple[list[dict], list[dict]]:
    raw_entries: list[dict] = []
    current: dict[str, str] = {}

    def flush():
        if not current:
            return
        path = _safe_archive_member_path(current.get("Path", ""))
        if not path or path == str(archive_path):
            current.clear()
            return
        size_text = current.get("Size", "0")
        try:
            size = int(size_text) if size_text else 0
        except ValueError:
            size = 0
        attributes = current.get("Attributes", "").partition(" ")[0]
        is_dir = current.get("Folder") == "+" or "D" in attributes or current.get("Path", "").endswith("/")
        raw_entries.append({"path": path, "type": "dir" if is_dir else "file", "size": size})
        current.clear()

    for line in output.splitlines():
        if not line.strip():
            flush()
            continue
        if " = " not in line:
            continue
        key, value = line.split(" = ", 1)
        current[key] = value
    flush()
    return _build_archive_tree(raw_entries)


def _list_zip_entries(archive_path: Path) -> tuple[list[dict], list[dict]]:
    raw_entries = []
    with zipfile.ZipFile(archive_path) as zf:
        for info in zf.infolist():
            path = _safe_archive_member_path(info.filename)
            if not path:
                continue
            raw_entries.append({
                "path": path,
                "type": "dir" if info.is_dir() else "file",
                "size": 0 if info.is_dir() else info.file_size,
            })
    return _build_archive_tree(raw_entries)


def _list_archive_entries(archive_path: Path) -> dict:
    tree: list[dict]
    risks: list[dict]
    exe = _seven_zip_executable()
    if exe:
        proc = subprocess.run(
            [exe, "l", "-slt", "-p-", str(archive_path)],
            capture_output=True,
            text=True,
            timeout=120,
            check=False,
        )
        if proc.returncode != 0:
            message = (proc.stderr or proc.stdout or "Archive listing failed").strip()
            raise HTTPException(status_code=422, detail=message[-500:])
        tree, risks = _parse_7z_slt(proc.stdout, archive_path)
    elif archive_path.suffix.lower() == ".zip":
        tree, risks = _list_zip_entries(archive_path)
    else:
        raise HTTPException(status_code=501, detail="Server archive listing tool is not installed")

    file_count = sum(1 for item in tree if item["type"] == "file")
    dir_count = sum(1 for item in tree if item["type"] == "dir")
    total_size = sum(int(item.get("size") or 0) for item in tree if item["type"] == "file")
    top_dirs = {
        item["path"].split("/", 1)[0]
        for item in tree
        if item["path"] and "/" in item["path"]
    }
    top_files = [
        item
        for item in tree
        if item["type"] == "file" and "/" not in item["path"]
    ]
    recommended_patch_dir = ""
    if len(top_dirs) == 1 and not top_files:
        recommended_patch_dir = next(iter(top_dirs))
        risks.append({
            "level": "warning",
            "code": "single_outer_dir",
            "message": f"检测到单一外层目录 {recommended_patch_dir}，建议作为补丁源目录。",
        })
    if len(tree) >= _MAX_TREE_ENTRIES:
        risks.append({
            "level": "warning",
            "code": "tree_truncated",
            "message": f"目录树仅返回前 {_MAX_TREE_ENTRIES} 项。",
        })
    return {
        "archive_type": archive_path.suffix.lower().lstrip("."),
        "file_count": file_count,
        "dir_count": dir_count,
        "total_uncompressed_size": total_size,
        "recommended": {
            "patch_dir": recommended_patch_dir,
            "target_dir": "",
        },
        "risks": risks,
        "tree": tree[:_MAX_TREE_ENTRIES],
        "truncated": len(tree) > _MAX_TREE_ENTRIES,
    }


def _build_archive_tree(raw_entries: list[dict]) -> tuple[list[dict], list[dict]]:
    nodes: dict[str, dict] = {}
    risks: list[dict] = []
    invalid_count = 0
    for entry in raw_entries:
        path = _safe_archive_member_path(entry.get("path", ""))
        if not _is_relative_safe_archive_path(path):
            invalid_count += 1
            continue
        parts = [part for part in path.split("/") if part]
        for index in range(1, len(parts)):
            dir_path = "/".join(parts[:index])
            nodes.setdefault(
                dir_path,
                {"path": dir_path, "name": parts[index - 1], "type": "dir", "size": 0, "depth": index - 1},
            )
        is_dir = entry.get("type") == "dir"
        nodes[path] = {
            "path": path,
            "name": parts[-1] if parts else path,
            "type": "dir" if is_dir else "file",
            "size": 0 if is_dir else int(entry.get("size") or 0),
            "depth": max(0, len(parts) - 1),
        }
    if invalid_count:
        risks.append({
            "level": "danger",
            "code": "unsafe_paths",
            "message": f"忽略 {invalid_count} 个不安全路径。",
        })
    tree = sorted(nodes.values(), key=lambda item: (item["path"].lower(), item["type"] != "dir"))
    return tree, risks


async def _local_patch_file_from_entry(
    entry: dict,
    patches_dir: Path,
    session: AsyncSession,
) -> Path | None:
    roots = await _patch_roots(session)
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


async def _download_openlist_patch_to_temp(entry: dict, session: AsyncSession) -> Path:
    size = int(entry.get("size") or 0)
    if size > _MAX_OPENLIST_TREE_SCAN_BYTES:
        raise HTTPException(status_code=413, detail="Patch archive is too large for server-side tree scan")
    result = await session.execute(select(FileSource).where(FileSource.id == entry.get("source_id")))
    source = result.scalar_one_or_none()
    if source is None:
        raise HTTPException(status_code=404, detail="OpenList source not found")
    adapter = adapter_from_source(source, "openlist")
    raw_url = await asyncio.to_thread(adapter.download_url, entry.get("source_path") or entry.get("file", ""))
    suffix = Path(entry.get("source_path") or entry.get("file") or "patch").suffix
    fd, temp_name = tempfile.mkstemp(prefix="sena_patch_tree_", suffix=suffix)
    temp_path = Path(temp_name)
    bytes_read = 0
    try:
        import httpx
        with open(fd, "wb", closefd=True) as out:
            try:
                with httpx.stream("GET", raw_url, follow_redirects=True, timeout=httpx.Timeout(120.0, connect=15.0)) as resp:
                    if resp.status_code >= 400:
                        raise HTTPException(status_code=502, detail=f"OpenList download failed: {resp.status_code}")
                    for chunk in resp.iter_bytes(1024 * 1024):
                        if not chunk:
                            continue
                        bytes_read += len(chunk)
                        if bytes_read > _MAX_OPENLIST_TREE_SCAN_BYTES:
                            raise HTTPException(status_code=413, detail="Patch archive is too large for server-side tree scan")
                        out.write(chunk)
            except httpx.HTTPError as exc:
                raise HTTPException(status_code=502, detail="OpenList download request failed") from exc
    except Exception:
        temp_path.unlink(missing_ok=True)
        raise
    return temp_path


# Models

class SteamGameInfo(BaseModel):
    app_id: str
    name: str
    install_dir: str


class PatchMatch(BaseModel):
    app_id: str
    game_name: str
    install_dir: str
    patch_available: bool
    patch_lookup_key: str | None = None
    patch_filename: str | None = None
    patch_size: int = 0
    patch_dir: str | None = None
    target_dir: str | None = None
    label: str | None = None
    type: str | None = None  # translation/voice/story/extra/misc
    source_type: str | None = None
    analysis_mode: str = "auto"
    manifest_status: str = "pending"
    manifest_ready: bool = False


class ScanRequest(BaseModel):
    games: list[SteamGameInfo]


class PatchManifestUpdate(BaseModel):
    patch_dir: str = ""
    target_dir: str = ""
    app_id: str | None = None
    file: str | None = None

    @field_validator('patch_dir', 'target_dir')
    @classmethod
    def safe_directory(cls, value):
        from services.agent.inventory import relative_path
        return relative_path(value.strip(), allow_empty=True)


# Endpoints

@router.post("/scan", response_model=list[PatchMatch])
async def scan_steam_games(
    body: ScanRequest,
    user: User = Depends(get_current_user),
    session: AsyncSession = Depends(get_session),
):
    config = load_config()
    patches_dir = _get_patches_dir(config)
    index_dir = _get_patch_index_dir(config)
    keywords = _load_type_keywords(index_dir)
    patches = _load_all_patches(index_dir)
    results = []

    for game in body.games:
        match = PatchMatch(
            app_id=game.app_id,
            game_name=game.name,
            install_dir=game.install_dir,
            patch_available=False,
        )

        entry = _find_patch_entry_for_game(patches, game)
        if entry is not None:
            enriched = _enrich_patch_record(entry)
            source_type = enriched.get("source_type") or "local"
            filename = Path(_patch_display_file(enriched)).name
            size = int(enriched.get("size") or 0)
            if source_type != "openlist":
                patch_file = await _local_patch_file_from_entry(enriched, patches_dir, session)
                if patch_file and patch_file.is_file():
                    filename = patch_file.name
                    size = patch_file.stat().st_size
                else:
                    results.append(match)
                    continue

            match.patch_available = True
            match.patch_lookup_key = enriched["lookup_key"]
            match.patch_filename = filename
            match.patch_size = size
            match.patch_dir = enriched.get("patch_dir", "")
            match.target_dir = enriched.get("target_dir", "")
            match.label = enriched.get("label", "")
            match.source_type = source_type
            match.analysis_mode = enriched.get("analysis_mode", "auto")
            match.manifest_status = enriched.get("manifest_status", "pending")
            match.manifest_ready = bool(enriched.get("manifest_ready"))
            if enriched.get("game_name"):
                match.game_name = enriched["game_name"]
            existing_type = enriched.get("type", "misc")
            if existing_type and existing_type != "misc":
                match.type = existing_type
            else:
                guessed = _guess_type_by_keywords(match.patch_filename or "", keywords)
                match.type = guessed or existing_type or "misc"
            results.append(match)
            continue

        # Fallback: bare local file named by AppID.
        patch_file = _find_patch_fallback(patches_dir, game.app_id) if patches_dir.exists() else None
        if patch_file:
            match.patch_available = True
            match.patch_lookup_key = game.app_id
            match.patch_filename = patch_file.name
            match.patch_size = patch_file.stat().st_size
            match.source_type = "local"
            match.analysis_mode = "auto"
            match.manifest_status = "pending"
            match.manifest_ready = False
            # Keyword guess for bare files
            guessed = _guess_type_by_keywords(patch_file.name, keywords)
            if guessed:
                match.type = guessed

        results.append(match)

    logger.debug(
        "Steam patch match: games=%d matched=%d",
        len(body.games),
        sum(1 for r in results if r.patch_available),
    )
    return results


@router.get("/patches")
async def list_patches(session: AsyncSession = Depends(get_session), user: User = Depends(get_current_user)):
    """List indexed patches. Scanning is explicit via /scan-patches."""
    config = load_config()
    index_dir = _get_patch_index_dir(config)
    index_dir.mkdir(parents=True, exist_ok=True)
    json_path = index_dir / "patches.json"
    needs_scan = _patches_index_needs_autoscan(json_path)
    patches = [_enrich_patch_record(p) for p in _load_all_patches(index_dir)]

    return {
        "patches": patches,
        "count": len(patches),
        "source": "patches.json",
        "needs_scan": needs_scan,
        "index_path": str(json_path),
    }


@router.get("/patches/{lookup_key}/tree")
async def get_patch_tree(
    lookup_key: str,
    user: User = Depends(get_current_user),
    session: AsyncSession = Depends(get_session),
):
    config = load_config()
    patches_dir = _get_patches_dir(config)
    index_dir = _get_patch_index_dir(config)
    entry = _find_patch_entry(index_dir, lookup_key, fallback_dir=patches_dir)
    if entry is None:
        raise HTTPException(status_code=404, detail=f"未找到补丁: {lookup_key}")

    entry = _enrich_patch_record(entry)
    temp_path: Path | None = None
    source_type = entry.get("source_type") or "local"
    if entry.get("analysis_mode") == "manual":
        raise HTTPException(status_code=409, detail="该补丁源使用手动规则模式，不进行服务端压缩包目录扫描")
    try:
        if source_type == "openlist":
            temp_path = await _download_openlist_patch_to_temp(entry, session)
            archive_path = temp_path
        else:
            archive_path = await _local_patch_file_from_entry(entry, patches_dir, session)
            if archive_path is None:
                raise HTTPException(status_code=404, detail="Patch archive file not found")

        tree_data = await asyncio.to_thread(_list_archive_entries, archive_path)
        filename = (entry.get("display_file") or entry.get("source_path") or entry.get("file") or archive_path.name).split("/")[-1]
        return {
            "lookup_key": entry["lookup_key"],
            "patch_id": entry["patch_id"],
            "file": entry.get("file") or filename,
            "display_file": entry.get("display_file") or filename,
            "source_type": source_type,
            "size": int(entry.get("size") or (archive_path.stat().st_size if archive_path.exists() else 0)),
            "app_id": str(entry.get("app_id") or ""),
            "game_name": entry.get("game_name") or entry.get("label") or "",
            "patch_dir": entry.get("patch_dir") or "",
            "target_dir": entry.get("target_dir") or "",
            "manifest_status": entry["manifest_status"],
            "manifest_ready": entry["manifest_ready"],
            "manifest_updated_at": entry.get("manifest_updated_at"),
            **tree_data,
        }
    finally:
        if temp_path is not None:
            temp_path.unlink(missing_ok=True)


@router.put("/patches/{lookup_key}/manifest")
async def update_patch_manifest(
    lookup_key: str,
    body: PatchManifestUpdate,
    user: User = Depends(require_admin),
):
    config = load_config()
    patches_dir = _get_patches_dir(config)
    index_dir = _get_patch_index_dir(config)
    values = {
        "patch_dir": body.patch_dir.strip().strip("/"),
        "target_dir": body.target_dir.strip().strip("/"),
        "app_id": body.app_id,
        "manifest_status": "confirmed",
        "manifest_sha256": "",
        "manifest_updated_at": datetime.now(timezone.utc).isoformat(),
    }
    values.update(
        await _game_name_values_for_app_id_change(
            index_dir, patches_dir, lookup_key, body.app_id
        )
    )
    updated = _update_patch_record(
        index_dir,
        lookup_key,
        values,
        file_hint=body.file,
    )
    logger.info(
        "Patch manifest updated: lookup_key=%s app_id=%s patch_dir=%s target_dir=%s",
        lookup_key,
        body.app_id or "-",
        body.patch_dir or "-",
        body.target_dir or "-",
    )
    return {"message": "Manifest updated", "lookup_key": lookup_key, "patch": _enrich_patch_record(updated)}


def _check_patch_access(entry, is_admin):
    if not is_admin and (not entry or _manifest_status(entry) != 'confirmed'):
        raise HTTPException(403, '补丁规则尚未配置，请联系管理员')


async def serve_patch_file(lookup_key: str, request: Request, session: AsyncSession, *, is_admin=False):
    """Serve a patch archive: 302 to the OpenList raw URL, or the local file."""
    config = load_config()
    patches_dir = _get_patches_dir(config)
    index_dir = _get_patch_index_dir(config)

    entry = _find_patch_entry(index_dir, lookup_key, fallback_dir=patches_dir)
    _check_patch_access(entry, is_admin)
    if entry is not None:
        entry = _enrich_patch_record(entry)
        if entry.get("source_type") == "openlist":
            result = await session.execute(select(FileSource).where(FileSource.id == entry.get("source_id")))
            source = result.scalar_one_or_none()
            if source is None:
                raise HTTPException(status_code=404, detail="OpenList source not found")
            adapter = adapter_from_source(source, "openlist")
            raw_url = await asyncio.to_thread(adapter.download_url, entry.get("source_path") or entry.get("file", ""))
            from fastapi.responses import RedirectResponse
            logger.info(
                "Patch download (openlist redirect): lookup_key=%s source_id=%s",
                lookup_key,
                entry.get("source_id"),
            )
            return RedirectResponse(raw_url, status_code=302)
        patch_file = await _local_patch_file_from_entry(entry, patches_dir, session)
        if patch_file and patch_file.is_file():
            logger.info("Patch download (local): lookup_key=%s file=%s", lookup_key, patch_file.name)
            return FileResponse(
                path=str(patch_file),
                filename=patch_file.name,
                media_type="application/octet-stream",
                headers={"Accept-Ranges": "bytes"},
            )

    if not is_admin or not patches_dir.exists():
        raise HTTPException(status_code=404, detail="Patch directory not found")
    patch_file = _find_patch_fallback(patches_dir, lookup_key)
    if patch_file is None:
        logger.warning("Patch download failed, file not found: lookup_key=%s", lookup_key)
        raise HTTPException(status_code=404, detail=f"Patch file for {lookup_key} not found")
    logger.info("Patch download (fallback): lookup_key=%s file=%s", lookup_key, patch_file.name)
    return FileResponse(
        path=str(patch_file),
        filename=patch_file.name,
        media_type="application/octet-stream",
        headers={"Accept-Ranges": "bytes"},
    )


@router.get("/patches/{lookup_key}/download")
async def download_patch(
    lookup_key: str,
    request: Request,
    user: User = Depends(get_current_user),
    session: AsyncSession = Depends(get_session),
):
    return await serve_patch_file(lookup_key, request, session, is_admin=user.role == 'admin')


@router.post("/patches/{lookup_key}/link")
async def create_patch_download_link(
    lookup_key: str,
    request: Request,
    user: User = Depends(get_current_user),
    session: AsyncSession = Depends(get_session),
):
    """Create a short-lived signed URL so external downloaders (aria2) can fetch patches."""
    config = load_config()
    patches_dir = _get_patches_dir(config)
    index_dir = _get_patch_index_dir(config)
    entry = _find_patch_entry(index_dir, lookup_key, fallback_dir=patches_dir)
    _check_patch_access(entry, user.role == 'admin')
    size = int((entry or {}).get("size") or 0)
    expires_at = int(time.time()) + patch_download_ttl(size)
    url = build_signed_patch_url(request, lookup_key, expires_at, require_request_session(request, user))
    logger.info(
        "Patch download link requested: lookup_key=%s source_type=%s size=%s expires_at=%s",
        lookup_key,
        (entry or {}).get("source_type") or "-",
        size,
        expires_at,
    )
    return {"url": url, "expires_at": expires_at, 'sha256': (entry or {}).get('manifest_sha256') or ''}


signed_router = APIRouter(prefix="/api/download", tags=["steam-patch"])


@signed_router.get("/signed/steam-patch/{lookup_key}", name="download_signed_patch")
async def download_signed_patch(
    lookup_key: str,
    request: Request,
    expires_at: int,
    signature: str,
    uid: int = 0,
    sid: int = 0,
    session: AsyncSession = Depends(get_session),
):
    """Fetch a patch with a signed URL: no token, no Authorization header."""
    auth_session = await signed_download_session(session, uid, sid)
    if not verify_patch_download_signature(lookup_key, expires_at, signature, auth_session):
        raise HTTPException(status_code=403, detail="下载链接无效或已过期")
    user = await session.get(User, uid)
    return await serve_patch_file(lookup_key, request, session, is_admin=user is not None and user.role == 'admin')


class PatchUpdate(BaseModel):
    patch_dir: str | None = None
    target_dir: str | None = None
    label: str | None = None
    game_name: str | None = None
    type: str | None = None
    app_id: str | None = None  # new app_id to update
    file: str | None = None    # lookup by file path if app_id is None/unknown
    locked: bool | None = None  # freeze metadata against scans and rescrapes


@router.put("/patches/{lookup_key}")
async def update_patch(lookup_key: str, body: PatchUpdate, user: User = Depends(require_admin)):
    """Update patch metadata in patches.json. lookup_key can be app_id or file path."""
    config = load_config()
    patches_dir = _get_patches_dir(config)
    index_dir = _get_patch_index_dir(config)
    values = {
        "patch_dir": body.patch_dir,
        "target_dir": body.target_dir,
        "label": body.label,
        "type": body.type,
        "app_id": body.app_id,
        "locked": body.locked,
    }
    if body.game_name is None:
        values.update(
            await _game_name_values_for_app_id_change(
                index_dir, patches_dir, lookup_key, body.app_id
            )
        )
    else:
        values["game_name"] = body.game_name.strip()
    if (
        body.patch_dir is not None
        or body.target_dir is not None
    ):
        values["manifest_status"] = "confirmed"
        values["manifest_updated_at"] = datetime.now(timezone.utc).isoformat()
    updated = _update_patch_record(
        index_dir,
        lookup_key,
        values,
        file_hint=body.file,
    )
    logger.info("Patch record updated: lookup_key=%s fields=%s", lookup_key, sorted(values))
    return {"message": "Updated", "lookup_key": lookup_key, "patch": _enrich_patch_record(updated)}


# Patch scan endpoint

_patch_scan_state: dict = {
    "status": "idle",
    "processed": 0,
    "total": 0,
    "current": "",
    "stage": "",
    "scanned": 0,
    "error": "",
    "started_at": 0.0,
    "finished_at": 0.0,
}
_patch_scan_state_lock = threading.Lock()


def _set_patch_scan_state(**values) -> None:
    with _patch_scan_state_lock:
        _patch_scan_state.update(values)


@router.get("/scan-patches/status")
async def patch_scan_status(user: User = Depends(get_current_user)):
    """Return the current patch scan progress."""
    with _patch_scan_state_lock:
        state = dict(_patch_scan_state)
    if user.role != "admin":
        # File names, stage text and upstream errors are management detail.
        for key in ("current", "stage", "error", "request_key", "empty_root"):
            state.pop(key, None)
    return state


@router.post("/scan-patches")
async def scan_patches_endpoint(
    mode: str = Query(default="merge"),
    user: User = Depends(require_admin),
    session: AsyncSession = Depends(get_session),
    confirm_empty_root: int | None = None,
    after_run: str | None = None,
):
    from utils.process_lock import process_lock, scan_lock_path
    with process_lock(scan_lock_path(load_config().data_path), blocking=False) as acquired:
        if not acquired:
            raise HTTPException(status_code=409, detail="扫描或恢复正在运行，请稍后重试")
        if confirm_empty_root is not None and (
            not after_run
            or after_run != _patch_scan_state.get("run_id")
            or confirm_empty_root != _patch_scan_state.get("empty_root")
        ):
            raise HTTPException(409, '确认已过期，请重新扫描补丁')
        return await _patch_operation(
            "扫描补丁", lambda: _scan_patches_locked(mode, user, session, confirm_empty_root)
        )


@router.post("/scan-patches/{key}/stop")
async def stop_patch_scan(key: str, user: User = Depends(require_admin)):
    with _patch_scan_state_lock:
        if key != _patch_scan_state.get("run_id"):
            raise HTTPException(409, "任务已更换，请刷新进度")
        if _patch_scan_state["status"] in {"running", "stopping"}:
            _patch_scan_state.update(status="stopping", stage="正在停止任务")
            signal_stop(key)
        return dict(_patch_scan_state)


async def _patch_operation(label, work, request_key=None):
    key = run_id()
    with _patch_scan_state_lock:
        if _patch_scan_state.get("status") in {"running", "stopping"}:
            raise HTTPException(409, "已有补丁任务正在运行")
        _patch_scan_state.update(
            run_id=key,
            request_key=request_key,
            operation=label,
            status="running",
            processed=0,
            total=0,
            current="",
            stage=label,
            scanned=0,
            error="",
            empty_root=None,
            started_at=time.time(),
            finished_at=0,
        )
    with stop_scope(key):
        try:
            result = await work()
            _set_patch_scan_state(
                status="completed", stage="完成", finished_at=time.time()
            )
            return result
        except TaskStopped:
            _set_patch_scan_state(
                status="cancelled",
                stage="已停止",
                current="",
                error="",
                finished_at=time.time(),
            )
            return {
                "status": "cancelled",
                "run_id": key,
                "message": "任务已停止，原补丁索引已保留",
            }
        except BaseException:
            _set_patch_scan_state(status="failed", finished_at=time.time())
            raise


def _patch_in_root(entry, root, default_dir):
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


async def _scan_patches_locked(mode, user, session, confirm_empty_root=None):
    """Re-scan all configured patch roots and regenerate patches.json.

    mode=merge keeps configured metadata for files that still exist;
    mode=metadata rebuilds metadata but keeps rules and locks;
    mode=reset rebuilds the index from disk only.
    """
    scan_mode = str(mode or "merge").strip().lower()
    if scan_mode not in {"merge", "metadata", "reset"}:
        raise HTTPException(status_code=400, detail="mode 只能是 merge、metadata 或 reset")
    config = load_config()
    patches_dir = _get_patches_dir(config)
    index_dir = _get_patch_index_dir(config)
    index_dir.mkdir(parents=True, exist_ok=True)

    def on_progress(index: int, total: int, name: str) -> None:
        checkpoint()
        _set_patch_scan_state(processed=index, total=total, current=name)

    try:
        from scan_patches import scan_patches_dir, scan_patches_source, load_existing, merge, publish_scan_index

        json_path = index_dir / "patches.json"
        existing = load_existing(json_path)
        scanned = []
        roots = await _patch_roots(session)
        all_roots = roots
        def owner(entry):
            matches = (r for r in all_roots if _patch_in_root(entry, r, patches_dir))
            return max(matches, key=lambda r: len(Path(r.path).parts), default=None)

        if confirm_empty_root is not None:
            roots = [r for r in roots if r.id == confirm_empty_root]
            if not roots:
                raise SourceUnavailable("补丁目录配置已变化，索引未修改")
        empty_roots = []
        stage_suffix = "（含 NextMoe 补全）" if _nextmoe_mode_enabled() else ""
        for root_index, root in enumerate(roots, start=1):
            checkpoint()
            analysis_mode = _normalize_analysis_mode(
                getattr(root, "analysis_mode", None),
                root.source_type,
            )
            _set_patch_scan_state(
                stage=f"扫描根目录 {root_index}/{len(roots)}{stage_suffix}",
                processed=0,
                total=0,
                current="",
            )
            if root.source_type == "openlist":
                result = await session.execute(select(FileSource).where(FileSource.id == root.source_id))
                source = result.scalar_one_or_none()
                adapter = adapter_from_source(source, "openlist")
                remote_scanned = await asyncio.to_thread(
                    scan_patches_source,
                    adapter,
                    root.path,
                    "openlist",
                    root.source_id,
                    analysis_mode,
                    on_progress,
                )
                scanned.extend(remote_scanned)
                if not remote_scanned:
                    empty_roots.append(root)
                continue

            root_path = Path(root.path)
            local_scanned = await asyncio.to_thread(
                scan_patches_dir, root_path, analysis_mode, on_progress
            )
            for item in local_scanned:
                item["source_type"] = "local"
                item["source_id"] = None
                item["analysis_mode"] = analysis_mode
                item["source_path"] = str(root_path / item["file"])
                if root_path.resolve() != patches_dir.resolve():
                    item["file"] = str(root_path / item["file"])
                item.pop("patch_id", None)
                item["patch_id"] = _make_patch_id(item)
            scanned.extend(local_scanned)
            if not local_scanned:
                empty_roots.append(root)

        checkpoint()
        existing_list = deepcopy(existing["patches"]) if existing is not None else []
        if confirm_empty_root is not None:
            if scanned:
                raise SourceUnavailable("目录已恢复非空，未清理；请重新合并刷新")
            kept = [
                p for p in existing_list if owner(p) is not roots[0]
            ]
            publish_scan_index(json_path, {"patches": kept}, expected=existing)
            return {
                "status": "completed",
                "scanned": 0,
                "message": "已清理指定空目录的补丁索引",
            }
        for root in empty_roots:
            if any(owner(p) is root for p in existing_list):
                message = f"补丁目录 #{root.id} 此前有记录，本次为空；请先检查挂载，索引未修改"
                _set_patch_scan_state(
                    empty_root=root.id, stage="扫描未完成", error=message
                )
                raise HTTPException(
                    409,
                    {
                        "code": "empty_patch_root",
                        "root_id": root.id,
                        "run_id": _patch_scan_state["run_id"],
                        "message": message,
                    },
                )
        if existing_list and not scanned:
            raise SourceUnavailable("补丁清单意外为空，索引未修改")
        if empty_roots and any(owner(p) is None for p in existing_list):
            raise SourceUnavailable('有空目录且部分旧补丁来源无法核实，索引未修改')
        if scan_mode == 'reset':
            existing_list = []
        if scan_mode == "metadata":
            merged_patches = _normalize_patch_records(
                _merge_metadata_reset(existing_list, scanned)
            )
        else:
            merged_patches = _normalize_patch_records(merge(existing_list, scanned))
        checkpoint()
        publish_scan_index(json_path, {'patches': merged_patches}, expected=existing)
        logger.info(
            "Patch scan finished: roots=%d scanned=%d indexed=%d index=%s",
            len(roots),
            len(scanned),
            len(merged_patches),
            json_path,
        )
        _set_patch_scan_state(
            status="completed",
            stage="完成",
            current="",
            scanned=len(scanned),
            finished_at=time.time(),
        )
        return {"message": "扫描完成", "scanned": len(scanned), "directory": str(index_dir)}
    except HTTPException:
        raise
    except TaskStopped:
        raise
    except SourceUnavailable as exc:
        _set_patch_scan_state(
            status="failed", stage="扫描未完成", error=str(exc), finished_at=time.time()
        )
        raise HTTPException(409, str(exc)) from None
    except asyncio.CancelledError:
        logger.warning("Patch scan cancelled")
        _set_patch_scan_state(
            status="failed",
            stage="已取消",
            error="任务被取消",
            finished_at=time.time(),
        )
        raise
    except Exception as e:
        logger.error("Patch scan failed: %s", redact_exception(e))
        _set_patch_scan_state(
            status="failed",
            stage="失败",
            error=redact_exception(e),
            finished_at=time.time(),
        )
        raise HTTPException(
            status_code=500, detail="Patch scan failed; check server logs"
        )

def _commit_rescrape(path, proposals):
    from scan_patches import load_existing
    try:
        with patch_index_lock(path):
            data = load_existing(path)
            current = {_make_patch_id(p): p for p in (data or {}).get("patches", [])}
            changed = False
            for before, after, result in proposals:
                if result.status != "updated":
                    continue
                entry = current.get(_make_patch_id(before))
                if entry is None or entry.get("locked") or entry.get("metadata_locked") or any(
                    entry.get(k) != before.get(k) for k in ("app_id", "game_name", "label", "file", "manifest_status", "manifest_updated_at")
                ):
                    result.status = "locked" if entry and (entry.get("locked") or entry.get("metadata_locked")) else "skipped"
                    result.new_app_id = str((entry or {}).get("app_id") or "")
                    result.game_name = str((entry or {}).get("game_name") or "")
                    result.name_source = ""
                    continue
                for field in ("app_id", "game_name"):
                    if field == "game_name" and entry.get("name_locked"):
                        continue
                    if after.get(field) != before.get(field):
                        entry[field] = after[field]
                        changed = True
            if changed:
                write_index_locked(path, data)
    except SourceUnavailable as exc:
        raise HTTPException(409, str(exc)) from None


# Patch type keywords API

@router.get("/patch-type-keywords")
async def get_type_keywords(user: User = Depends(get_current_user)):
    """Return patch_type_keywords.json content."""
    config = load_config()
    index_dir = _get_patch_index_dir(config)
    return _load_type_keywords(index_dir)


class TypeKeywordsUpdate(BaseModel):
    keywords: dict[str, list[str]]


@router.put("/patch-type-keywords")
async def update_type_keywords(body: TypeKeywordsUpdate, user: User = Depends(require_admin)):
    """Overwrite patch_type_keywords.json (admin only)."""
    config = load_config()
    index_dir = _get_patch_index_dir(config)
    _save_type_keywords(index_dir, body.keywords)
    logger.info("Patch type keywords saved: groups=%d", len(body.keywords))
    return {"message": "关键词已更新"}


def _find_patch_fallback(patches_dir: Path, app_id: str) -> Path | None:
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


# Patch ID re-scrape

class RescrapeResult(BaseModel):
    lookup_key: str
    file: str = ""
    old_app_id: str = ""
    new_app_id: str = ""
    game_name: str = ""
    name_source: str = ""  # "nextmoe" / "steam" / ""
    status: str = ""  # "updated" / "skipped" / "not_found" / "locked" / "error"


@router.post("/patches/{lookup_key}/rescrape")
async def rescrape_patch(
    lookup_key: str,
    preview: bool = Query(default=False),
    user: User = Depends(require_admin),
    request_key: str | None = Query(None, max_length=80),
):
    result = await _patch_operation(
        "重新刮削补丁", lambda: _rescrape_patch(lookup_key, preview), request_key
    )
    if isinstance(result, dict) and result.get("status") == "cancelled":
        return RescrapeResult(lookup_key=lookup_key, status="cancelled")
    return result


async def _rescrape_patch(lookup_key, preview):
    """Re-search a patch's app_id; preview mode returns the result without saving."""
    import asyncio as _asyncio
    config = load_config()
    index_dir = _get_patch_index_dir(config)
    json_path = index_dir / "patches.json"

    if not json_path.is_file():
        raise HTTPException(status_code=404, detail="patches.json not found")

    try:
        with open(json_path, "r", encoding="utf-8") as f:
            data = json.load(f)
    except Exception:
        raise HTTPException(status_code=400, detail="patches.json 格式错误")

    patches = data.get("patches", [])
    target = None
    for p in patches:
        if _patch_lookup_matches(p, lookup_key):
            target = p
            break

    if target is None:
        raise HTTPException(status_code=404, detail=f"未找到补丁: {lookup_key}")

    old_app_id = str(target.get("app_id", "") or "")
    before = dict(target)
    filename = target.get("file", "").split("/")[-1]
    if target.get("locked"):
        logger.info("Patch rescrape skipped (locked): lookup_key=%s", lookup_key)
        return RescrapeResult(
            lookup_key=lookup_key,
            file=filename,
            old_app_id=old_app_id,
            new_app_id=old_app_id,
            game_name=str(target.get("game_name") or ""),
            status="locked",
        )
    from scan_patches import _extract_game_name, _search_steam_app_id, _fetch_game_name

    result = RescrapeResult(
        lookup_key=lookup_key,
        file=filename,
        old_app_id=old_app_id,
        status="not_found",
    )

    if _nextmoe_mode_enabled():
        from scan_patches import _nextmoe_match_by_name, _nextmoe_match_by_refs

        query_names: list[str] = []
        label = str(target.get("label") or "").strip()
        if label:
            query_names.append(label)
        query_names.append(filename)
        new_id, nextmoe_title = "", ""
        if old_app_id.isdigit():
            new_id, nextmoe_title = await _asyncio.to_thread(
                _nextmoe_match_by_refs, old_app_id, label or filename
            )
        if not new_id:
            for candidate_name in query_names:
                new_id, nextmoe_title = await _asyncio.to_thread(
                    _nextmoe_match_by_name, candidate_name
                )
                if new_id:
                    break
        if new_id:
            if not preview:
                target["app_id"] = new_id if new_id.isdigit() else target.get("app_id")
            result.new_app_id = str(new_id)
            result.status = "updated"
            name, name_source = await _preferred_patch_name(new_id, nextmoe_title)
            if name:
                if not preview:
                    target["game_name"] = name
                result.game_name = name
                result.name_source = name_source
        elif old_app_id:
            result.new_app_id = old_app_id
    else:
        game_name_candidate = _extract_game_name(filename)
        try:
            new_id = await _asyncio.to_thread(_search_steam_app_id, game_name_candidate)
        except Exception as e:
            raise HTTPException(status_code=500, detail=f"Steam API 查询失败: {e}")

        if new_id:
            if not preview:
                target["app_id"] = new_id
            result.new_app_id = str(new_id)
            result.status = "updated"
            # Also fetch game name
            try:
                name = await _asyncio.to_thread(_fetch_game_name, new_id)
                if name:
                    if not preview:
                        target["game_name"] = name
                    result.game_name = name
                    result.name_source = "steam"
            except Exception:
                pass
        elif old_app_id:
            result.new_app_id = old_app_id

    checkpoint()
    if not preview:
        _commit_rescrape(json_path, [(before, target, result)])

    logger.info(
        "Patch rescrape: lookup_key=%s status=%s app_id=%s preview=%s",
        lookup_key,
        result.status,
        result.new_app_id or "-",
        preview,
    )
    return result


@router.post("/patches/rescrape-all")
async def rescrape_all_patches(user: User = Depends(require_admin)):
    return await _patch_operation("批量刮削补丁", _rescrape_all_patches)


async def _rescrape_all_patches():
    """Re-search Steam for all patches' app_ids (batch)."""
    import asyncio as _asyncio
    config = load_config()
    index_dir = _get_patch_index_dir(config)
    json_path = index_dir / "patches.json"

    if not json_path.is_file():
        raise HTTPException(status_code=404, detail="patches.json not found")

    try:
        with open(json_path, "r", encoding="utf-8") as f:
            data = json.load(f)
    except Exception:
        raise HTTPException(status_code=400, detail="patches.json 格式错误")

    patches = data.get("patches", [])
    from scan_patches import (
        _extract_game_name,
        _fetch_game_name,
        _nextmoe_match_by_name,
        _nextmoe_match_by_refs,
        _search_steam_app_id,
    )
    nextmoe_mode = _nextmoe_mode_enabled()

    results: list[RescrapeResult] = []

    async def rescrape_one(p: dict) -> RescrapeResult:
        filename = p.get("file", "").split("/")[-1]
        old_id = str(p.get("app_id", "") or "")
        lookup = old_id or p.get("file", "")

        r = RescrapeResult(lookup_key=lookup, file=filename, old_app_id=old_id)

        if p.get("locked"):
            r.new_app_id = old_id
            r.game_name = str(p.get("game_name") or "")
            r.status = "locked"
            return r

        if nextmoe_mode:
            label = str(p.get("label") or "").strip()
            query_names = ([label] if label else []) + [filename]
            new_id, nextmoe_title = "", ""
            if old_id.isdigit():
                new_id, nextmoe_title = await _asyncio.to_thread(
                    _nextmoe_match_by_refs, old_id, label or filename
                )
            if not new_id:
                for candidate_name in query_names:
                    new_id, nextmoe_title = await _asyncio.to_thread(
                        _nextmoe_match_by_name, candidate_name
                    )
                    if new_id:
                        break
            if new_id:
                if new_id.isdigit():
                    p["app_id"] = new_id
                r.new_app_id = str(new_id)
                r.status = "updated"
                name, name_source = await _preferred_patch_name(new_id, nextmoe_title)
                if name:
                    p["game_name"] = name
                    r.game_name = name
                    r.name_source = name_source
            else:
                r.new_app_id = old_id
                r.status = "not_found"
            return r

        game_name_candidate = _extract_game_name(filename)
        if not game_name_candidate:
            r.status = "not_found"
            return r

        try:
            new_id = await _asyncio.to_thread(_search_steam_app_id, game_name_candidate)
        except Exception:
            r.status = "error"
            return r

        if new_id:
            p["app_id"] = new_id
            r.new_app_id = str(new_id)
            r.status = "updated"
            try:
                name = await _asyncio.to_thread(_fetch_game_name, new_id)
                if name:
                    p["game_name"] = name
                    r.game_name = name
                    r.name_source = "steam"
            except Exception:
                pass
        else:
            r.new_app_id = old_id
            r.status = "not_found"

        return r

    semaphore = _asyncio.Semaphore(8)

    async def rescrape_limited(patch):
        async with semaphore:
            checkpoint()
            result = await rescrape_one(patch)
            _set_patch_scan_state(processed=_patch_scan_state["processed"] + 1)
            return result

    _set_patch_scan_state(total=len(patches))
    originals = [dict(p) for p in patches]
    tasks = [rescrape_limited(p) for p in patches]
    results = await _asyncio.gather(*tasks, return_exceptions=True)
    checkpoint()
    for result in results:
        if isinstance(result, BaseException):
            raise result
    _commit_rescrape(json_path, zip(originals, patches, results))
    updated = sum(1 for r in results if r.status == "updated")
    locked = sum(1 for r in results if r.status == "locked")

    logger.info(
        "Batch patch rescrape finished: updated=%d locked=%d total=%d",
        updated,
        locked,
        len(patches),
    )
    return {
        "message": f"Batch rescrape completed: {updated} updated",
        "updated": updated,
        "locked": locked,
        "total": len(patches),
        "results": [r.model_dump() for r in results],
    }


# NextMoe mode helpers

def _nextmoe_mode_enabled() -> bool:
    config = load_config()
    enabled = [
        str(source).strip().lower()
        for source in (config.scrapers.enabled_scrapers or [])
    ]
    return enabled == ["nextmoe"]



# Steam game name resolution

class AppIdList(BaseModel):
    appids: list[Annotated[str, Field(
        strict=True, min_length=1, max_length=10, pattern=r"^[1-9][0-9]*$"
    )]] = Field(max_length=MAX_BATCH_IDS)

    @field_validator("appids")
    @classmethod
    def validate_app_ids(cls, values: list[str]) -> list[str]:
        if any(int(value) > MAX_APP_ID for value in values):
            raise ValueError("Steam AppID 超出有效范围")
        return list(dict.fromkeys(values))


class _NamesRequest(Request):
    async def body(self) -> bytes:
        if not hasattr(self, "_body"):
            chunks = bytearray()
            async for chunk in self.stream():
                if len(chunks) + len(chunk) > MAX_BODY_BYTES:
                    raise HTTPException(status_code=413, detail="名称查询请求体过大")
                chunks.extend(chunk)
            self._body = bytes(chunks)
        return self._body


class _NamesRoute(APIRoute):
    def get_route_handler(self):
        handler = super().get_route_handler()

        async def limited(request: Request):
            return await handler(_NamesRequest(request.scope, request.receive))

        return limited


_names_router = APIRouter(route_class=_NamesRoute)


@_names_router.post("/game-names", response_model=dict[str, str])
async def get_game_names(
    body: AppIdList, request: Request, user: User = Depends(get_current_user)
):
    resolver: SteamNameResolver | None = getattr(request.app.state, "steam_names", None)
    if resolver is None:
        raise HTTPException(status_code=503, detail="名称查询服务尚未就绪")
    try:
        return await resolver.resolve(user.id, body.appids)
    except SteamNamesLimited as exc:
        raise HTTPException(
            status_code=429,
            detail="名称查询繁忙，请稍后重试",
            headers={"Retry-After": str(exc.retry_after)},
        ) from None
    except SteamNamesUnavailable:
        raise HTTPException(status_code=502, detail="暂时无法读取 Steam 名称，请稍后重试") from None


router.include_router(_names_router)
