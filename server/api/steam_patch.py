from __future__ import annotations

import asyncio
import json
import logging
import re
import time
from datetime import datetime, timezone
from pathlib import Path
from typing import Annotated

from api.auth import get_current_user, require_admin, require_request_session
from api.download import (
    build_signed_patch_url,
    patch_download_ttl,
    signed_download_session,
    verify_patch_download_signature,
)
from config import load_config
from database import get_session
from fastapi import APIRouter, Depends, HTTPException, Query, Request
from fastapi.responses import FileResponse
from fastapi.routing import APIRoute
from models.file_source import FileSource, SteamPatchRoot
from models.user import User
from pydantic import BaseModel, Field, field_validator
from services.file_source import (
    SourceUnavailable,
    adapter_from_source,
    normalize_base_url,
    normalize_remote_path,
)
from services.patch_archive import (
    download_openlist_patch_to_temp,
    list_archive_entries,
)
from services.patch_discovery import DEFAULT_TYPE_KEYWORDS
from services.patch_index import patch_index_lock, write_index_locked
from services.patch_records import (
    find_patch_entry,
    find_patch_fallback,
    get_patch_index_dir,
    get_patches_dir,
    load_all_patches,
    local_patch_file_from_entry,
    make_patch_id,
    manifest_status,
    nextmoe_mode_enabled,
    normalize_analysis_mode,
    normalize_patch_record,
    patch_display_file,
    patch_lookup_matches,
    patch_roots,
    patches_index_needs_autoscan,
    update_patch_record,
    valid_app_id,
)
from services.patch_scan import (
    patch_operation,
    patch_scan_state,
    patch_scan_state_lock,
    set_patch_scan_state,
    run_patch_scan,
)
from services.steam_names import (
    MAX_APP_ID,
    MAX_BATCH_IDS,
    MAX_BODY_BYTES,
    SteamNameResolver,
    SteamNamesLimited,
    SteamNamesUnavailable,
)
from services.task_stop import checkpoint, signal_stop
from sqlalchemy import select
from sqlalchemy.ext.asyncio import AsyncSession
from utils.log_redaction import redact_exception
from utils.secrets import encrypt_secret

logger = logging.getLogger(__name__)


router = APIRouter(prefix="/api/steam", tags=["steam-patch"])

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
    return await patch_roots(session)


@router.post("/patch-roots", response_model=PatchRootOut, status_code=201)
async def add_patch_root(
    body: PatchRootCreate,
    user: User = Depends(require_admin),
    session: AsyncSession = Depends(get_session),
):
    source_type = body.source_type if body.source_type in {"local", "openlist"} else "local"
    analysis_mode = normalize_analysis_mode(body.analysis_mode, source_type)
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
    analysis_mode = normalize_analysis_mode(body.analysis_mode, source_type)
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


def _enrich_patch_record(patch: dict) -> dict:
    item = normalize_patch_record(patch)
    item["patch_id"] = make_patch_id(item)
    item["lookup_key"] = item["patch_id"]
    item["display_file"] = item.get("display_file") or patch_display_file(item)
    status = manifest_status(item)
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
        from services.patch_discovery import extract_game_name

        return extract_game_name(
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
        from services.patch_discovery import extract_game_name

        text = extract_game_name(text)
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
    current = find_patch_entry(index_dir, lookup_key, fallback_dir=patches_dir) or {}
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
        from services.patch_discovery import patch_name_source

        return patch_name_source()
    except Exception:
        return "nextmoe"


async def _preferred_patch_name(app_id: str, nextmoe_title: str) -> tuple[str, str]:
    """Name plus its source: Steam name first when configured, else NextMoe."""
    if _nextmoe_patch_name_source() != "steam" or not str(app_id or "").isdigit():
        return nextmoe_title, ("nextmoe" if nextmoe_title else "")
    from services.patch_discovery import fetch_game_name

    try:
        steam_name = await asyncio.to_thread(fetch_game_name, int(app_id))
    except Exception:
        steam_name = ""
    if steam_name:
        return steam_name, "steam"
    return nextmoe_title, ("nextmoe" if nextmoe_title else "")


async def _game_name_for_app_id(app_id: str) -> str | None:
    if nextmoe_mode_enabled():
        from services.patch_discovery import nextmoe_name_for_app_id

        if _nextmoe_patch_name_source() == "steam":
            name, _ = await _preferred_patch_name(str(app_id), "")
            if name:
                return name
        try:
            name = await asyncio.to_thread(nextmoe_name_for_app_id, str(app_id))
        except Exception as exc:
            logger.warning("NextMoe name lookup failed for app_id=%s: %s", app_id, redact_exception(exc))
            return None
        return name or None
    from services.patch_discovery import fetch_game_name

    try:
        name = await asyncio.to_thread(fetch_game_name, int(app_id))
    except Exception as exc:
        logger.warning("Steam name lookup failed for app_id=%s: %s", app_id, redact_exception(exc))
        return None
    return name or None


def _patch_title_candidates(patch: dict) -> set[str]:
    values = {
        str(patch.get("label") or ""),
        str(patch.get("game_name") or ""),
        patch_display_file(patch),
        str(patch.get("file") or ""),
    }
    return {normalized for value in values if (normalized := _normalized_title(value))}


def _patch_matches_game(patch: dict, game: SteamGameInfo) -> bool:
    app_id = str(patch.get("app_id") or "")
    if valid_app_id(app_id) and app_id == str(game.app_id):
        return True
    if valid_app_id(app_id):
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
    patches_dir = get_patches_dir(config)
    index_dir = get_patch_index_dir(config)
    keywords = _load_type_keywords(index_dir)
    patches = load_all_patches(index_dir)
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
            filename = Path(patch_display_file(enriched)).name
            size = int(enriched.get("size") or 0)
            if source_type != "openlist":
                patch_file = await local_patch_file_from_entry(enriched, patches_dir, session)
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
        patch_file = find_patch_fallback(patches_dir, game.app_id) if patches_dir.exists() else None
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
    index_dir = get_patch_index_dir(config)
    index_dir.mkdir(parents=True, exist_ok=True)
    json_path = index_dir / "patches.json"
    needs_scan = patches_index_needs_autoscan(json_path)
    patches = [_enrich_patch_record(p) for p in load_all_patches(index_dir)]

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
    patches_dir = get_patches_dir(config)
    index_dir = get_patch_index_dir(config)
    entry = find_patch_entry(index_dir, lookup_key, fallback_dir=patches_dir)
    if entry is None:
        raise HTTPException(status_code=404, detail=f"未找到补丁: {lookup_key}")

    entry = _enrich_patch_record(entry)
    temp_path: Path | None = None
    source_type = entry.get("source_type") or "local"
    if entry.get("analysis_mode") == "manual":
        raise HTTPException(status_code=409, detail="该补丁源使用手动规则模式，不进行服务端压缩包目录扫描")
    try:
        if source_type == "openlist":
            temp_path = await download_openlist_patch_to_temp(entry, session)
            archive_path = temp_path
        else:
            archive_path = await local_patch_file_from_entry(entry, patches_dir, session)
            if archive_path is None:
                raise HTTPException(status_code=404, detail="Patch archive file not found")

        tree_data = await asyncio.to_thread(list_archive_entries, archive_path)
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
    patches_dir = get_patches_dir(config)
    index_dir = get_patch_index_dir(config)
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
    updated = update_patch_record(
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
    if not is_admin and (not entry or manifest_status(entry) != 'confirmed'):
        raise HTTPException(403, '补丁规则尚未配置，请联系管理员')


async def serve_patch_file(lookup_key: str, request: Request, session: AsyncSession, *, is_admin=False):
    """Serve a patch archive: 302 to the OpenList raw URL, or the local file."""
    config = load_config()
    patches_dir = get_patches_dir(config)
    index_dir = get_patch_index_dir(config)

    entry = find_patch_entry(index_dir, lookup_key, fallback_dir=patches_dir)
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
        patch_file = await local_patch_file_from_entry(entry, patches_dir, session)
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
    patch_file = find_patch_fallback(patches_dir, lookup_key)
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
    patches_dir = get_patches_dir(config)
    index_dir = get_patch_index_dir(config)
    entry = find_patch_entry(index_dir, lookup_key, fallback_dir=patches_dir)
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
    patches_dir = get_patches_dir(config)
    index_dir = get_patch_index_dir(config)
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
    updated = update_patch_record(
        index_dir,
        lookup_key,
        values,
        file_hint=body.file,
    )
    logger.info("Patch record updated: lookup_key=%s fields=%s", lookup_key, sorted(values))
    return {"message": "Updated", "lookup_key": lookup_key, "patch": _enrich_patch_record(updated)}


# Patch scan endpoint

@router.get("/scan-patches/status")
async def patch_scan_status(user: User = Depends(get_current_user)):
    """Return the current patch scan progress."""
    with patch_scan_state_lock:
        state = dict(patch_scan_state)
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
    return await run_patch_scan(mode, session, confirm_empty_root, after_run)


@router.post("/scan-patches/{key}/stop")
async def stop_patch_scan(key: str, user: User = Depends(require_admin)):
    with patch_scan_state_lock:
        if key != patch_scan_state.get("run_id"):
            raise HTTPException(409, "任务已更换，请刷新进度")
        if patch_scan_state["status"] in {"running", "stopping"}:
            patch_scan_state.update(status="stopping", stage="正在停止任务")
            signal_stop(key)
        return dict(patch_scan_state)


def _commit_rescrape(path, proposals):
    from services.patch_index import load_existing
    try:
        with patch_index_lock(path):
            data = load_existing(path)
            current = {make_patch_id(p): p for p in (data or {}).get("patches", [])}
            changed = False
            for before, after, result in proposals:
                if result.status != "updated":
                    continue
                entry = current.get(make_patch_id(before))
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
    index_dir = get_patch_index_dir(config)
    return _load_type_keywords(index_dir)


class TypeKeywordsUpdate(BaseModel):
    keywords: dict[str, list[str]]


@router.put("/patch-type-keywords")
async def update_type_keywords(body: TypeKeywordsUpdate, user: User = Depends(require_admin)):
    """Overwrite patch_type_keywords.json (admin only)."""
    config = load_config()
    index_dir = get_patch_index_dir(config)
    _save_type_keywords(index_dir, body.keywords)
    logger.info("Patch type keywords saved: groups=%d", len(body.keywords))
    return {"message": "关键词已更新"}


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
    result = await patch_operation(
        "重新刮削补丁", lambda: _rescrape_patch(lookup_key, preview), request_key
    )
    if isinstance(result, dict) and result.get("status") == "cancelled":
        return RescrapeResult(lookup_key=lookup_key, status="cancelled")
    return result


async def _rescrape_patch(lookup_key, preview):
    """Re-search a patch's app_id; preview mode returns the result without saving."""
    import asyncio as _asyncio
    config = load_config()
    index_dir = get_patch_index_dir(config)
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
        if patch_lookup_matches(p, lookup_key):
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
    from services.patch_discovery import (
        extract_game_name,
        fetch_game_name,
        search_steam_app_id,
    )

    result = RescrapeResult(
        lookup_key=lookup_key,
        file=filename,
        old_app_id=old_app_id,
        status="not_found",
    )

    if nextmoe_mode_enabled():
        from services.patch_discovery import (
            nextmoe_match_by_name,
            nextmoe_match_by_refs,
        )

        query_names: list[str] = []
        label = str(target.get("label") or "").strip()
        if label:
            query_names.append(label)
        query_names.append(filename)
        new_id, nextmoe_title = "", ""
        if old_app_id.isdigit():
            new_id, nextmoe_title = await _asyncio.to_thread(
                nextmoe_match_by_refs, old_app_id, label or filename
            )
        if not new_id:
            for candidate_name in query_names:
                new_id, nextmoe_title = await _asyncio.to_thread(
                    nextmoe_match_by_name, candidate_name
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
        game_name_candidate = extract_game_name(filename)
        try:
            new_id = await _asyncio.to_thread(search_steam_app_id, game_name_candidate)
        except Exception as e:
            raise HTTPException(status_code=500, detail=f"Steam API 查询失败: {e}")

        if new_id:
            if not preview:
                target["app_id"] = new_id
            result.new_app_id = str(new_id)
            result.status = "updated"
            # Also fetch game name
            try:
                name = await _asyncio.to_thread(fetch_game_name, new_id)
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
    return await patch_operation("批量刮削补丁", _rescrape_all_patches)


async def _rescrape_all_patches():
    """Re-search Steam for all patches' app_ids (batch)."""
    import asyncio as _asyncio
    config = load_config()
    index_dir = get_patch_index_dir(config)
    json_path = index_dir / "patches.json"

    if not json_path.is_file():
        raise HTTPException(status_code=404, detail="patches.json not found")

    try:
        with open(json_path, "r", encoding="utf-8") as f:
            data = json.load(f)
    except Exception:
        raise HTTPException(status_code=400, detail="patches.json 格式错误")

    patches = data.get("patches", [])
    from services.patch_discovery import (
        extract_game_name,
        fetch_game_name,
        nextmoe_match_by_name,
        nextmoe_match_by_refs,
        search_steam_app_id,
    )
    nextmoe_mode = nextmoe_mode_enabled()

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
                    nextmoe_match_by_refs, old_id, label or filename
                )
            if not new_id:
                for candidate_name in query_names:
                    new_id, nextmoe_title = await _asyncio.to_thread(
                        nextmoe_match_by_name, candidate_name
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

        game_name_candidate = extract_game_name(filename)
        if not game_name_candidate:
            r.status = "not_found"
            return r

        try:
            new_id = await _asyncio.to_thread(search_steam_app_id, game_name_candidate)
        except Exception:
            r.status = "error"
            return r

        if new_id:
            p["app_id"] = new_id
            r.new_app_id = str(new_id)
            r.status = "updated"
            try:
                name = await _asyncio.to_thread(fetch_game_name, new_id)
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
            set_patch_scan_state(processed=patch_scan_state["processed"] + 1)
            return result

    set_patch_scan_state(total=len(patches))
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
