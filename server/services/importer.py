"""Importer — orchestrates scan → clean → DB insert for a root directory."""

from __future__ import annotations

import asyncio, logging
from datetime import datetime
from pathlib import Path, PurePosixPath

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
from services.scanner import ArchiveFile, GameFolder, SourceUnavailable, scan_root, scan_source, get_ignore_paths, normalize_game_depth
from services.task_stop import checkpoint
from services.library_identity import directory_owner, reconcile_library
from utils.file_utils import is_archive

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
    return {path[len(prefix):] for path in paths if path.startswith(prefix + '/')}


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
    inventory: list[dict] | None = None,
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
    existing_versions = (await session.execute(select(GameVersion, Game).join(Game, Game.id == GameVersion.game_id)
                                               .where(Game.root_id == root.id))).all()
    owners_by_file = {}
    versions_by_file = {}
    ambiguous = set()
    for version, owner in existing_versions:
        path = version.source_path or version.file_path
        if path in versions_by_file or version.source_type != source_type or version.source_id != root.source_id:
            ambiguous.add(path)
        versions_by_file[path] = version
        owners_by_file[path] = owner
    known_paths = {g.folder_path: g for g in await session.scalars(select(Game).where(Game.root_id == root.id))}
    platform_rules = await load_platform_rules(session, config)
    def canonical(path):
        return canonical_source_path(source_type, root.source_id, path)

    # The regular pass in an agent scan deliberately excludes cached/assigned files.
    observed = {a.filepath: a for company in scan_result.companies for folder in company.games for a in folder.archives}
    loose = {canonical(g.path) for c in scan_result.companies for g in c.games if not g.archives}
    for item in inventory or []:
        if item['archive']:
            observed.setdefault(item['path'], ArchiveFile(Path(item['path']).name, item['path'], item['size'], item['modified']))
        elif item['relative'].lower().endswith('.exe'):
            loose.add(canonical(str(Path(item['path']).parent)))

    def protected(path):
        return any(path == p or path.startswith(p.rstrip('/') + '/') for p in ignored)

    occupied = set(await session.scalars(select(GameVersion.file_path).join(Game).where(Game.root_id != root.id)))
    occupied.update(await session.scalars(select(Game.folder_path).where(Game.root_id != root.id)))
    updated = set()
    for path, archive in observed.items():
        owner = owners_by_file.get(path)
        if (owner is None or path in ambiguous or protected(owner.folder_path) or protected(canonical(path))
                or owner.entry_source != 'library' or owner.merged_into_id is not None):
            continue
        if owner.is_deleted:
            if owner.metadata_locked or owner.name_locked or owner.nsfw_manual:
                continue
            owner.is_deleted = False
            updated.add(owner.id)
        seen_game_ids.add(owner.id)
        platform = match_platform_rule(archive.filename, platform_rules)
        version = versions_by_file[path]
        if update_version_file(version, archive, source_type, root.source_id, platform, owner):
            updated.add(owner.id)

    for company_folder in scan_result.companies:
        # Upsert company
        company_name = normalize_company_name(company_folder.name)
        company = await _upsert_company(session, company_name)

        # Upsert company as a tag (auto-tag feature)
        company_tag = await _upsert_tag(session, company_name)

        queue = list(reversed(company_folder.games))
        while queue:
            game_folder = queue.pop()
            checkpoint()
            canonical_game_path = canonical(game_folder.path)
            if canonical_game_path in occupied or protected(canonical_game_path):
                continue
            pending = [a for a in game_folder.archives if a.filepath not in owners_by_file
                       and canonical(a.filepath) not in occupied and not protected(canonical(a.filepath))]
            if game_folder.archives and not pending:
                stats['total'] += 1
                continue
            game = known_paths.get(canonical_game_path)
            # Do not attach an unrelated new archive to a folder already split across works.
            conflict = any(a.filepath in ambiguous or canonical(a.filepath) in occupied for a in game_folder.archives)
            locked = game and (game.name_locked or game.metadata_locked or game.nsfw_manual)
            if locked and game.is_deleted:
                continue
            if pending and (conflict or locked or (not game_folder.verified and len(pending) < len(game_folder.archives))):
                verified = None if conflict or locked else directory_owner(game_folder, owners_by_file)
                if verified is None:
                    for archive in reversed(pending):
                        if archive.filepath != game_folder.path:
                            queue.append(GameFolder(Path(archive.filename).stem, archive.filepath, [archive]))
                    continue
                game = verified
            if game is not None and (game.entry_source != 'library' or protected(game.folder_path)):
                continue
            if game is not None and game.is_deleted and not game.merged_into_id:
                game = None
            if game is None:
                is_new = canonical_game_path not in known_paths
                game = await _upsert_game(
                    session, name=game_folder.name, company_id=company.id,
                    root_id=root.id, folder_path=canonical_game_path, developer=company_name,
                )
                if is_new:
                    stats['new_games'] += 1
                else:
                    updated.add(game.id)
            if game.merged_into_id is not None:
                owner = await session.get(Game, game.merged_into_id)
                if (owner is None or owner.root_id != root_id or protected(owner.folder_path)
                        or owner.metadata_locked or owner.name_locked or owner.nsfw_manual):
                    continue
                game = owner
                game.is_deleted = False
            known_paths[canonical_game_path] = game
            seen_game_ids.add(game.id)

            version_count = 0
            for archive in pending:
                checkpoint()
                matched_platform = match_platform_rule(archive.filename, platform_rules)

                # Upsert version
                session.add(GameVersion(
                    game_id=game.id,
                    platform=matched_platform or DEFAULT_PLATFORM,
                    platform_is_fallback=matched_platform is None,
                    filename=archive.filename,
                    file_path=canonical_source_path(source_type, root.source_id, archive.filepath),
                    file_size=archive.file_size,
                    source_type=source_type,
                    source_id=root.source_id,
                    source_path=archive.filepath,
                    source_revision=archive.revision,
                ))
                version_count += 1
                owners_by_file[archive.filepath] = game

            # Auto-tag with company name
            await _ensure_game_tag(session, game.id, company_tag.id)

            stats["new_versions"] += version_count
            stats["total"] += 1

    # Detect orphaned games (exist in DB but folder no longer on disk)
    checkpoint()
    complete = inventory is not None or (not preserve_unseen and scan_result.complete)
    removed = set()
    stats['removed_versions'] = 0
    if complete and (observed or confirm_empty):
        base = PurePosixPath(root.source_path or root.path)
        depth = normalize_game_depth(getattr(config, '_scan_structure', 'company_game'), getattr(config, '_scan_depth', None))
        for version, owner in existing_versions:
            path = version.source_path or version.file_path
            if (path in observed or path in ambiguous or owner.is_deleted or owner.entry_source != 'library' or
                    owner.metadata_locked or owner.name_locked or owner.nsfw_manual or
                    protected(owner.folder_path) or protected(version.file_path) or
                    version.source_type != source_type or version.source_id != root.source_id or
                    not is_archive(path) or not PurePosixPath(path).is_relative_to(base)):
                continue
            if inventory is None and len(PurePosixPath(path).relative_to(base).parts) < depth:
                continue
            if source_type == 'local':
                try:
                    Path(path).stat()
                    continue
                except FileNotFoundError:
                    pass
                except OSError as exc:
                    raise SourceUnavailable('文件状态无法核实，已保留版本') from exc
            await session.delete(version)
            stats['removed_versions'] += 1
            removed.add(owner.id)
        await session.flush()
    stats['updated_games'] = len(updated | removed)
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
        if game.metadata_locked or game.name_locked or game.nsfw_manual or protected(game.folder_path):
            continue
        if game.id in removed and game.folder_path not in loose and not await session.scalar(
                select(GameVersion.id).where(GameVersion.game_id == game.id).limit(1)):
            game.is_deleted = True
            orphans += 1
        elif (complete and not preserve_unseen and game.id not in seen_game_ids and game.folder_path
              and game.folder_path not in scanned_paths and not await session.scalar(
                  select(GameVersion.id).where(GameVersion.game_id == game.id).limit(1))):
            if (confirm_empty and not scanned_paths) or (source_type == 'local' and not Path(game.folder_path).exists()):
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


def update_version_file(version, archive, source_type, source_id, platform, owner):
    changed = (version.file_size, version.source_revision, version.source_type, version.source_id,
               version.source_path) != (archive.file_size, archive.revision, source_type, source_id, archive.filepath)
    if changed or not archive.revision:
        version.checksum_algo = version.checksum = version.checksum_updated_at = None
    if platform and version.platform_is_fallback and not (owner.metadata_locked or owner.name_locked):
        version.platform = platform
        version.platform_is_fallback = False
        changed = True
    version.source_revision = archive.revision
    version.source_type, version.source_id = source_type, source_id
    version.source_path, version.file_size = archive.filepath, archive.file_size
    return changed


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
