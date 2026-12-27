"""Game browsing and management API."""

from __future__ import annotations

import asyncio
from datetime import datetime
import logging
from pathlib import Path, PurePosixPath, PureWindowsPath
import re
from uuid import uuid4

import httpx
from fastapi import APIRouter, Depends, HTTPException, Query
from pydantic import BaseModel, Field
from sqlalchemy import select, or_, func, update
from sqlalchemy.ext.asyncio import AsyncSession
from sqlalchemy.orm import joinedload, selectinload

from api.auth import get_current_user, require_admin
from config import load_config
from database import get_session
from models.user import User
from models.game import Company, Game, GameVersion, GameTag, PlatformCategory
from models.ignore_list import IgnoreList
from models.root_directory import RootDirectory
from models.tag import Tag
from schemas.common import MessageResponse
from schemas.game import GameDetail, GameSummary
from services.importer import cleanup_empty_companies
from services.file_source import matches_local_revision
from services.scraper.base import ScrapedTag, ScraperResult
from services.scraper.orchestrator import _apply_result, _apply_scraped_tags
from services.scraper.matching import SITES, identifiers, number, site

router = APIRouter(prefix="/api/games", tags=["games"])

logger = logging.getLogger(__name__)


_ENTRY_SOURCES = {"library", "manual", "metadata"}
_CREATE_ENTRY_SOURCES = {"manual", "metadata"}
_SOURCE_ID_FIELDS = {
    "vndb_kana": "vndb_id",
    "vndb": "vndb_id",
    "bangumi": "bangumi_id",
    "steam": "steam_id",
    "hikarinagi": "hikarinagi_id",
    "nextmoe": "nextmoe_id",
}


def _entry_source(game: Game) -> str:
    source = (getattr(game, "entry_source", None) or "library").strip()
    return source if source in _ENTRY_SOURCES else "library"


def _is_virtual_game_path(path: str | None) -> bool:
    value = (path or "").strip()
    return value.startswith(("manual://", "metadata://", "/virtual/"))


def _should_ignore_game_path(game: Game) -> bool:
    return (
        _entry_source(game) == "library"
        and bool(game.folder_path)
        and not _is_virtual_game_path(game.folder_path)
    )


async def _add_ignore_path_once(session: AsyncSession, game: Game) -> None:
    if not _should_ignore_game_path(game):
        return
    existing = await session.execute(
        select(IgnoreList).where(IgnoreList.path == game.folder_path)
    )
    if existing.scalar_one_or_none() is None:
        session.add(IgnoreList(path=game.folder_path))


def ensure_game_unlocked(game: Game) -> None:
    if game.merged_into_id is not None:
        raise HTTPException(status_code=409, detail="条目已经归并，请刷新游戏库")
    if bool(game.metadata_locked):
        raise HTTPException(status_code=409, detail="元数据已锁定，请先解锁")


def _game_to_summary(game: Game) -> GameSummary:
    """Convert a Game ORM object to a GameSummary schema."""
    platforms = list({v.platform for v in game.versions}) if game.versions else []
    tag_names = [gt.tag.name for gt in game.tags] if game.tags else []
    return GameSummary(
        id=game.id,
        name=game.name,
        company_name=game.company.name if game.company else None,
        developer=game.developer,
        alias=game.alias,
        folder_path=game.folder_path,
        entry_source=_entry_source(game),
        cover_path=game.cover_path,
        is_nsfw=bool(game.is_nsfw),
        platform_summary=", ".join(platforms),
        tag_names=tag_names,
        imported_at=game.imported_at,
        length=game.length or 0,
        length_minutes=game.length_minutes or 0,
        metadata_locked=bool(game.metadata_locked),
    )


def _set_cover_revisions(summaries: list[GameSummary]) -> None:
    directory = Path(load_config().data_path) / 'covers'
    for summary in summaries:
        if not summary.cover_path:
            continue
        name = PureWindowsPath(summary.cover_path).name
        if not name or name == '..':
            continue
        try:
            stat = (directory / name).stat()
        except OSError:
            continue
        summary.cover_revision = f'{stat.st_mtime_ns:x}-{stat.st_size:x}'


async def _summaries(games) -> list[GameSummary]:
    summaries = [_game_to_summary(g) for g in games]
    if any(g.cover_path for g in summaries):
        await asyncio.to_thread(_set_cover_revisions, summaries)
    return summaries


@router.get("", response_model=list[GameSummary])
async def list_games(
    page: int = Query(default=1, ge=1),
    page_size: int = Query(default=50, ge=1, le=200),
    tag: str | None = Query(default=None),
    platform: str | None = Query(default=None),
    root_id: int | None = Query(default=None),
    developer: str | None = Query(default=None),
    has_cover: bool | None = Query(default=None),
    sort: str = Query(default="imported"),
    session: AsyncSession = Depends(get_session),
    user: User = Depends(get_current_user),
):
    """List games with optional filters and sorting.

    Filters: tag, platform, root_id, developer, has_cover
    Sort options: imported (default), name, name_desc, alias, alias_desc,
    company, developer, developer_desc
    """
    query = (
        select(Game)
        .where(Game.is_deleted == False)
        .options(
            joinedload(Game.company),
            selectinload(Game.versions),
            selectinload(Game.tags).joinedload(GameTag.tag),
        )
    )

    if root_id is not None:
        query = query.where(Game.root_id == root_id)
    if platform:
        query = query.where(
            Game.versions.any(GameVersion.platform == platform)
        )
    if developer:
        query = query.where(Game.developer.ilike(f"%{developer}%"))
    if has_cover is not None:
        if has_cover:
            query = query.where(Game.cover_path.isnot(None)).where(Game.cover_path != "")
        else:
            query = query.where(
                (Game.cover_path.is_(None)) | (Game.cover_path == "")
            )

    # Filter by tag name
    if tag:
        query = query.where(
            Game.tags.any(
                GameTag.tag.has(Tag.name == tag)
            )
        )

    # Ordering
    if sort == "company":
        query = query.outerjoin(Game.company).order_by(Company.name.asc().nulls_last(), Game.name.asc())
    elif sort == "developer":
        query = query.order_by(Game.developer.asc().nulls_last(), Game.name.asc())
    elif sort == "developer_desc":
        query = query.order_by(Game.developer.desc().nulls_last(), Game.name.asc())
    elif sort == "name":
        query = query.order_by(Game.name.asc(), Game.imported_at.desc())
    elif sort == "name_desc":
        query = query.order_by(Game.name.desc())
    elif sort == "alias":
        query = query.order_by(
            func.lower(func.coalesce(func.nullif(Game.alias, ""), Game.name)).asc(),
            Game.name.asc(),
        )
    elif sort == "alias_desc":
        query = query.order_by(
            func.lower(func.coalesce(func.nullif(Game.alias, ""), Game.name)).desc(),
            Game.name.asc(),
        )
    else:
        query = query.order_by(Game.imported_at.desc())

    query = query.offset((page - 1) * page_size).limit(page_size)

    result = await session.execute(query)
    games = result.unique().scalars().all()
    return await _summaries(games)


@router.get("/search", response_model=list[GameSummary])
async def search_games(
    q: str = Query(min_length=1),
    page: int = Query(default=1, ge=1),
    page_size: int = Query(default=50, ge=1, le=200),
    tag: str | None = Query(default=None),
    platform: str | None = Query(default=None),
    root_id: int | None = Query(default=None),
    session: AsyncSession = Depends(get_session),
    user: User = Depends(get_current_user),
):
    """Search games by name, alias, folder path, or tag."""
    query = (
        select(Game)
        .where(Game.is_deleted == False)
        .options(
            joinedload(Game.company),
            selectinload(Game.versions),
            selectinload(Game.tags).joinedload(GameTag.tag),
        )
    )

    # Full-text-ish search across name, alias, folder_path, and tag names
    search_term = f"%{q}%"
    query = query.where(
        or_(
            Game.name.ilike(search_term),
            Game.alias.ilike(search_term),
            Game.folder_path.ilike(search_term),
            Game.tags.any(
                GameTag.tag.has(Tag.name.ilike(search_term))
            ),
        )
    )

    if root_id is not None:
        query = query.where(Game.root_id == root_id)
    if platform:
        query = query.where(
            Game.versions.any(GameVersion.platform == platform)
        )
    if tag:
        query = query.where(
            Game.tags.any(GameTag.tag.has(Tag.name == tag))
        )

    query = query.order_by(Game.imported_at.desc())
    query = query.offset((page - 1) * page_size).limit(page_size)

    result = await session.execute(query)
    games = result.unique().scalars().all()
    return await _summaries(games)


@router.get("/{game_id}", response_model=GameDetail)
async def get_game(
    game_id: int,
    session: AsyncSession = Depends(get_session),
    user: User = Depends(get_current_user),
):
    """Get a single game with full details including versions and tags."""
    query = select(Game).options(joinedload(Game.company), selectinload(Game.versions), selectinload(Game.tags).joinedload(GameTag.tag))
    result = await session.execute(query.where(Game.id == game_id))
    game = result.unique().scalar_one_or_none()
    if game is None:
        raise HTTPException(status_code=404, detail="Game not found")

    if game.merged_into_id is not None:
        result = await session.execute(query.where(Game.id == game.merged_into_id, Game.is_deleted.is_(False)))
        game = result.unique().scalar_one_or_none()
        if game is None:
            raise HTTPException(404, "Game not found")
    root = await session.get(RootDirectory, game.root_id) if game.root_id else None
    valid_checksums = await asyncio.to_thread(
        lambda: {v.id for v in game.versions if v.checksum and matches_local_revision(v)}
    )
    return GameDetail(
        id=game.id,
        name=game.name,
        company_name=game.company.name if game.company else None,
        root_id=game.root_id,
        folder_path=game.folder_path,
        entry_source=_entry_source(game),
        cover_path=game.cover_path,
        bg_path=game.bg_path,
        is_nsfw=bool(game.is_nsfw),
        nsfw_manual=bool(game.nsfw_manual),
        developer=game.developer,
        alias=game.alias,
        description=game.description,
        release_date=game.release_date,
        vndb_id=game.vndb_id,
        steam_id=game.steam_id,
        bangumi_id=game.bangumi_id,
        hikarinagi_id=game.hikarinagi_id,
        nextmoe_id=game.nextmoe_id,
        length=game.length or 0,
        length_minutes=game.length_minutes or 0,
        metadata_locked=bool(game.metadata_locked),
        name_locked=bool(game.name_locked),
        is_deleted=game.is_deleted,
        imported_at=game.imported_at,
        updated_at=game.updated_at,
        versions=[
            {
                "id": v.id,
                "platform": v.platform,
                "filename": v.filename,
                "file_path": v.file_path,
                "file_size": v.file_size,
                "source_type": v.source_type,
                "source_id": v.source_id,
                "source_path": v.source_path,
                "library_relative_path": _library_relative_path(root, v),
                "extract_password": v.extract_password,
                "checksum_algo": v.checksum_algo if v.id in valid_checksums else None,
                "checksum": v.checksum if v.id in valid_checksums else None,
            }
            for v in game.versions
        ],
        tags=[
            {
                "id": gt.tag.id,
                "name": gt.tag.name,
                "color": gt.tag.color,
                "created_at": gt.tag.created_at,
                "source": gt.source,
                "weight": gt.weight or 0.0,
                "rating": gt.weight or 0.0,
                "is_spoiler": bool(gt.is_spoiler),
                "spoiler": bool(gt.is_spoiler),
            }
            for gt in sorted(
                game.tags,
                key=lambda gt: (
                    0 if (gt.source or "") == "user" else 1,
                    -(gt.weight or 0.0),
                    gt.tag.name.lower(),
                ),
            )
        ],
    )


def _library_relative_path(root, version):
    if not root or (root.source_type or "local") != (version.source_type or "local") or root.source_id != version.source_id:
        return None
    base = root.source_path if root.source_type == "openlist" else root.path
    raw = version.source_path or version.file_path
    if not base or not raw:
        return None
    path_type = PureWindowsPath if root.source_type != "openlist" and PureWindowsPath(base).drive else PurePosixPath
    try:
        relative = path_type(raw).relative_to(path_type(base))
    except ValueError:
        return None
    if not relative.parts or ".." in relative.parts or relative.name != version.filename:
        return None
    return relative.as_posix()


@router.delete("/{game_id}", response_model=MessageResponse)
async def delete_game(
    game_id: int,
    user: User = Depends(require_admin),
    session: AsyncSession = Depends(get_session),
):
    """Soft-delete a game (admin only)."""
    result = await session.execute(
        select(Game).where(Game.id == game_id)
    )
    game = result.scalar_one_or_none()
    if game is None:
        raise HTTPException(status_code=404, detail="Game not found")
    ensure_game_unlocked(game)

    # Soft delete
    game.is_deleted = True
    game.updated_at = datetime.utcnow()

    await _add_ignore_path_once(session, game)

    await cleanup_empty_companies(session)
    await session.commit()
    logger.info(
        "Game deleted: actor_id=%s game_id=%s name=%s path=%s",
        user.id,
        game.id,
        game.name,
        game.folder_path,
    )
    return MessageResponse(message=f"Game '{game.name}' removed")


class BatchDeleteRequest(BaseModel):
    game_ids: list[int]

@router.post("/batch-delete", response_model=MessageResponse)
async def batch_delete_games(
    body: BatchDeleteRequest,
    user: User = Depends(require_admin),
    session: AsyncSession = Depends(get_session),
):
    """Soft-delete multiple games at once (admin only)."""
    if not body.game_ids:
        return MessageResponse(message="没有要删除的游戏")
    # Single query for all games
    result = await session.execute(
        select(Game).where(Game.id.in_(body.game_ids), Game.merged_into_id.is_(None)))
    games = result.scalars().all()
    paths = {g.folder_path for g in games if _should_ignore_game_path(g)}
    # Batch check ignore list
    if paths:
        ignored = await session.execute(
            select(IgnoreList.path).where(IgnoreList.path.in_(paths)))
        ignored_paths = {row[0] for row in ignored.all()}
    else:
        ignored_paths = set()
    deleted = 0
    skipped_locked = 0
    for game in games:
        if game.metadata_locked:
            skipped_locked += 1
            continue
        game.is_deleted = True
        game.updated_at = datetime.utcnow()
        if _should_ignore_game_path(game) and game.folder_path not in ignored_paths:
            session.add(IgnoreList(path=game.folder_path))
            ignored_paths.add(game.folder_path)
        deleted += 1
    await cleanup_empty_companies(session)
    await session.commit()
    logger.info(
        "Games deleted in batch: actor_id=%s requested=%s deleted=%s skipped_locked=%s",
        user.id,
        len(body.game_ids),
        deleted,
        skipped_locked,
    )
    message = f"已删除 {deleted} 个游戏"
    if skipped_locked:
        message += f"，跳过 {skipped_locked} 个已锁定游戏"
    return MessageResponse(message=message)


class GameCreateTag(BaseModel):
    name: str
    rating: float = 0.0
    is_spoiler: bool = False


class GameCreate(BaseModel):
    name: str
    alias: str | None = None
    entry_source: str | None = None
    source: str | None = None
    source_id: str | None = None
    developer: str | None = None
    description: str | None = None
    release_date: str | None = None
    cover_url: str | None = None
    hero_url: str | None = None
    is_nsfw: bool | None = None
    external_ids: dict[str, str] | None = None
    length: int | None = None
    length_minutes: int | None = None
    tags: list[GameCreateTag] = Field(default_factory=list)


def _clean_create_text(value: str | None, max_length: int | None = None) -> str:
    text = (value or "").strip()
    return text[:max_length] if max_length is not None else text


def _normalize_create_source(body: GameCreate) -> str:
    requested = (body.entry_source or "").strip().lower()
    if requested in _CREATE_ENTRY_SOURCES:
        return requested
    if body.source or body.source_id or body.cover_url or body.hero_url or body.tags:
        return "metadata"
    return "manual"


def _source_id_field(source: str | None) -> str | None:
    return _SOURCE_ID_FIELDS.get((source or "").strip().lower())


def _safe_virtual_path_part(value: str) -> str:
    text = re.sub(r"[^A-Za-z0-9_.-]+", "_", value.strip())
    text = text.strip("._-")
    return text[:160] or "item"


def _virtual_folder_path(entry_source: str, source: str, source_id: str) -> str:
    if entry_source == "metadata" and source and source_id:
        return f"metadata://{_safe_virtual_path_part(source)}/{_safe_virtual_path_part(source_id)}"
    return f"manual://game/{uuid4().hex}"


async def _get_or_create_company(
    session: AsyncSession,
    name: str,
) -> Company | None:
    company_name = _clean_create_text(name, 255)
    if not company_name:
        return None
    result = await session.execute(select(Company).where(Company.name == company_name))
    company = result.scalar_one_or_none()
    if company is None:
        company = Company(name=company_name)
        session.add(company)
        await session.flush()
    return company


async def _apply_create_payload(
    session: AsyncSession,
    game: Game,
    body: GameCreate,
    entry_source: str,
) -> None:
    name = _clean_create_text(body.name, 512)
    source = (body.source or "").strip().lower()
    source_id = _clean_create_text(body.source_id, 64)
    developer = _clean_create_text(body.developer, 512)

    if not game.name_locked:
        game.name = name
    if body.alias and body.alias.strip():
        game.alias = _clean_create_text(body.alias, 512)
    if _entry_source(game) != "library" or entry_source == "library":
        game.entry_source = entry_source
    if developer:
        game.developer = developer
        company = await _get_or_create_company(session, developer)
        if company is not None:
            game.company_id = company.id
    if body.description is not None:
        game.description = _clean_create_text(body.description, 2000)
    if body.release_date is not None:
        game.release_date = _clean_create_text(body.release_date, 64)
    if body.is_nsfw is not None:
        game.is_nsfw = bool(body.is_nsfw)
        game.nsfw_manual = True
    if body.length is not None:
        game.length = max(0, body.length)
    if body.length_minutes is not None:
        game.length_minutes = max(0, body.length_minutes)

    id_field = _source_id_field(source)
    if id_field and source_id:
        setattr(game, id_field, source_id)
    for anchor, external_id in (body.external_ids or {}).items():
        anchor_field = _source_id_field(anchor)
        anchor_value = _clean_create_text(external_id, 64)
        if anchor_field and anchor_value and not getattr(game, anchor_field, None):
            setattr(game, anchor_field, anchor_value)

    tags = [
        ScrapedTag(
            name=_clean_create_text(tag.name, 128),
            rating=tag.rating,
            is_spoiler=tag.is_spoiler,
        )
        for tag in body.tags
        if _clean_create_text(tag.name)
    ]
    scraper_result = ScraperResult(
        title=name,
        developer=developer,
        description=_clean_create_text(body.description, 2000),
        release_date=_clean_create_text(body.release_date, 64),
        cover_url=_clean_create_text(body.cover_url),
        hero_url=_clean_create_text(body.hero_url),
        source_id=source_id,
        source_name=source,
        length=body.length or 0,
        length_minutes=body.length_minutes or 0,
        is_nsfw=body.is_nsfw,
        tags=tags,
    )

    config = load_config()
    client_kwargs = {"timeout": httpx.Timeout(30.0), "trust_env": False}
    if config.proxy:
        client_kwargs["proxy"] = config.proxy
    async with httpx.AsyncClient(**client_kwargs) as client:
        await _apply_result(
            scraper_result,
            source or entry_source,
            game,
            client,
            config.covers_path,
            session,
            config,
            mode="overwrite",
        )
    game.updated_at = datetime.utcnow()


async def _create_game_from_payload(
    body: GameCreate,
    session: AsyncSession,
) -> tuple[Game, bool]:
    name = _clean_create_text(body.name, 512)
    if not name:
        raise HTTPException(status_code=400, detail="游戏名称不能为空")

    entry_source = _normalize_create_source(body)
    source = (body.source or "").strip().lower()
    source_id = _clean_create_text(body.source_id, 64)
    id_field = _source_id_field(source)
    if source and id_field is None:
        raise HTTPException(status_code=400, detail=f"Unknown source: {source}")

    try:
        anchors = identifiers(source, ScraperResult(source_id=source_id, external_ids=body.external_ids or {}))
    except ValueError:
        raise HTTPException(400, '作品编号无效或冲突') from None

    if id_field and source_id:
        existing = await session.execute(
            select(Game).where(getattr(Game, id_field) == source_id, Game.merged_into_id.is_(None))
        )
        candidates = existing.scalars().all()
        if len(candidates) > 1:
            raise HTTPException(409, "多个条目引用该作品，请先在库中核实归属")
        game = candidates[0] if candidates else None
        if game is not None:
            ensure_game_unlocked(game)
            if any((saved := getattr(game, f'{key}_id')) and number(key, saved) != value
                   for key, value in anchors.items()):
                raise HTTPException(409, '来源编号与现有条目冲突，请先核对作品或发行版本')
            game.is_deleted = False
            await _apply_create_payload(session, game, body, entry_source)
            await session.commit()
            await session.refresh(game)
            return game, True

    folder_path = _virtual_folder_path(entry_source, source, source_id)
    existing_path = await session.execute(
        select(Game).where(Game.folder_path == folder_path)
    )
    game = existing_path.scalar_one_or_none()
    if game is not None:
        if game.merged_into_id or any((saved := getattr(game, f'{key}_id')) and number(key, saved) != value
                                      for key, value in anchors.items()):
            raise HTTPException(409, '条目已归并或作品编号冲突，请先核对归属')
        ensure_game_unlocked(game)
        game.is_deleted = False
        await _apply_create_payload(session, game, body, entry_source)
        await session.commit()
        await session.refresh(game)
        return game, True

    game = Game(
        name=name,
        root_id=0,
        folder_path=folder_path,
        entry_source=entry_source,
        is_deleted=False,
        imported_at=datetime.utcnow(),
        updated_at=datetime.utcnow(),
    )
    session.add(game)
    await session.flush()
    await _apply_create_payload(session, game, body, entry_source)
    await session.commit()
    await session.refresh(game)
    return game, False


@router.post("")
async def create_game(
    body: GameCreate,
    user: User = Depends(require_admin),
    session: AsyncSession = Depends(get_session),
):
    """Create a manual or metadata-backed game entry."""
    game, existing = await _create_game_from_payload(body, session)
    logger.info(
        "Game created: actor_id=%s game_id=%s name=%s entry_source=%s updated_existing=%s",
        user.id,
        game.id,
        game.name,
        _entry_source(game),
        existing,
    )
    return {
        "id": game.id,
        "name": game.name,
        "entry_source": _entry_source(game),
        "existing": existing,
    }


class GameUpdate(BaseModel):
    name: str | None = None
    developer: str | None = None
    alias: str | None = None
    description: str | None = None
    release_date: str | None = None
    bg_path: str | None = None
    vndb_id: str | None = None
    steam_id: str | None = None
    bangumi_id: str | None = None
    hikarinagi_id: str | None = None
    nextmoe_id: str | None = None
    is_nsfw: bool | None = None
    nsfw_manual: bool | None = None
    length: int | None = Field(default=None, ge=0)
    length_minutes: int | None = Field(default=None, ge=0)
    tag_names: list[str] | None = None
    tag_source: str | None = None


class VersionUpdate(BaseModel):
    platform: str | None = None
    extract_password: str | None = None


@router.put("/{game_id}")
async def update_game(
    game_id: int,
    body: GameUpdate,
    user: User = Depends(require_admin),
    session: AsyncSession = Depends(get_session),
):
    """Edit game metadata (admin only)."""
    result = await session.execute(select(Game).where(Game.id == game_id))
    game = result.scalar_one_or_none()
    if game is None:
        raise HTTPException(status_code=404, detail="Game not found")
    ensure_game_unlocked(game)

    data = body.model_dump(exclude_unset=True)
    if data.get("is_nsfw") is not None and data.get("nsfw_manual") is None:
        data["nsfw_manual"] = True
    if data.get("nsfw_manual", False) is None:
        data.pop("nsfw_manual", None)
    if data.get("nsfw_manual") is False:
        game.nsfw_image_checked = False
    name_changed = "name" in data and data["name"] != game.name
    company_changed = "company_id" in data and data["company_id"] != game.company_id
    tag_names = data.pop("tag_names", None)
    tag_source = data.pop("tag_source", None)
    if "alias" in data:
        alias = str(data.pop("alias") or "").strip()[:512]
        game.alias = alias or None
    for field, value in data.items():
        setattr(game, field, value)
    if name_changed or company_changed:
        # A manual rename must survive later scans without locking all metadata.
        game.name_locked = True
    if tag_names is not None:
        await _replace_game_tags(session, game, tag_names, tag_source)
    game.updated_at = datetime.utcnow()
    await session.commit()
    logger.info(
        "Game updated: actor_id=%s game_id=%s name=%s fields=%s tags_set=%s",
        user.id,
        game.id,
        game.name,
        sorted(data.keys()),
        tag_names is not None,
    )
    return {"message": "更新成功"}


class MetadataLockUpdate(BaseModel):
    locked: bool


class NameLockUpdate(BaseModel):
    locked: bool


@router.put("/{game_id}/name-lock", response_model=dict)
async def set_game_name_lock(
    game_id: int,
    body: NameLockUpdate,
    user: User = Depends(require_admin),
    session: AsyncSession = Depends(get_session),
):
    """Prevent scans from overwriting a manually chosen name/company."""
    result = await session.execute(select(Game).where(Game.id == game_id))
    game = result.scalar_one_or_none()
    if game is None:
        raise HTTPException(status_code=404, detail="Game not found")

    game.name_locked = bool(body.locked)
    game.updated_at = datetime.utcnow()
    await session.commit()
    logger.info(
        "Game name lock changed: actor_id=%s game_id=%s locked=%s",
        user.id,
        game.id,
        game.name_locked,
    )
    return {
        "message": "名称已锁定" if game.name_locked else "名称已解锁",
        "name_locked": bool(game.name_locked),
    }


@router.put("/{game_id}/metadata-lock", response_model=dict)
async def set_game_metadata_lock(
    game_id: int,
    body: MetadataLockUpdate,
    user: User = Depends(require_admin),
    session: AsyncSession = Depends(get_session),
):
    """Lock or unlock a game's metadata (admin only)."""
    result = await session.execute(select(Game).where(Game.id == game_id))
    game = result.scalar_one_or_none()
    if game is None:
        raise HTTPException(status_code=404, detail="Game not found")

    game.metadata_locked = bool(body.locked)
    game.updated_at = datetime.utcnow()
    await session.commit()
    logger.info(
        "Game metadata lock changed: actor_id=%s game_id=%s locked=%s",
        user.id,
        game.id,
        game.metadata_locked,
    )
    return {
        "message": "已锁定" if game.metadata_locked else "已解锁",
        "metadata_locked": bool(game.metadata_locked),
    }


class BatchMetadataLockRequest(BaseModel):
    game_ids: list[int]
    locked: bool


@router.post("/batch-metadata-lock", response_model=dict)
async def batch_set_game_metadata_lock(
    body: BatchMetadataLockRequest,
    user: User = Depends(require_admin),
    session: AsyncSession = Depends(get_session),
):
    """Lock or unlock metadata for multiple games at once (admin only)."""
    if not body.game_ids:
        return {"message": "没有要操作的游戏", "changed": 0, "skipped": 0}

    result = await session.execute(
        select(Game).where(Game.id.in_(body.game_ids))
    )
    games = result.scalars().all()
    changed = 0
    skipped = 0
    for game in games:
        if bool(game.metadata_locked) == body.locked:
            skipped += 1
            continue
        game.metadata_locked = body.locked
        game.updated_at = datetime.utcnow()
        changed += 1
    await session.commit()
    logger.info(
        "Game metadata lock changed in batch: actor_id=%s requested=%s locked=%s changed=%s skipped=%s",
        user.id,
        len(body.game_ids),
        body.locked,
        changed,
        skipped,
    )
    action = "锁定" if body.locked else "解锁"
    message = f"已{action} {changed} 个游戏"
    if skipped:
        message += f"，{skipped} 个已是{action}状态"
    return {"message": message, "changed": changed, "skipped": skipped}


async def _replace_game_tags(
    session: AsyncSession,
    game: Game,
    tag_names: list[str],
    source: str | None,
) -> None:
    source_name = str(source or "metadata").strip()[:32] or "metadata"
    if site(source_name) in SITES or source_name == 'metadata':
        await _apply_scraped_tags(session, game, source_name, [ScrapedTag(name=n) for n in tag_names],
                                  overwrite=True, replace_existing=True)
        return
    normalized: list[str] = []
    seen: set[str] = set()
    for raw_name in tag_names:
        name = str(raw_name or "").strip()
        key = name.casefold()
        if not name or key in seen:
            continue
        seen.add(key)
        normalized.append(name)

    existing_result = await session.execute(
        select(GameTag).where(GameTag.game_id == game.id)
    )
    for assoc in existing_result.scalars():
        await session.delete(assoc)
    await session.flush()

    for name in normalized:
        tag_result = await session.execute(select(Tag).where(Tag.name == name))
        tag = tag_result.scalar_one_or_none()
        if tag is None:
            tag = Tag(name=name)
            session.add(tag)
            await session.flush()
        assoc_result = await session.execute(
            select(GameTag).where(
                GameTag.game_id == game.id,
                GameTag.tag_id == tag.id,
            )
        )
        if assoc_result.scalar_one_or_none() is None:
            session.add(GameTag(game_id=game.id, tag_id=tag.id, source=source_name))


@router.put("/{game_id}/versions/{version_id}")
async def update_version(
    game_id: int,
    version_id: int,
    body: VersionUpdate,
    user: User = Depends(require_admin),
    session: AsyncSession = Depends(get_session),
):
    """Edit a game version's platform and extraction password (admin only)."""
    game_result = await session.execute(select(Game).where(Game.id == game_id))
    game = game_result.scalar_one_or_none()
    if game is None:
        raise HTTPException(status_code=404, detail="Game not found")
    ensure_game_unlocked(game)

    result = await session.execute(
        select(GameVersion).where(GameVersion.id == version_id, GameVersion.game_id == game_id)
    )
    version = result.scalar_one_or_none()
    if version is None:
        raise HTTPException(status_code=404, detail="Version not found")

    if body.platform is not None:
        platform_value = body.platform.strip()
        if not platform_value:
            raise HTTPException(status_code=400, detail="平台不能为空")
        exists = (
            await session.execute(
                select(PlatformCategory.id).where(
                    PlatformCategory.name == platform_value
                )
            )
        ).scalar_one_or_none()
        if exists is None:
            allowed = (
                await session.execute(
                    select(PlatformCategory.name).order_by(
                        PlatformCategory.is_system, PlatformCategory.sort_order
                    )
                )
            ).scalars().all()
            raise HTTPException(
                status_code=400,
                detail=f"Invalid platform. Allowed: {', '.join(allowed)}",
            )
        version.platform = platform_value
        version.platform_is_fallback = False
        game.updated_at = datetime.utcnow()

    if body.extract_password is not None:
        password = body.extract_password.strip()
        version.extract_password = password or None

    await session.commit()
    logger.info(
        "Game version updated: actor_id=%s game_id=%s version_id=%s platform=%s extract_password_set=%s",
        user.id,
        game_id,
        version_id,
        version.platform,
        bool(version.extract_password),
    )
    return {
        "message": "Version updated",
        "version": {
            "id": version.id,
            "platform": version.platform,
            "filename": version.filename,
            "file_path": version.file_path,
            "file_size": version.file_size,
            "extract_password": version.extract_password,
        },
    }


@router.post("/{game_id}/versions/{version_id}/move")
async def move_version(
    game_id: int,
    version_id: int,
    to_game_id: int,
    user: User = Depends(require_admin),
    session: AsyncSession = Depends(get_session),
):
    """Move a game version to another game (admin only)."""
    result = await session.execute(
        select(GameVersion).where(GameVersion.id == version_id, GameVersion.game_id == game_id)
    )
    version = result.scalar_one_or_none()
    if version is None:
        raise HTTPException(status_code=404, detail="版本未找到")

    from_game = await session.execute(select(Game).where(Game.id == game_id))
    from_g = from_game.scalar_one_or_none()
    if from_g is None:
        raise HTTPException(status_code=404, detail="游戏未找到")
    ensure_game_unlocked(from_g)

    # Verify target game exists
    target = await session.execute(select(Game).where(Game.id == to_game_id))
    to_g = target.scalar_one_or_none()
    if to_g is None:
        raise HTTPException(status_code=404, detail="目标游戏未找到")
    ensure_game_unlocked(to_g)

    version.game_id = to_game_id
    await session.flush()

    # Clean up source game if it has no versions left
    remaining = await session.execute(
        select(func.count(GameVersion.id)).where(GameVersion.game_id == game_id)
    )
    if remaining.scalar() == 0 and _entry_source(from_g) == "library":
        from_g.is_deleted = True
        from_g.updated_at = datetime.utcnow()
        await _add_ignore_path_once(session, from_g)

    await cleanup_empty_companies(session)
    await session.commit()
    logger.info(
        "Game version moved: actor_id=%s version_id=%s from_game_id=%s to_game_id=%s",
        user.id,
        version_id,
        game_id,
        to_game_id,
    )
    return {"message": "版本已移动"}


@router.post("/{from_id}/merge/{to_id}")
async def merge_games(
    from_id: int,
    to_id: int,
    user: User = Depends(require_admin),
    session: AsyncSession = Depends(get_session),
):
    """Merge game A into game B: move all versions and delete game A (admin only)."""
    from_g = (await session.execute(select(Game).where(Game.id == from_id))).scalar_one_or_none()
    to_g = (await session.execute(select(Game).where(Game.id == to_id))).scalar_one_or_none()
    if from_g is None or to_g is None:
        raise HTTPException(status_code=404, detail="游戏未找到")
    if from_g.id == to_g.id:
        raise HTTPException(status_code=400, detail="不能合并到自身")
    ensure_game_unlocked(from_g)
    ensure_game_unlocked(to_g)

    # Move all versions
    versions = await session.execute(
        select(GameVersion).where(GameVersion.game_id == from_id)
    )
    for v in versions.scalars().all():
        v.game_id = to_id

    # Soft delete source game
    await session.execute(update(Game).where(Game.merged_into_id == from_id).values(merged_into_id=to_id))
    from_g.is_deleted = True
    from_g.updated_at = datetime.utcnow()
    if from_g.root_id == to_g.root_id and _entry_source(from_g) == _entry_source(to_g) == 'library':
        from_g.merged_into_id = to_g.id
    else:
        await _add_ignore_path_once(session, from_g)

    await cleanup_empty_companies(session)
    await session.commit()
    logger.info(
        "Games merged: actor_id=%s from_game_id=%s to_game_id=%s",
        user.id,
        from_id,
        to_id,
    )
    return {"message": "合并完成"}
