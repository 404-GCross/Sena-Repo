"""Scraper API — manual and batch metadata scraping."""

from __future__ import annotations

import asyncio
import ipaddress
import logging
import socket
from typing import Literal
from datetime import datetime, timedelta
from urllib.parse import urljoin, urlparse

import httpx
from api.auth import get_current_user, require_admin
from api.games import ensure_game_unlocked
from config import load_config
from database import get_session
from fastapi import APIRouter, Depends, File, HTTPException, Query, Request, UploadFile
from models.game import Game
from models.scrape_job import ACTIVE_SCRAPE, JobStatus, ScrapeItem, ScrapeJob
from models.user import User
from pydantic import BaseModel, Field, PositiveInt, field_validator
from schemas.common import MessageResponse
from services.game_images import replace_game_images
from services.oauth_tokens import OAuthReauthRequired, OAuthTokenError
from services.scraper.base import build_alias_value, rank_scraper_results
from services.scraper.matching import Outcome, number, site
from services.scraper.orchestrator import (
    RETRYABLE,
    _build_scrapers,
    batch_filter,
    finish_images,
    finish_stopped_scrape,
    run_batch_scrape,
    scrape_single_game,
    select_scrapers,
)
from services.task_stop import (
    TaskStopped,
    checkpoint,
    signal_stop,
    stop_scope,
)
from sqlalchemy import func, select, update
from sqlalchemy.ext.asyncio import AsyncSession
from sqlalchemy.orm import joinedload
from utils.log_redaction import redact_exception
from utils.uploads import read_upload

logger = logging.getLogger(__name__)

router = APIRouter(prefix="/api", tags=["scraper"])


_MAX_REMOTE_IMAGE_BYTES = 20 * 1024 * 1024
_STALE_SCRAPE_JOB_AFTER = timedelta(minutes=10)


def _is_blocked_address(value: str) -> bool:
    address = ipaddress.ip_address(value)
    return (
        address.is_loopback
        or address.is_private
        or address.is_link_local
        or address.is_reserved
        or address.is_unspecified
        or address.is_multicast
    )


def _validate_public_url(url: str) -> set[str]:
    """Reject non-HTTP(S) and internal/private URLs (SSRF prevention)."""
    from concurrent.futures import ThreadPoolExecutor
    from concurrent.futures import TimeoutError as FuturesTimeout
    parsed = urlparse(url)
    if parsed.scheme not in ("http", "https"):
        raise HTTPException(status_code=400, detail="仅支持 HTTP/HTTPS URL")
    if not parsed.hostname:
        raise HTTPException(status_code=400, detail="URL 缺少主机名")
    try:
        ip = ipaddress.ip_address(parsed.hostname)
        if _is_blocked_address(str(ip)):
            raise HTTPException(status_code=400, detail="不允许使用内网地址")
        return {str(parsed.hostname)}
    except ValueError:
        pass

    try:
        with ThreadPoolExecutor(max_workers=1) as executor:
            future = executor.submit(socket.getaddrinfo, parsed.hostname, None)
            addrs = future.result(timeout=3)
    except FuturesTimeout as exc:
        raise HTTPException(status_code=400, detail="URL 主机名解析超时") from exc
    except Exception as exc:
        raise HTTPException(status_code=400, detail="URL 主机名解析失败") from exc

    for addr in addrs:
        ip_str = addr[4][0]
        if _is_blocked_address(ip_str):
            raise HTTPException(status_code=400, detail="不允许使用内网地址")
    return {addr[4][0] for addr in addrs}


async def _safe_get(client: httpx.AsyncClient, url: str, **kwargs) -> httpx.Response:
    """Fetch a public URL and re-check every redirect target."""
    current = url
    for _ in range(6):
        allowed_addresses = _validate_public_url(current)
        resp = await client.get(current, follow_redirects=False, **kwargs)
        if len(resp.content) > _MAX_REMOTE_IMAGE_BYTES:
            raise HTTPException(status_code=413, detail="远程图片过大")
        # Resolve immediately before every request and reject a changed answer.
        # This closes the common DNS-rebinding window without trusting proxy headers.
        parsed = urlparse(current)
        if parsed.hostname and not _validate_public_url(current).intersection(allowed_addresses):
            raise HTTPException(status_code=400, detail="URL 主机解析发生变化")
        if resp.status_code not in {301, 302, 303, 307, 308}:
            return resp
        location = resp.headers.get("location")
        if not location:
            return resp
        current = urljoin(current, location)
    raise HTTPException(status_code=400, detail="URL 重定向次数过多")


class BatchScrapeRequest(BaseModel):
    after_scan_id: str | None = None
    game_ids: list[PositiveInt] | None = Field(default=None, min_length=1)
    sources: list[str] | None = Field(default=None, min_length=1)
    mode: Literal['missing', 'overwrite', 'images', 'metadata'] = 'missing'

    @field_validator('game_ids')
    @classmethod
    def require_selection(cls, ids):
        if ids is None:
            raise ValueError('请选择游戏或省略 game_ids')
        return list(dict.fromkeys(ids))


def _validate_scrape_sources(sources: list[str] | None) -> None:
    """NextMoe is an exclusive mode and cannot be mixed with other sources."""
    if not sources:
        return
    unique = {str(source).strip() for source in sources}
    if "nextmoe" in unique and len(unique) > 1:
        raise HTTPException(
            status_code=400,
            detail="NextMoe 是独立刮削模式，不能与其他刮削源同时使用",
        )

class ScrapeJobSummaryOut(BaseModel):
    """Safe progress fields; every authenticated user may read these."""

    id: int
    status: str
    total_games: int
    processed_games: int
    successful_games: int
    partial_games: int = 0
    skipped_games: int = 0
    completed_games: int = 0
    failed_games: int
    started_at: str | None = None
    updated_at: str | None = None
    message: str = ""


class ScrapeJobDetailOut(ScrapeJobSummaryOut):
    """Management view; administrators only."""

    current_game_id: int | None = None
    current_game: str | None = None
    current_source: str | None = None
    current_query: str | None = None
    current_stage: str | None = None
    last_error: str | None = None
    log: str = ""
    heartbeat_at: str | None = None
    is_stale: bool = False


_JOB_STATUS_MESSAGES = {
    "pending": "排队中",
    "running": "正在刮削",
    "completed": "已完成",
    "stopping": "正在停止…",
    "cancelled": "已停止",
    "failed": "刮削失败，详情请查看服务端日志",
}


def _dt_iso(value: datetime | None) -> str | None:
    return value.isoformat() if value else None


def _job_progress_at(job: ScrapeJob) -> datetime:
    return (
        job.heartbeat_at
        or job.updated_at
        or job.started_at
        or job.created_at
        or datetime.utcnow()
    )


def _job_summary(job: ScrapeJob) -> dict:
    processed = job.processed_games or job.completed_games or 0
    status = 'cancelled' if job.status == JobStatus.FAILED and job.current_stage == 'cancelled' else job.status.value
    return {
        "id": job.id,
        "status": status,
        "total_games": job.total_games or 0,
        "processed_games": processed,
        "successful_games": job.successful_games or 0,
        'partial_games': job.partial_games or 0,
        'skipped_games': job.skipped_games or 0,
        "completed_games": processed,
        "failed_games": job.failed_games or 0,
        "started_at": _dt_iso(job.started_at),
        "updated_at": _dt_iso(job.updated_at),
        "message": _JOB_STATUS_MESSAGES.get(status, "未知状态"),
    }


def _job_detail(job: ScrapeJob, *, is_stale: bool = False) -> dict:
    detail = _job_summary(job)
    detail.update(
        {
            "current_game_id": job.current_game_id,
            "current_game": job.current_game,
            "current_source": job.current_source,
            "current_query": job.current_query,
            "current_stage": job.current_stage,
            "last_error": job.last_error,
            "log": job.log or "",
            "heartbeat_at": _dt_iso(job.heartbeat_at),
            "is_stale": is_stale,
        }
    )
    return detail


async def _fail_stale_scrape_jobs(
    session: AsyncSession,
    jobs: list[ScrapeJob] | None = None,
) -> set[int]:
    if jobs is None:
        result = await session.execute(
            select(ScrapeJob).where(
                ScrapeJob.status.in_(ACTIVE_SCRAPE)
            )
        )
        jobs = list(result.scalars().all())

    now = datetime.utcnow()
    stale_ids: set[int] = set()
    for job in jobs:
        if job.status not in ACTIVE_SCRAPE:
            continue
        if now - _job_progress_at(job) <= _STALE_SCRAPE_JOB_AFTER:
            continue
        if job.current_stage == 'scanning':
            from services.root_scan import scan_state
            if (job.request or {}).get('scan_id') == scan_state.get('run_id') and scan_state['status'] in ('running', 'stopping'):
                continue
        if job.status == JobStatus.STOPPING:
            job.status = JobStatus.CANCELLED
            job.current_stage = "cancelled"
            job.last_error = None
            job.updated_at = now
            stale_ids.add(job.id)
            continue
        job.status = JobStatus.FAILED
        job.current_stage = "stale"
        job.last_error = "刮削任务超过 10 分钟没有心跳，已自动停止"
        job.heartbeat_at = now
        job.updated_at = now
        job.log = (job.log or "") + " [超过 10 分钟没有心跳，已自动停止]"
        stale_ids.add(job.id)

    if stale_ids:
        await session.commit()
        logger.warning("Closed stale scrape job(s): %s", sorted(stale_ids))
    return stale_ids


# --- Search candidates (Playnite-style) ---

@router.get("/scrape/search")
async def search_candidates(
    q: str,
    request: Request,
    source: str = "vndb_kana",
    session: AsyncSession = Depends(get_session),
    user: User = Depends(get_current_user),
):
    """Search a specific source and return all candidates."""
    config = load_config()
    scrapers = {
        s.source_name: s
        for s in _build_scrapers(config, hikarinagi_user_id=user.id)
    }
    scraper = scrapers.get(source)
    if scraper is None:
        raise HTTPException(400, '来源不存在或未启用，请重新选择')

    search = asyncio.create_task(scraper.search(q))
    try:
        while not search.done():
            await asyncio.wait({search}, timeout=0.5)
            if await request.is_disconnected():
                raise HTTPException(499, "客户端已停止搜索")
        results = rank_scraper_results(q, search.result())
        if not results and getattr(scraper, 'last_issue', ''):
            raise HTTPException(502, scraper.last_issue)
        return {
            "source": source,
            "query": q,
            "results": [
                {"title": r.title, "cover_url": r.cover_url, "hero_url": r.hero_url,
                 "covers": r.cover_urls, "screenshots": r.screenshot_urls,
                  "external_ids": r.external_ids,
                 'alias': build_alias_value(r.aliases, exclude=(r.title,)),
                 "developer": r.developer,
                 "description": r.description, "release_date": r.release_date,
                 "length": r.length, "length_minutes": r.length_minutes,
                 "is_nsfw": r.is_nsfw,
                 "source_id": r.source_id,
                 "tags": [
                     {
                         "name": tag.name,
                         "rating": tag.rating,
                         "is_spoiler": tag.is_spoiler,
                     }
                     for tag in r.tags
                 ]}
                for r in results
            ],
        }
    except HTTPException:
        raise
    except OAuthReauthRequired as exc:
        raise HTTPException(status_code=403, detail=str(exc))
    except OAuthTokenError as exc:
        raise HTTPException(status_code=502, detail=str(exc))
    except RuntimeError:
        raise HTTPException(502, '来源暂时不可用') from None
    except Exception:
        raise HTTPException(status_code=500, detail="搜索失败，请查看服务端日志")
    finally:
        if not search.done():
            search.cancel()
        await asyncio.gather(search, return_exceptions=True)
        await scraper.close()


@router.post("/games/{game_id}/scrape-apply")
async def scrape_apply(
    game_id: int,
    source: str,
    source_id: str,
    cover_url: str = "",
    hero_url: str = "",
    developer: str = "",
    title: str = "",
    description: str = "",
    release_date: str = "",
    is_nsfw: bool | None = None,
    session: AsyncSession = Depends(get_session),
    user: User = Depends(require_admin),
):
    """Apply a specific scraper result to a game."""
    result = await session.execute(select(Game).where(Game.id == game_id))
    game = result.scalar_one_or_none()
    if game is None:
        raise HTTPException(status_code=404, detail="Game not found")
    ensure_game_unlocked(game)

    config = load_config()
    try:
        select_scrapers(_build_scrapers(config), [source])
    except ValueError as exc:
        raise HTTPException(400, str(exc)) from None
    key = site(source)
    saved = getattr(game, f'{key}_id')
    if not number(key, source_id):
        raise HTTPException(400, '无效的作品编号')
    if saved and number(key, saved) != number(key, source_id):
        raise HTTPException(409, '与已有作品编号冲突，请在编辑页逐项核对')
    client_kwargs = {"timeout": httpx.Timeout(30.0), "trust_env": False}
    if config.proxy:
        client_kwargs["proxy"] = config.proxy
    images = {}
    if cover_url or hero_url:
        async with httpx.AsyncClient(**client_kwargs) as c:
            if cover_url:
                try:
                    resp = await _safe_get(c, cover_url)
                    resp.raise_for_status()
                    images["cover_path"] = resp.content
                except Exception as e:
                    logger.warning("Cover download failed: %s", redact_exception(e))
                    raise HTTPException(400, "封面下载失败，原图已保留") from None
            # Download hero/landscape banner to backgrounds folder
            if hero_url:
                try:
                    resp = await _safe_get(c, hero_url)
                    resp.raise_for_status()
                    images["bg_path"] = resp.content
                except Exception as e:
                    logger.warning("Hero download failed: %s", redact_exception(e))
                    raise HTTPException(400, "背景下载失败，原图已保留") from None

    values = {"updated_at": datetime.utcnow()}
    if developer:
        values["developer"] = developer
    if description:
        values["description"] = description[:2000]
    if release_date:
        values["release_date"] = release_date
    if is_nsfw is not None:
        values.update(is_nsfw=bool(is_nsfw), nsfw_manual=True)
    if not saved:
        values[f'{key}_id'] = ('v' if key == 'vndb' else '') + number(key, source_id)
    await replace_game_images(session, game, config, images, values)
    logger.info("Scrape selection applied: game=%s source=%s fields=%s images=%s",
                game_id, source, sorted(values), sorted(images))
    return {"message": "已应用"}


# --- Manual scrape for a single game ---

@router.post("/games/{game_id}/scrape", response_model=dict)
async def scrape_game_cover(
    game_id: int,
    sources: list[str] | None = Query(default=None),
    session: AsyncSession = Depends(get_session),
    user: User = Depends(require_admin),
):
    """Manually scrape metadata for a single game.

    Optionally specify which sources to use (e.g. ?sources=vndb_kana&sources=bangumi).
    If no sources specified, uses all available sources.
    """
    _validate_scrape_sources(sources)
    try:
        selected = select_scrapers(_build_scrapers(load_config(), hikarinagi_user_id=user.id), sources)
    except ValueError as exc:
        raise HTTPException(400, str(exc)) from None
    await session.execute(update(ScrapeJob).where(False).values(updated_at=datetime.utcnow()))
    game = await session.get(Game, game_id)
    if game is None or game.is_deleted:
        raise HTTPException(404, "Game not found")
    ensure_game_unlocked(game)
    active = await session.scalar(
        select(ScrapeJob.id).where(ScrapeJob.status.in_(ACTIVE_SCRAPE)).limit(1)
    )
    if active is not None:
        raise HTTPException(409, "已有刮削任务正在运行")
    job = ScrapeJob(
        status=JobStatus.RUNNING,
        total_games=1,
        current_game_id=game_id,
        current_game=game.name,
        started_at=datetime.utcnow(),
        current_stage="search",
    )
    session.add(job)
    await session.commit()
    job_id = job.id
    report = Outcome()
    with stop_scope(("scrape", job_id)):
        try:
            result = await _scrape_game_cover(game_id, selected, session, job, report)
            changed = await session.execute(
                update(ScrapeJob)
                .where(ScrapeJob.id == job_id, ScrapeJob.status == JobStatus.RUNNING)
                .values(
                    status=JobStatus.COMPLETED,
                    current_stage="completed",
                    processed_games=1,
                    completed_games=1,
                    successful_games=int(result['outcome'] == 'success'),
                    skipped_games=int(result['outcome'] in ('skipped', 'unchanged')),
                    partial_games=int(result['outcome'] == 'partial'),
                    failed_games=int(result['outcome'] not in ('success', 'skipped', 'unchanged', 'partial')),
                    updated_at=datetime.utcnow(),
                )
            )
            if not changed.rowcount:
                raise TaskStopped()
            await session.commit()
            await finish_images(session, game_id, load_config(), report)
            logger.info("Manual scrape finished: game=%s job=%s sources=%s matches=%d",
                        game_id, job_id, result["sources_checked"], len(result["results"]))
            return result
        except TaskStopped:
            await finish_stopped_scrape(session, job_id)
            logger.info("Manual scrape cancelled: game=%s job=%s", game_id, job_id)
            return {"status": "cancelled", "job_id": job_id, "results": []}
        except Exception as exc:
            await session.rollback()
            failed = await session.execute(
                update(ScrapeJob)
                .where(ScrapeJob.id == job_id, ScrapeJob.status == JobStatus.RUNNING)
                .values(status=JobStatus.FAILED, updated_at=datetime.utcnow())
            )
            await session.commit()
            if not failed.rowcount:
                await finish_stopped_scrape(session, job_id)
                if (
                    await session.get(ScrapeJob, job_id, populate_existing=True)
                ).status == JobStatus.CANCELLED:
                    return {"status": "cancelled", "job_id": job_id, "results": []}
            logger.warning("Manual scrape failed: game=%s job=%s reason=%s", game_id, job_id, type(exc).__name__)
            raise
        finally:
            report.discard_images()


async def _scrape_game_cover(game_id, all_scrapers, session, job, report):
    result = await session.execute(
        select(Game)
        .where(Game.id == game_id, Game.is_deleted == False)
        .options(joinedload(Game.company))
    )
    game = result.unique().scalar_one_or_none()
    if game is None:
        raise HTTPException(status_code=404, detail="Game not found")
    ensure_game_unlocked(game)

    config = load_config()
    try:
        async with httpx.AsyncClient(timeout=30, proxy=config.proxy or None, trust_env=False) as client:
            results = await scrape_single_game(game, all_scrapers, client, config.covers_path, session,
                                               config, job=job, report=report)
    except OAuthReauthRequired as exc:
        raise HTTPException(403, str(exc)) from None
    except OAuthTokenError as exc:
        raise HTTPException(502, str(exc)) from None
    finally:
        for scraper in all_scrapers:
            await scraper.close()
    checkpoint()
    outcome, message = report.result()
    session.add(ScrapeItem(job_id=job.id, game_id=game_id, game_name=game.name, status=outcome,
                           sources=report.sources or report.attempted, fields=report.fields, message=message))
    return {
        "game_id": game_id,
        "game_name": game.name,
        "sources_checked": len(all_scrapers),
        'results': [dict(source=source, title=r.title, cover_url=r.cover_url, developer=r.developer,
                         is_nsfw=r.is_nsfw, tags=[vars(tag) for tag in r.tags]) for source, r in results.items()],
        'outcome': outcome, 'message': message, 'cover_downloaded': 'cover_path' in report.fields,
    }


# --- Batch scrape ---

@router.post("/scrape/batch", response_model=dict)
async def start_batch_scrape(
    body: BatchScrapeRequest,
    session: AsyncSession = Depends(get_session),
    user: User = Depends(require_admin),
):
    if body.after_scan_id is not None:
        from services.root_scan import scan_state

        if (
            scan_state.get("run_id") != body.after_scan_id
            or scan_state["status"] != "completed"
        ):
            raise HTTPException(409, '关联的扫描已停止或已更换，未启动刮削')
    job, skipped = await queue_scrape(body, session)
    launch_scrape(job, user.id)
    return {'job_id': job.id, 'status': 'started', 'skipped_locked': skipped, 'message': '已提交常规刮削'}


async def queue_scrape(body, session, *, root_ids=None, scan_id=None):
    _validate_scrape_sources(body.sources)
    config = load_config()
    try:
        enabled = select_scrapers(_build_scrapers(config), body.sources)
    except ValueError as exc:
        raise HTTPException(400, str(exc)) from None
    # Serialize the active-job check and reservation across administrators.
    await session.execute(update(ScrapeJob).where(False).values(updated_at=datetime.utcnow()))
    await _fail_stale_scrape_jobs(session)
    active_result = await session.execute(
        select(ScrapeJob)
        .where(ScrapeJob.status.in_(ACTIVE_SCRAPE))
        .order_by(ScrapeJob.created_at.desc())
    )
    active_job = active_result.scalars().first()
    if active_job is not None:
        raise HTTPException(status_code=409, detail="已有批量刮削任务正在运行")

    locked_filters = [*batch_filter(body.game_ids, root_ids), Game.metadata_locked.is_(True)]
    skipped_locked = (
        await session.execute(select(func.count(Game.id)).where(*locked_filters))
    ).scalar() or 0

    # Create job record
    now = datetime.utcnow()
    job = ScrapeJob(
        status=JobStatus.PENDING,
        current_stage='scanning' if scan_id else 'queued',
        request={'game_ids': body.game_ids, 'mode': body.mode, 'sources': [s.source_name for s in enabled],
                 'root_ids': root_ids, 'scan_id': scan_id},
        heartbeat_at=now,
        updated_at=now,
    )
    session.add(job)
    await session.commit()
    await session.refresh(job)
    return job, skipped_locked


async def finish_scan_chain(job_id, actor_id, *, complete, cancelled):
    import database
    async with database._session_factory() as session:
        job = await session.get(ScrapeJob, job_id)
        if not job or job.status != JobStatus.PENDING:
            return
        if complete:
            launch_scrape(job, actor_id)
            return
        if cancelled:
            await finish_stopped_scrape(session, job_id)
        else:
            await session.execute(update(ScrapeJob).where(ScrapeJob.id == job_id, ScrapeJob.status == JobStatus.PENDING)
                .values(status=JobStatus.FAILED, current_stage='failed', updated_at=datetime.utcnow(),
                        last_error='关联扫描未完整完成，未启动刮削'))
            await session.commit()
        logger.info('Scan follow-up skipped: job=%s cancelled=%s', job_id, cancelled)


def launch_scrape(job, actor_id):
    config = load_config()
    job_id = job.id
    options = job.request
    logger.info('Regular scrape queued job=%s mode=%s requested=%s', job.id, options['mode'],
                len(options['game_ids']) if options.get('game_ids') is not None else 'library')

    # Run in background thread — isolated SelectorEventLoop avoids uvloop/greenlet conflict
    import threading

    def _run_thread():
        import asyncio as _asyncio

        import database
        loop = _asyncio.new_event_loop()
        _asyncio.set_event_loop(loop)
        try:
            async def _work():
                async with database._session_factory() as bg_session:
                    await run_batch_scrape(
                        config,
                        options.get('game_ids'),
                        bg_session,
                        job_id,
                        sources=options['sources'],
                        mode=options['mode'],
                        hikarinagi_user_id=actor_id,
                        root_ids=options.get('root_ids'),
                    )
            loop.run_until_complete(_work())
        except Exception as e:
            logger.error('Batch scrape failed: job=%s reason=%s', job_id, type(e).__name__)
            error_message = '刮削源或配置已变更，请重新选择' if isinstance(e, ValueError) else '任务处理失败，请检查服务端日志'

            async def _mark_failed():
                async with database._session_factory() as bg_session:
                    result = await bg_session.execute(
                        select(ScrapeJob).where(ScrapeJob.id == job_id)
                    )
                    failed_job = result.scalar_one_or_none()
                    if failed_job is not None and failed_job.status == JobStatus.STOPPING:
                        await finish_stopped_scrape(bg_session, job_id)
                    elif failed_job is not None and failed_job.status in ACTIVE_SCRAPE:
                        failed_job.status = JobStatus.FAILED
                        failed_job.current_game_id = None
                        failed_job.current_game = None
                        failed_job.current_source = None
                        failed_job.current_query = None
                        failed_job.current_stage = "failed"
                        failed_job.last_error = error_message
                        failed_job.heartbeat_at = datetime.utcnow()
                        failed_job.log = f"批量刮削失败: {error_message}"
                        await bg_session.commit()

            try:
                loop.run_until_complete(_mark_failed())
            except Exception as exc:
                logger.error(
                    "Failed to mark batch scrape job as failed: %s",
                    redact_exception(exc),
                )
        finally:
            loop.close()

    threading.Thread(target=_run_thread, daemon=True).start()


@router.get('/scrape/jobs/{job_id}/items')
async def scrape_items(job_id: int, offset: int = Query(0, ge=0), limit: int = Query(50, ge=1, le=100),
                       session: AsyncSession = Depends(get_session), user: User = Depends(require_admin)):
    job = await session.get(ScrapeJob, job_id)
    if job is None:
        raise HTTPException(404, '刮削任务不存在')
    query = select(ScrapeItem).where(ScrapeItem.job_id == job.id)
    rows = (await session.scalars(query.order_by(ScrapeItem.created_at, ScrapeItem.game_id)
                                  .offset(offset).limit(limit + 1))).all()
    counts = dict((await session.execute(select(ScrapeItem.status, func.count()).where(
        ScrapeItem.job_id == job.id).group_by(ScrapeItem.status))).all())
    retryable = sum(counts.get(key, 0) for key in RETRYABLE) if job.request else 0
    return {'id': job.id, 'has_more': len(rows) > limit, 'retryable': retryable, 'counts': counts,
            'items': [dict(game_id=r.game_id, name=r.game_name, status=r.status, sources=r.sources,
                           fields=r.fields, message=r.message) for r in rows[:limit]]}


@router.post('/scrape/jobs/{job_id}/retry')
async def retry_scrape(job_id: int, session: AsyncSession = Depends(get_session), user: User = Depends(require_admin)):
    job = await session.get(ScrapeJob, job_id)
    if job is None:
        raise HTTPException(404, '刮削任务不存在')
    if job.status in ACTIVE_SCRAPE or not job.request:
        raise HTTPException(409, '任务未结束或不支持重试')
    ids = list(await session.scalars(select(ScrapeItem.game_id).where(
        ScrapeItem.job_id == job.id, ScrapeItem.status.in_(RETRYABLE))))
    if not ids:
        raise HTTPException(409, '没有可重试的记录')
    body = BatchScrapeRequest(game_ids=ids, mode=job.request['mode'], sources=job.request['sources'])
    new, skipped = await queue_scrape(body, session, root_ids=job.request.get('root_ids'))
    launch_scrape(new, user.id)
    return {'job_id': new.id, 'skipped_locked': skipped, 'status': 'started'}


@router.post("/scrape/jobs/{job_id}/cancel")
async def cancel_scrape_job(
    job_id: int,
    session: AsyncSession = Depends(get_session),
    user: User = Depends(require_admin),
):
    """Cancel a running scrape job."""
    # Wake local I/O before waiting for SQLite's writer lock in the same job.
    signal_stop(('scrape', job_id))
    now = datetime.utcnow()
    await session.execute(
        update(ScrapeJob)
        .where(ScrapeJob.id == job_id, ScrapeJob.status == JobStatus.PENDING)
        .values(status=JobStatus.CANCELLED, current_stage="cancelled", updated_at=now)
    )
    await session.execute(
        update(ScrapeJob)
        .where(ScrapeJob.id == job_id, ScrapeJob.status == JobStatus.RUNNING)
        .values(status=JobStatus.STOPPING, updated_at=now)
    )
    await session.commit()
    signal_stop(("scrape", job_id))
    job = await session.get(ScrapeJob, job_id, populate_existing=True)
    if job is None:
        raise HTTPException(status_code=404, detail="Job not found")
    logger.info("Scrape job cancelled: actor_id=%s job_id=%s", user.id, job_id)
    return _job_summary(job)


@router.get("/scrape/jobs", response_model=list[ScrapeJobSummaryOut])
async def list_scrape_jobs(
    session: AsyncSession = Depends(get_session),
    user: User = Depends(get_current_user),
):
    """List recent scrape jobs with safe progress fields for every user."""
    result = await session.execute(
        select(ScrapeJob).order_by(ScrapeJob.created_at.desc()).limit(20)
    )
    jobs = result.scalars().all()
    await _fail_stale_scrape_jobs(session, jobs)
    return [_job_summary(job) for job in jobs]


@router.get("/scrape/jobs/{job_id}", response_model=ScrapeJobDetailOut)
async def get_scrape_job(
    job_id: int,
    session: AsyncSession = Depends(get_session),
    user: User = Depends(require_admin),
):
    """Detailed job log; management only because it carries server paths."""
    result = await session.execute(
        select(ScrapeJob).where(ScrapeJob.id == job_id)
    )
    job = result.scalar_one_or_none()
    if job is None:
        raise HTTPException(status_code=404, detail="Job not found")

    stale_ids = await _fail_stale_scrape_jobs(session, [job])
    return _job_detail(job, is_stale=job.id in stale_ids)


# --- Cover management ---

async def _remote_game_image(session, game, key, url):
    config = load_config()
    async with httpx.AsyncClient(timeout=30, trust_env=False, proxy=config.proxy or None) as client:
        try:
            response = await _safe_get(client, url)
            response.raise_for_status()
        except httpx.HTTPError:
            raise HTTPException(400, "图片下载失败") from None
    saved = await replace_game_images(session, game, config, {key: response.content})
    logger.info("Remote image saved: game=%s field=%s", game.id, key)
    return saved

@router.post("/games/{game_id}/cover", response_model=MessageResponse)
async def update_game_cover(
    game_id: int,
    cover_url: str | None = Query(default=None),
    session: AsyncSession = Depends(get_session),
    user: User = Depends(require_admin),
):
    """Update a game's cover via URL or mark it for manual update.

    Pass ?cover_url=<url> to download from a URL.
    """
    result = await session.execute(select(Game).where(Game.id == game_id))
    game = result.scalar_one_or_none()
    if game is None:
        raise HTTPException(status_code=404, detail="Game not found")
    ensure_game_unlocked(game)

    if cover_url:
        saved = await _remote_game_image(session, game, "cover_path", cover_url)
        return {"message": "Cover updated", **saved}

    return MessageResponse(message="No cover URL provided")


@router.post("/games/{game_id}/cover/upload")
async def upload_game_cover(
    game_id: int,
    file: UploadFile = File(...),
    session: AsyncSession = Depends(get_session),
    user: User = Depends(require_admin),
):
    """Upload a cover image directly from a local file."""
    result = await session.execute(select(Game).where(Game.id == game_id))
    game = result.scalar_one_or_none()
    if game is None:
        raise HTTPException(status_code=404, detail="Game not found")
    ensure_game_unlocked(game)

    # Validate file type
    import os
    ext = os.path.splitext(file.filename or "cover.jpg")[1].lower()
    if ext not in {".jpg", ".jpeg", ".png", ".gif", ".webp"}:
        logger.warning(
            "Cover upload rejected: actor_id=%s game_id=%s reason=extension",
            user.id,
            game_id,
        )
        raise HTTPException(status_code=400, detail="不支持的图片格式，仅支持 JPG/PNG/GIF/WebP")

    config = load_config()
    try:
        content = await read_upload(file, limit=20 * 1024 * 1024, label="封面")
    except HTTPException as exc:
        logger.warning(
            "Cover upload rejected: actor_id=%s game_id=%s status=%s",
            user.id,
            game_id,
            exc.status_code,
        )
        raise
    saved = await replace_game_images(session, game, config, {"cover_path": content})
    logger.info("Game cover uploaded: game_id=%s", game_id)
    return {"message": "Cover uploaded", **saved}


@router.delete("/games/{game_id}/cover", response_model=MessageResponse)
async def delete_game_cover(
    game_id: int,
    session: AsyncSession = Depends(get_session),
    user: User = Depends(require_admin),
):
    """Remove a game's cover image."""
    result = await session.execute(select(Game).where(Game.id == game_id))
    game = result.scalar_one_or_none()
    if game is None:
        raise HTTPException(status_code=404, detail="Game not found")
    ensure_game_unlocked(game)

    if game.cover_path:
        await replace_game_images(session, game, load_config(), {"cover_path": None})
        logger.info("Game cover removed: game_id=%s", game_id)

    return MessageResponse(message="Cover removed")


# --- Background image management ---

@router.post("/games/{game_id}/background", response_model=MessageResponse)
async def update_game_background(
    game_id: int,
    bg_url: str | None = Query(default=None),
    session: AsyncSession = Depends(get_session),
    user: User = Depends(require_admin),
):
    """Set a custom background image for a game. Pass ?bg_url=<url> to download."""
    result = await session.execute(select(Game).where(Game.id == game_id))
    game = result.scalar_one_or_none()
    if game is None:
        raise HTTPException(status_code=404, detail="Game not found")
    ensure_game_unlocked(game)

    if bg_url:
        await _remote_game_image(session, game, "bg_path", bg_url)
        return MessageResponse(message="Background updated from URL")

    return MessageResponse(message="No background URL provided")


@router.post("/games/{game_id}/background/upload")
async def upload_game_background(
    game_id: int,
    file: UploadFile = File(...),
    session: AsyncSession = Depends(get_session),
    user: User = Depends(require_admin),
):
    """Upload a background/hero image directly from a local file."""
    result = await session.execute(select(Game).where(Game.id == game_id))
    game = result.scalar_one_or_none()
    if game is None:
        raise HTTPException(status_code=404, detail="Game not found")
    ensure_game_unlocked(game)

    import os
    ext = os.path.splitext(file.filename or "bg.jpg")[1].lower()
    if ext not in {".jpg", ".jpeg", ".png", ".gif", ".webp"}:
        logger.warning(
            "Background upload rejected: actor_id=%s game_id=%s reason=extension",
            user.id,
            game_id,
        )
        raise HTTPException(status_code=400, detail="不支持的图片格式，仅支持 JPG/PNG/GIF/WebP")

    config = load_config()
    try:
        content = await read_upload(file, limit=20 * 1024 * 1024, label="背景图")
    except HTTPException as exc:
        logger.warning(
            "Background upload rejected: actor_id=%s game_id=%s status=%s",
            user.id,
            game_id,
            exc.status_code,
        )
        raise
    saved = await replace_game_images(session, game, config, {"bg_path": content})
    logger.info("Game background uploaded: game_id=%s", game_id)
    return {"message": "Background uploaded", **saved}


@router.delete("/games/{game_id}/background", response_model=MessageResponse)
async def delete_game_background(
    game_id: int,
    session: AsyncSession = Depends(get_session),
    user: User = Depends(require_admin),
):
    """Remove a game's custom background image."""
    result = await session.execute(select(Game).where(Game.id == game_id))
    game = result.scalar_one_or_none()
    if game is None:
        raise HTTPException(status_code=404, detail="Game not found")
    ensure_game_unlocked(game)

    if game.bg_path:
        await replace_game_images(session, game, load_config(), {"bg_path": None})
        logger.info("Game background removed: game_id=%s", game_id)

    return MessageResponse(message="Background removed")
