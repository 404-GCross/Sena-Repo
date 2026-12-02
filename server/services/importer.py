"""Importer — orchestrates scan → clean → DB insert for a root directory."""

from __future__ import annotations

import asyncio, logging
from datetime import datetime
from pathlib import Path

from sqlalchemy import delete, func, select
from sqlalchemy.ext.asyncio import AsyncSession

from config import Config
from models.game import Company, Game, GameVersion, GameTag
from models.file_source import FileSource
from models.root_directory import RootDirectory
from models.tag import Tag
from models.scrape_job import ACTIVE_SCRAPE, ScrapeJob
from services.cleaner import normalize_company_name, _clean_name
from services.platforms import load_platform_rules
from utils.regex_patterns import DEFAULT_PLATFORM, match_platform_rule
from services.file_source import adapter_from_source, canonical_source_path
from services.scanner import SourceUnavailable, scan_root, scan_source, get_ignore_paths, normalize_game_depth
from services.task_stop import checkpoint
from services.library_identity import directory_owner, reconcile_library

logger = logging.getLogger(__name__)


async def clear_scanned_games(
    session: AsyncSession, root_ids: list[int] | None = None
) -> int:
    active = (
        await session.execute(
            select(ScrapeJob.id)
            .where(ScrapeJob.status.in_(ACTIVE_SCRAPE))
            .limit(1)
        )
    ).first()
    if active:
        raise ValueError("刮削任务正在运行，请结束后再清空重扫")
    query = select(Game.id, Game.merged_into_id).where(
        Game.entry_source == "library",
        Game.metadata_locked.is_(False),
        Game.name_locked.is_(False),
    )
    if root_ids is not None:
        query = query.where(Game.root_id.in_(root_ids))
    eligible = dict((await session.execute(query)).all())
    ids = [key for key, owner in eligible.items() if not owner or owner in eligible]
    if ids:
        await session.execute(delete(GameTag).where(GameTag.game_id.in_(ids)))
        await session.execute(delete(GameVersion).where(GameVersion.game_id.in_(ids)))
        await session.execute(delete(Game).where(Game.id.in_(ids)))
    await cleanup_empty_companies(session)
    return len(ids)


def scanner_ignore_paths(
    source_type: str, source_id: int | None, paths: set[str]
) -> set[str]:
    """Translate stored canonical paths into what the scanner reports.

    OpenList game rows store ``openlist://<source>/<remote>`` while the source
    adapter lists bare ``/<remote>`` paths.
    """
    if source_type != "openlist":
        return set(paths)
    prefix = f"openlist://{source_id or 0}"
    return {path[len(prefix):] for path in paths if path.startswith(prefix)}


async def read_root_snapshot(root, config, session):
    ignore_paths = await get_ignore_paths(session)

    source_type = root.source_type or "local"
    source_path = root.source_path or root.path
    ignore_paths = scanner_ignore_paths(source_type, root.source_id, ignore_paths)
    source_model = None
    if source_type == "openlist" and root.source_id:
        source_result = await session.execute(select(FileSource).where(FileSource.id == root.source_id))
        source_model = source_result.scalar_one_or_none()

    # Scan the filesystem/source in a thread pool so slow/remote storage doesn't block the event loop
    scan_structure = getattr(config, "_scan_structure", "company_game")
    scan_depth = normalize_game_depth(scan_structure, getattr(config, "_scan_depth", None))
    logger.info(
        "Scanning root id=%s type=%s path=%s structure=%s depth=%s",
        root.id,
        source_type,
        source_path,
        scan_structure,
        scan_depth,
    )
    if source_type == "local":
        return await asyncio.to_thread(
            scan_root, source_path, ignore_paths, scan_structure, scan_depth
        )
    adapter = adapter_from_source(source_model, source_type)
    return await asyncio.to_thread(
        scan_source, adapter, source_path, ignore_paths, scan_structure, scan_depth
    )


class UnexpectedEmptyRoot(SourceUnavailable):
    def __init__(self, root_id):
        super().__init__(
            f"目录 #{root_id} 此前有游戏，本次为空；请检查挂载，原记录已保留"
        )
        self.root_id = root_id


async def guard_empty_root(root_id, has_entries, session):
    if (
        not has_entries
        and await session.scalar(
            select(Game.id)
            .where(
                Game.root_id == root_id,
                Game.entry_source == "library",
                Game.is_deleted.is_(False),
            )
            .limit(1)
        )
        is not None
    ):
        raise UnexpectedEmptyRoot(root_id)


async def verified_snapshots(roots, config, session):
    snapshots = {}
    for root in roots:
        snapshot = await read_root_snapshot(root, config, session)
        checkpoint()
        await guard_empty_root(
            root.id, any(c.games for c in snapshot.companies), session
        )
        snapshots[root.id] = snapshot
    if not snapshots:
        raise SourceUnavailable("没有可验证的游戏根目录，未执行清理")
    return snapshots


async def import_from_root(
    root_id: int,
    config: Config,
    session: AsyncSession,
    *,
    scan_override=None,
    preserve_unseen: bool = False,
    confirm_empty: bool = False,
) -> dict:
    root = await session.get(RootDirectory, root_id)
    if root is None:
        raise ValueError(f"Root directory with id {root_id} not found")
    source_type = root.source_type or "local"
    scan_result = (
        scan_override
        if scan_override is not None
        else await read_root_snapshot(root, config, session)
    )
    checkpoint()

    discovered_games = sum(len(company.games) for company in scan_result.companies)
    if confirm_empty and discovered_games:
        raise SourceUnavailable("目录已恢复非空，未执行清理；请重新扫描")
    if not confirm_empty and not preserve_unseen:
        await guard_empty_root(root_id, discovered_games, session)
    discovered_archives = sum(
        len(game.archives)
        for company in scan_result.companies
        for game in company.games
    )
    logger.info(
        "Scan discovered root id=%s companies=%s games=%s archives=%s",
        root.id,
        len(scan_result.companies),
        discovered_games,
        discovered_archives,
    )

    stats = {"new_games": 0, "updated_games": 0, "new_versions": 0, "total": 0}
    await reconcile_library(session, [root.id])
    seen_game_ids = set()
    ignored = await get_ignore_paths(session)
    existing_versions = await session.execute(select(GameVersion, Game).join(Game, Game.id == GameVersion.game_id)
                                              .where(Game.root_id == root.id, Game.is_deleted.is_(False)))
    owners_by_file = {(v.source_path or v.file_path): g for v, g in existing_versions}
    known_paths = set(await session.scalars(select(Game.folder_path).where(Game.root_id == root.id)))
    platform_rules = await load_platform_rules(session, config)

    for company_folder in scan_result.companies:
        # Upsert company
        company_name = normalize_company_name(company_folder.name)
        company = await _upsert_company(session, company_name)

        # Upsert company as a tag (auto-tag feature)
        company_tag = await _upsert_tag(session, company_name)

        for game_folder in company_folder.games:
            checkpoint()
            # Upsert game
            canonical_game_path = canonical_source_path(source_type, root.source_id, game_folder.path)
            game = None if canonical_game_path in known_paths else directory_owner(game_folder, owners_by_file)
            if game is None:
                game = await _upsert_game(
                    session, name=game_folder.name, company_id=company.id,
                    root_id=root.id, folder_path=canonical_game_path, developer=company_name,
                )
            if game.merged_into_id is not None:
                owner = await session.get(Game, game.merged_into_id)
                if owner is None or owner.root_id != root_id or owner.folder_path in ignored:
                    continue
                game = owner
                game.is_deleted = False
            seen_game_ids.add(game.id)

            version_count = 0
            for archive in game_folder.archives:
                checkpoint()
                matched_platform = match_platform_rule(archive.filename, platform_rules)

                # Upsert version
                created = await _upsert_version(
                    session,
                    game_id=game.id,
                    platform=matched_platform or DEFAULT_PLATFORM,
                    platform_is_fallback=matched_platform is None,
                    allow_platform_update=not game.metadata_locked,
                    filename=archive.filename,
                    file_path=canonical_source_path(source_type, root.source_id, archive.filepath),
                    file_size=archive.file_size,
                    source_type=source_type,
                    source_id=root.source_id,
                    source_path=archive.filepath,
                )
                if created:
                    version_count += 1

            # Auto-tag with company name
            await _ensure_game_tag(session, game.id, company_tag.id)

            stats["new_versions"] += version_count
            stats["total"] += 1

    # Detect orphaned games (exist in DB but folder no longer on disk)
    checkpoint()
    scanned_paths = {
        canonical_source_path(source_type, root.source_id, g.path)
        for c in scan_result.companies for g in c.games
    }
    all_games = await session.execute(
        select(Game).where(
            Game.root_id == root_id,
            Game.entry_source == "library",
            Game.is_deleted == False,
        )
    )
    orphans = 0
    for game in all_games.scalars().all():
        if not preserve_unseen and game.id not in seen_game_ids and game.folder_path and game.folder_path not in scanned_paths:
            if (confirm_empty and not scanned_paths) or source_type != "local" or not Path(game.folder_path).exists():
                game.is_deleted = True
                game.updated_at = datetime.utcnow()
                orphans += 1
    if orphans:
        await session.flush()

    # Count total games from this root
    count_result = await session.execute(
        select(Game).where(
            Game.root_id == root_id,
            Game.entry_source == "library",
            Game.is_deleted == False,
        )
    )
    stats["total_games"] = len(count_result.scalars().all())
    stats["orphaned"] = orphans
    logger.info("Import finished root id=%s stats=%s", root.id, stats)

    # Clean up companies that no longer have any games
    await cleanup_empty_companies(session)
    checkpoint()
    await session.commit()

    return stats


async def cleanup_empty_companies(session: AsyncSession) -> int:
    """Delete companies that have zero games after import/delete."""
    # Find companies with no non-deleted games
    sub = select(func.count(Game.id)).where(
        Game.company_id == Company.id,
        Game.is_deleted == False,
    ).correlate(Company).scalar_subquery()
    result = await session.execute(
        select(Company).where(sub == 0)
    )
    empty = result.scalars().all()
    for c in empty:
        await session.delete(c)
    if empty:
        await session.flush()
    return len(empty)


async def _upsert_company(session: AsyncSession, name: str) -> Company:
    """Get or create a Company by name."""
    result = await session.execute(
        select(Company).where(Company.name == name)
    )
    company = result.scalar_one_or_none()
    if company is None:
        company = Company(name=name)
        session.add(company)
        await session.flush()
    return company


async def _upsert_tag(session: AsyncSession, name: str) -> Tag:
    """Get or create a Tag by name."""
    result = await session.execute(
        select(Tag).where(Tag.name == name)
    )
    tag = result.scalar_one_or_none()
    if tag is None:
        tag = Tag(name=name)
        session.add(tag)
        await session.flush()
    return tag


async def _upsert_game(
    session: AsyncSession,
    name: str,
    company_id: int,
    root_id: int,
    folder_path: str,
    developer: str | None = None,
) -> Game:
    """Get or create a Game by folder_path (unique key)."""
    result = await session.execute(
        select(Game).where(Game.folder_path == folder_path)
    )
    game = result.scalar_one_or_none()
    clean_name = _clean_name(name)
    if game is None:
        game = Game(
            name=clean_name,
            company_id=company_id,
            root_id=root_id,
            folder_path=folder_path,
            entry_source="library",
            developer=developer,
        )
        session.add(game)
        await session.flush()
    else:
        if game.merged_into_id is not None:
            return game
        # Update fields if changed, restore if previously deleted
        if not game.metadata_locked and not game.name_locked:
            # Several source folders can point at a single verified catalog record.
            different = game.name != clean_name or game.company_id != company_id
            grouped = different and await session.scalar(select(Game.id).where(Game.merged_into_id == game.id).limit(1))
            if not grouped:
                game.name = clean_name
                game.company_id = company_id
                if game.developer is None and developer:
                    game.developer = developer
        game.entry_source = "library"
        game.is_deleted = False
        game.updated_at = datetime.utcnow()
    return game


async def _upsert_version(
    session: AsyncSession,
    game_id: int,
    platform: str,
    filename: str,
    file_path: str,
    file_size: int,
    source_type: str = "local",
    source_id: int | None = None,
    source_path: str | None = None,
    platform_is_fallback: bool = False,
    allow_platform_update: bool = True,
) -> bool:
    """Create a GameVersion if one with same file_path doesn't exist.
    Returns True if a new version was created.
    """
    result = await session.execute(
        select(GameVersion).where(GameVersion.file_path == file_path)
    )
    existing = result.scalar_one_or_none()
    if existing is not None:
        checksum_stale = (
            existing.file_size != file_size
            or existing.source_type != source_type
            or existing.source_id != source_id
            or (existing.source_path or existing.file_path) != (source_path or file_path)
        )
        if checksum_stale:
            existing.checksum_algo = None
            existing.checksum = None
            existing.checksum_updated_at = None
        if (
            allow_platform_update
            and existing.platform_is_fallback
            and not platform_is_fallback
        ):
            existing.platform = platform
            existing.platform_is_fallback = False
        # Update size if changed
        existing.file_size = file_size
        existing.source_type = source_type
        existing.source_id = source_id
        existing.source_path = source_path or file_path
        return False

    version = GameVersion(
        game_id=game_id,
        platform=platform,
        platform_is_fallback=platform_is_fallback,
        filename=filename,
        file_path=file_path,
        source_type=source_type,
        source_id=source_id,
        source_path=source_path or file_path,
        file_size=file_size,
    )
    session.add(version)
    return True


async def _ensure_game_tag(session: AsyncSession, game_id: int, tag_id: int):
    """Ensure a game has a specific tag (no-op if already exists)."""
    result = await session.execute(
        select(GameTag).where(
            GameTag.game_id == game_id,
            GameTag.tag_id == tag_id,
        )
    )
    if result.scalar_one_or_none() is None:
        session.add(GameTag(game_id=game_id, tag_id=tag_id))
