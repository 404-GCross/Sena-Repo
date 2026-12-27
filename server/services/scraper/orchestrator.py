"""Regular metadata lookup and per-game transactional publication."""

from __future__ import annotations

import asyncio
import ipaddress
import logging
import tempfile
from datetime import datetime
from pathlib import Path
from urllib.parse import urlparse

import httpx
from sqlalchemy import or_, select, update
from sqlalchemy.ext.asyncio import AsyncSession
from sqlalchemy.orm import selectinload

from config import normalize_scraper_config, reload_persisted_scraper_config
from models.game import Game, GameTag, GameVersion
from models.root_directory import RootDirectory
from models.scrape_job import ACTIVE_SCRAPE, JobStatus, ScrapeItem, ScrapeJob
from models.tag import Tag
from services.game_images import _prune_unreferenced, _publish
from services.oauth_tokens import OAuthTokenError, token_provider_for_user
from services.task_stop import TaskStopped, checkpoint, stop_scope

from .bangumi import BangumiScraper
from .base import build_alias_value, edition_keys
from .hikarinagi import HikarinagiScraper
from .matching import Outcome, SITES, anchors, identifiers, match_game, site
from .media import choose_images, fetch_image, same_content, valid_image
from .nextmoe import NextMoeScraper
from .steam import SteamScraper
from .vndb_kana import VndbKanaScraper, VndbTitlesScraper

logger = logging.getLogger(__name__)
_SCRAPER_SEARCH_TIMEOUT = 45
_GAME_SCRAPE_TIMEOUT = 300
_PLAYTIME_SOURCES = {"vndb_kana", "vndb", "nextmoe"}
_MODES = {"missing", "metadata", "images", "overwrite"}
RETRYABLE = {"partial", "unmatched", "image_failed", "source_error", "failed"}


async def _is_public_http_url(url: str) -> bool:
    parsed = urlparse(url)
    if parsed.scheme not in {"http", "https"} or not parsed.hostname or parsed.username is not None:
        return False
    try:
        addresses = await asyncio.wait_for(asyncio.get_running_loop().getaddrinfo(parsed.hostname, None), 3)
        ips = [ipaddress.ip_address(addr[4][0]) for addr in addresses]
        return bool(ips) and all(ip.is_global and not ip.is_multicast and not ip.is_reserved for ip in ips)
    except (OSError, ValueError, asyncio.TimeoutError):
        return False


def _build_scrapers(config, *, hikarinagi_user_id=None):
    reload_persisted_scraper_config(config)
    s = config.scrapers
    normalize_scraper_config(s)

    def provider(key):
        return token_provider_for_user(hikarinagi_user_id, key) if hikarinagi_user_id is not None else None

    builders = {
        "hikarinagi": lambda: HikarinagiScraper(
            proxy=config.proxy,
            client_id=s.hikarinagi_client_id,
            client_secret=s.hikarinagi_client_secret,
            scope=s.hikarinagi_scope,
            token_provider=provider("hikarinagi"),
        ),
        "vndb_kana": lambda: VndbKanaScraper(proxy=config.proxy, token=s.vndb_token),
        "bangumi": lambda: BangumiScraper(proxy=config.proxy, token=s.bangumi_token),
        "steam": lambda: SteamScraper(proxy=config.proxy),
        "nextmoe": lambda: NextMoeScraper(
            proxy=config.proxy, api_key=s.nextmoe_api_key, token_provider=provider("nextmoe")
        ),
    }
    scrapers = []
    for source in s.scraper_order:
        if source in s.enabled_scrapers:
            scrapers.append(builders[source]())
            if source == "vndb_kana":
                scrapers.append(VndbTitlesScraper(proxy=config.proxy, token=s.vndb_token))
    return scrapers


def select_scrapers(scrapers, sources):
    allowed = {site(s.source_name) for s in scrapers}
    wanted = {site(s) for s in sources} if sources is not None else allowed
    if not wanted or not wanted.issubset(allowed) or "nextmoe" in wanted and len(wanted) != 1:
        raise ValueError("刮削源未启用或模式已变化，请重新选择来源")
    return [s for s in scrapers if site(s.source_name) in wanted]


async def _update_job_progress(session, job, *, status=None, **fields):
    checkpoint()
    if job is None:
        return
    now = datetime.utcnow()
    fields.update(heartbeat_at=now, updated_at=now)
    if status is not None:
        fields["status"] = status
    updated = await session.execute(
        update(ScrapeJob)
        .where(
            ScrapeJob.id == job.id,
            ScrapeJob.status.in_([JobStatus.PENDING, JobStatus.RUNNING]),
        )
        .values(**fields)
    )
    if not updated.rowcount:
        raise TaskStopped()
    await session.commit()


def _save_verified_image(destination: Path, data: bytes) -> None:
    destination.parent.mkdir(parents=True, exist_ok=True)
    with tempfile.TemporaryDirectory(prefix=".verified-image-", dir=destination.parent) as temporary:
        image = Path(temporary) / "image"
        image.write_bytes(data)
        image.replace(destination)


async def _download_cover(client, url, dest_path):
    asset = await fetch_image(client, url, cover=not dest_path.stem.endswith("_hero"))
    if not asset:
        return False
    await asyncio.to_thread(_save_verified_image, dest_path, asset[0])
    return True


async def _apply_scraped_tags(session, game, source_name, tags, *, overwrite, replace_existing=False):
    incoming = {}
    for row in tags:
        name = row.name.strip()[:128]
        if name:
            incoming.setdefault(name.casefold(), (name, row))
    if not incoming:
        return False
    existing = {
        name.casefold(): assoc
        for assoc, name in (
            await session.execute(
                select(GameTag, Tag.name)
                .join(Tag, Tag.id == GameTag.tag_id)
                .where(GameTag.game_id == game.id)
            )
        ).all()
    }
    changed = False
    if overwrite and replace_existing:
        for key, assoc in existing.items():
            if site(assoc.source) == site(source_name) and assoc.source != "user" and key not in incoming:
                await session.delete(assoc)
                changed = True
    for key, (name, scraped) in incoming.items():
        assoc = existing.get(key)
        if assoc is not None:
            if not overwrite or assoc.source == "user" or site(assoc.source) != site(source_name):
                continue
            if (assoc.weight, assoc.is_spoiler) != (scraped.rating, scraped.is_spoiler):
                assoc.weight, assoc.is_spoiler = scraped.rating, scraped.is_spoiler
                changed = True
            continue
        tag = await session.scalar(select(Tag).where(Tag.name == name))
        if tag is None:
            tag = Tag(name=name)
            session.add(tag)
            await session.flush()
        session.add(
            GameTag(
                game_id=game.id,
                tag_id=tag.id,
                source=source_name,
                weight=scraped.rating,
                is_spoiler=scraped.is_spoiler,
            )
        )
        changed = True
    return changed


def _text_values(game, results, overwrite, nsfw_enable_only=False):
    values = {}
    for source, row in results.items():
        options = dict(
            developer=(row.developer or "").strip()[:512],
            description=(row.description or "").strip()[:2000],
            release_date=(row.release_date or "").strip()[:64],
            alias=build_alias_value(row.aliases, exclude=(game.name, row.title)),
        )
        if source in _PLAYTIME_SOURCES:
            if row.length and 1 <= row.length <= 5:
                options["length"] = row.length
            if row.length_minutes and row.length_minutes > 0:
                options["length_minutes"] = row.length_minutes
        for key, value in options.items():
            if value and (overwrite or not str(getattr(game, key) or "").strip()):
                values.setdefault(key, value)
        if (
            overwrite
            and not game.nsfw_manual
            and row.is_nsfw is not None
            and (not nsfw_enable_only or row.is_nsfw)
        ):
            values.setdefault("is_nsfw", row.is_nsfw)
        for key, value in identifiers(source, row).items():
            if not getattr(game, f"{key}_id"):
                values.setdefault(f"{key}_id", ("v" if key == "vndb" else "") + value)
    return {k: v for k, v in values.items() if getattr(game, k) != v}


async def _apply_result(
    result,
    source_name,
    game,
    client,
    covers_dir,
    session,
    config=None,
    mode="missing",
    job=None,
    replace_tags=None,
    nsfw_enable_only=False,
    allow_cover=True,
    cover_data=None,
    allow_background=True,
):
    """Apply a manually selected or agent-verified result in the caller's transaction."""
    if game.metadata_locked or game.is_deleted:
        return False
    overwrite = mode == "overwrite"
    saved = False
    if mode != "metadata":
        if allow_cover and result.cover_url and (overwrite or mode == "images" or not game.cover_path):
            path = (
                covers_dir / f"{game.id}_{site(source_name) if site(source_name) in SITES else 'manual'}.jpg"
            )
            try:
                if cover_data is not None:
                    await asyncio.to_thread(_save_verified_image, path, cover_data)
                    saved = True
                else:
                    saved = await _download_cover(client, result.cover_url, path)
                if saved:
                    game.cover_path = str(path)
            except OSError:
                logger.warning("Failed to save verified cover for game %s", game.id)
        if (
            allow_background
            and config
            and result.hero_url
            and (overwrite or mode == "images" or not game.bg_path)
        ):
            path = config.backgrounds_path / f"{game.id}_hero.jpg"
            if await _download_cover(client, result.hero_url, path):
                game.bg_path = str(path)
    if mode != "images":
        values = _text_values(game, {source_name: result}, overwrite, nsfw_enable_only)
        if "is_nsfw" in values:
            await session.execute(
                update(Game)
                .where(Game.id == game.id, Game.nsfw_manual.is_(False), Game.metadata_locked.is_(False))
                .values(is_nsfw=values.pop("is_nsfw"))
                .execution_options(synchronize_session="fetch")
            )
        for key, value in values.items():
            setattr(game, key, value)
        if result.tags:
            await _apply_scraped_tags(
                session,
                game,
                source_name,
                result.tags,
                overwrite=overwrite,
                replace_existing=overwrite if replace_tags is None else replace_tags,
            )
    return saved


async def _version_state(session, game_id):
    return (
        await session.execute(
            select(
                GameVersion.id,
                GameVersion.file_path,
                GameVersion.filename,
                GameVersion.source_type,
                GameVersion.source_id,
                GameVersion.source_path,
                GameVersion.source_revision,
                GameVersion.file_size,
            )
            .where(GameVersion.game_id == game_id)
            .order_by(GameVersion.id)
        )
    ).all()


async def _binding_conflict(session, game, ids):
    if not ids:
        return False
    matches = [getattr(Game, f"{k}_id").in_([v, f"v{v}"] if k == "vndb" else [v]) for k, v in ids.items()]
    siblings = await session.scalars(
        select(Game)
        .where(Game.id != game.id, Game.is_deleted.is_(False), Game.merged_into_id.is_(None), or_(*matches))
        .execution_options(populate_existing=True)
    )
    for other in siblings:
        saved = anchors(other)
        if (
            any(saved[k] != ids[k] for k in saved.keys() & ids.keys())
            or game.release_date
            and other.release_date
            and game.release_date != other.release_date
        ):
            return True
    return False


async def finish_images(session, game_id, config, report):
    report.pending_images.clear()
    if not report.replaced_images or config is None:
        return
    directories = {'cover_path': config.covers_path, 'bg_path': config.backgrounds_path}
    # Cleanup rolls back its read transaction; don't expire the worker's game and job.
    async with AsyncSession(bind=session.bind) as cleanup:
        await _prune_unreferenced(cleanup, game_id, report.replaced_images, directories)


async def _publish_regular(
    session, game, version_state, results, images, report, config, covers_dir, mode, job
):
    changes = {} if mode in ("images", "background") else _text_values(game, results, mode == "overwrite")
    pending = []
    try:
        for attr, data in images.items():
            if await asyncio.to_thread(same_content, getattr(game, attr), data):
                continue
            folder = covers_dir if attr == "cover_path" else config.backgrounds_path
            worker = asyncio.create_task(asyncio.to_thread(_publish, folder, game.id, data))
            try:
                path = await asyncio.shield(worker)
            except asyncio.CancelledError:
                pending.append(await worker)
                raise
            pending.append(path)
            changes[attr] = path
        checkpoint()
        # Take SQLite's writer lock only after network I/O. The original revision also protects manual edits.
        original = [
            "updated_at",
            "root_id",
            "folder_path",
            "name",
            "name_locked",
            "company_id",
            "cover_path",
            "bg_path",
            "nsfw_manual",
            "is_nsfw",
            "alias",
            "description",
            "developer",
            "release_date",
            "length",
            "length_minutes",
            *(f"{s}_id" for s in SITES),
        ]
        filters = batch_filter() if job and (job.request or {}).get("mode") else []
        guard = await session.execute(
            update(Game)
            .where(
                *filters,
                Game.id == game.id,
                Game.metadata_locked.is_(False),
                Game.is_deleted.is_(False),
                Game.merged_into_id.is_(None),
                *(getattr(Game, f) == getattr(game, f) for f in original),
            )
            .values(updated_at=Game.updated_at)
            .execution_options(synchronize_session=False)
        )
        if not guard.rowcount or version_state != await _version_state(session, game.id):
            report.skip = "刮削期间条目已修改、锁定或版本归属变化，保留最新资料"
            if await session.scalar(select(Game.id).where(Game.id == game.id)) is not None:
                await session.refresh(game)
            return
        if await _binding_conflict(session, game, report.anchors):
            report.reviews.append("与库中其他发行版本共享编号且资料冲突，请人工核对")
            return
        for attr, value in changes.items():
            if attr in images and getattr(game, attr):
                report.replaced_images[attr] = getattr(game, attr)
            setattr(game, attr, value)
        report.fields.extend(changes)
        if mode not in ("images", "background"):
            for source, row in results.items():
                if row.tags and await _apply_scraped_tags(
                    session,
                    game,
                    source,
                    row.tags,
                    overwrite=mode == "overwrite",
                    replace_existing=mode == "overwrite",
                ):
                    if "tags" not in report.fields:
                        report.fields.append("tags")
        if report.fields:
            game.updated_at = datetime.utcnow()
        checkpoint()
        await session.flush()
        if job is None:
            await session.commit()
            pending.clear()
            await finish_images(session, game.id, config, report)
        else:
            report.pending_images.extend(pending)
        pending.clear()
    finally:
        for path in pending:
            Path(path).unlink(missing_ok=True)


async def scrape_single_game(
    game,
    scrapers,
    client,
    covers_dir,
    session,
    config=None,
    mode="missing",
    job=None,
    allow_cover=True,
    background_policy=None,
    report=None,
):
    report = report or Outcome()
    if game.metadata_locked or game.is_deleted or game.merged_into_id:
        report.skip = "条目已锁定或不可用"
        return {}
    version_state = await _version_state(session, game.id)
    for version in version_state:
        evidence = edition_keys(Path(version.filename).stem) & {'fd', 'remake', 'remaster', 'collection', 'trial', 'complete'}
        if evidence - edition_keys(game.name):
            report.reviews.append('版本文件名包含额外的发行标记，请人工核对')
            return {}

    async def progress(source, query):
        await _update_job_progress(
            session, job, current_source=source, current_query=query[:512], current_stage="search"
        )

    results = await match_game(game, scrapers, report, progress, _SCRAPER_SEARCH_TIMEOUT)
    if not results or report.reviews:
        return {}
    images = {}
    if mode not in ("metadata", "background"):
        replace = mode in ("overwrite", "images")
        cover = allow_cover and (replace or not await asyncio.to_thread(valid_image, game.cover_path))
        background = (
            background_policy is None
            and config is not None
            and (replace or not await asyncio.to_thread(valid_image, game.bg_path))
        )
        if cover or background:
            await _update_job_progress(
                session, job, current_stage="download_cover" if cover else "download_hero"
            )
            images = await choose_images(list(results.values()), client, cover, background, report)
    await _update_job_progress(session, job, current_stage="apply_metadata")
    await _publish_regular(
        session, game, version_state, results, images, report, config, covers_dir, mode, job
    )
    if report.skip or report.reviews and not report.fields:
        return {}
    if background_policy is not None and mode != "metadata":
        await background_policy.apply(results.values(), game, client, session, config)
        await session.commit()
    return results


def batch_filter(game_ids=None, root_ids=None):
    filters = [
        Game.is_deleted.is_(False),
        Game.merged_into_id.is_(None),
        ~Game.root_id.in_(select(RootDirectory.id).where(RootDirectory.enable_batch_scrape.is_(False))),
    ]
    if game_ids is not None:
        filters.append(Game.id.in_(game_ids))
    if root_ids is not None:
        filters.append(Game.root_id.in_(root_ids))
    return filters


async def _needs_scrape(game, mode, sources):
    if mode in ("images", "overwrite"):
        return True
    if any(not (value or '').strip() for value in (game.description, game.developer, game.release_date)):
        return True
    if set(sources) - {'steam'} and not (game.alias or '').strip():
        return True
    if not game.tags or any(not getattr(game, f"{site(s)}_id") for s in sources):
        return True
    if _PLAYTIME_SOURCES.intersection(sources) and not game.length_minutes:
        return True
    return mode == "missing" and (
        not await asyncio.to_thread(valid_image, game.cover_path)
        or not await asyncio.to_thread(valid_image, game.bg_path)
    )


async def finish_stopped_scrape(session, job_id):
    await session.rollback()
    job = await session.get(ScrapeJob, job_id, populate_existing=True)
    if (
        job
        and job.status in ACTIVE_SCRAPE
        and job.current_game_id
        and not await session.get(ScrapeItem, (job_id, job.current_game_id))
    ):
        session.add(
            ScrapeItem(
                job_id=job_id,
                game_id=job.current_game_id,
                game_name=job.current_game or "",
                status="cancelled",
                sources=[job.current_source] if job.current_source else [],
                message="任务已停止，当前条目未写入",
            )
        )
    await session.execute(
        update(ScrapeJob)
        .where(ScrapeJob.id == job_id, ScrapeJob.status.in_(ACTIVE_SCRAPE))
        .values(
            status=JobStatus.CANCELLED,
            current_stage="cancelled",
            current_game=None,
            current_game_id=None,
            current_source=None,
            current_query=None,
            last_error=None,
            updated_at=datetime.utcnow(),
            log="任务已停止，已提交的结果保留",
        )
    )
    await session.commit()


async def run_batch_scrape(
    config, game_ids, session, job, sources=None, mode="missing", hikarinagi_user_id=None, root_ids=None
):
    job_id = job if isinstance(job, int) else job.id
    with stop_scope(("scrape", job_id)):
        try:
            return await _run_batch_scrape(
                config, game_ids, session, job_id, sources, mode, hikarinagi_user_id, root_ids
            )
        except TaskStopped:
            await finish_stopped_scrape(session, job_id)
            return {"status": "cancelled"}


async def _run_batch_scrape(config, game_ids, session, job_id, sources, mode, actor_id, root_ids):
    job = await session.get(ScrapeJob, job_id, populate_existing=True)
    if job is None or job.status not in (JobStatus.PENDING, JobStatus.RUNNING):
        raise TaskStopped()
    if mode not in _MODES or game_ids == []:
        raise ValueError("无效的刮削范围或模式")
    scrapers = select_scrapers(_build_scrapers(config, hikarinagi_user_id=actor_id), sources)
    chosen = [s.source_name for s in scrapers]
    job.request = {**(job.request or {}), "mode": mode, "sources": chosen, "root_ids": root_ids}
    filters = batch_filter(game_ids, root_ids)
    rows = (
        await session.execute(
            select(Game.id, Game.name).where(*filters).order_by(Game.imported_at.desc(), Game.id)
        )
    ).all()
    await _update_job_progress(
        session,
        job,
        status=JobStatus.RUNNING,
        total_games=len(rows),
        current_stage="started",
        started_at=datetime.utcnow(),
    )
    counts = dict(
        processed_games=0,
        completed_games=0,
        successful_games=0,
        failed_games=0,
        partial_games=0,
        skipped_games=0,
    )
    last_error = None
    fatal = False
    report = None
    try:
        async with httpx.AsyncClient(timeout=30, proxy=config.proxy or None, trust_env=False) as client:
            for game_id, name in rows:
                await _update_job_progress(
                    session,
                    job,
                    current_game_id=game_id,
                    current_game=name,
                    current_source=None,
                    current_query=None,
                    current_stage="game",
                )
                report = Outcome()
                try:
                    game = await session.scalar(
                        select(Game)
                        .where(Game.id == game_id, *batch_filter(None, root_ids))
                        .options(selectinload(Game.company), selectinload(Game.tags))
                        .execution_options(populate_existing=True)
                    )
                    if game is None or game.metadata_locked:
                        report.skip = "条目已移除、锁定或目录已停用"
                    elif not await _needs_scrape(game, mode, chosen):
                        report.skip = "所需资料已经完整"
                    else:
                        await asyncio.wait_for(
                            scrape_single_game(
                                game,
                                scrapers,
                                client,
                                config.covers_path,
                                session,
                                config,
                                mode,
                                job=job,
                                report=report,
                            ),
                            timeout=_GAME_SCRAPE_TIMEOUT,
                        )
                    status, message = report.result()
                except Exception as exc:
                    await session.rollback()
                    report.discard_images()
                    job = await session.get(ScrapeJob, job_id, populate_existing=True)
                    report.fields.clear()
                    status = "failed"
                    if isinstance(exc, OAuthTokenError):
                        fatal = True
                        status, message = "source_error", "来源授权不可用，请检查账号绑定或应用凭据"
                    elif isinstance(exc, asyncio.TimeoutError):
                        message = f"单个游戏刮削超过 {_GAME_SCRAPE_TIMEOUT} 秒"
                    else:
                        message = f"资料处理失败（{type(exc).__name__}）"
                session.add(
                    ScrapeItem(
                        job_id=job_id,
                        game_id=game_id,
                        game_name=name,
                        status=status,
                        sources=report.sources or report.attempted,
                        fields=report.fields,
                        message=message,
                    )
                )
                counter = {
                    "success": "successful_games",
                    "partial": "partial_games",
                    "unchanged": "skipped_games",
                    "skipped": "skipped_games",
                }.get(status, "failed_games")
                counts[counter] += 1
                counts["processed_games"] += 1
                counts["completed_games"] += 1
                if counter in {"failed_games", "partial_games"}:
                    last_error = f"#{game_id}：{message}"
                await _update_job_progress(
                    session, job, current_stage="completed_game", last_error=last_error, **counts
                )
                if status in ('success', 'partial'):
                    await finish_images(session, game_id, config, report)
                logger.info(
                    "Scrape item job=%s game=%s result=%s fields=%s reason=%s",
                    job_id,
                    game_id,
                    status,
                    report.fields,
                    message,
                )
                if fatal:
                    break
        summary = (
            f"处理 {counts['processed_games']}，成功 {counts['successful_games']}，部分成功 {counts['partial_games']}，"
            f"跳过 {counts['skipped_games']}，未完成 {counts['failed_games']}"
        )
        await _update_job_progress(
            session,
            job,
            status=JobStatus.FAILED if fatal else JobStatus.COMPLETED,
            current_stage="authorization_required" if fatal else "completed",
            current_game_id=None,
            current_game=None,
            current_query=None,
            current_source=None,
            log=summary,
            **counts,
        )
    finally:
        if report:
            report.discard_images()
        for scraper in scrapers:
            await scraper.close()
    return {
        "total": len(rows),
        "completed": counts["processed_games"],
        "successful": counts["successful_games"],
        "partial": counts["partial_games"],
        "skipped": counts["skipped_games"],
        "failed": counts["failed_games"],
        "status": "failed" if fatal else "completed",
    }
