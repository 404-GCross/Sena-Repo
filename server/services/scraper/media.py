from __future__ import annotations

import asyncio
import io
import logging
import re
from pathlib import Path
from urllib.parse import unquote, urlsplit

import httpx
from PIL import Image, ImageOps, ImageStat

from services.game_images import EXTENSIONS
from services.task_stop import checkpoint, stoppable_request

from .base import edition_keys, title_number_groups

logger = logging.getLogger(__name__)


def valid_image(path):
    if not path:
        return False
    try:
        with Image.open(path) as image:
            if image.format not in EXTENSIONS or image.width * image.height > 20_000_000:
                return False
            image.load()
            return True
    except (OSError, ValueError, SyntaxError, Image.DecompressionBombError):
        return False


def _dimensions(data, cover):
    with Image.open(io.BytesIO(data)) as image:
        if (
            image.format not in EXTENSIONS
            or image.width * image.height > 20_000_000
            or getattr(image, "is_animated", False)
        ):
            raise ValueError("invalid image")
        image.verify()
    with Image.open(io.BytesIO(data)) as image:
        frame = ImageOps.exif_transpose(image)
        w, h = frame.size
        if min(w, h) < 32:
            raise ValueError("thumbnail or placeholder")
        if cover:
            if not 0.46 <= w / h <= 2.15:
                raise ValueError("cover proportions")
            # A straight, high-contrast divider in the middle often separates two covers.
            sample = frame.convert("L").resize((96, 96))
            for axis in (sample, sample.transpose(Image.Transpose.TRANSPOSE)):
                rows = [ImageStat.Stat(axis.crop((0, i, 96, i + 1))) for i in range(41, 55)]
                if any(
                    row.stddev[0] < 2
                    and abs(row.mean[0] - rows[i - 2].mean[0]) > 45
                    and abs(row.mean[0] - rows[i + 2].mean[0]) > 45
                    for i, row in enumerate(rows)
                    if 2 <= i < 12
                ):
                    raise ValueError("cover divider")
        elif w <= h:
            raise ValueError("not landscape")
        return w, h


async def fetch_image(client, url, *, cover):
    from services.agent.images import remote_image_bytes

    try:
        data = await stoppable_request(asyncio.wait_for(remote_image_bytes(client, url), timeout=45))
        width, height = await asyncio.to_thread(_dimensions, data, cover)
        return data, width, height
    except (
        OSError,
        ValueError,
        SyntaxError,
        EOFError,
        asyncio.TimeoutError,
        httpx.HTTPError,
        Image.DecompressionBombError,
    ) as exc:
        logger.warning(
            "Scrape image rejected: kind=%s reason=%s", "cover" if cover else "background", type(exc).__name__
        )
        return None


def _language(value):
    code = re.split("[-_]", str(value or "").lower())[0]
    return "zh" if code in ("cn", "schinese", "tchinese", "zho") else code


def _covers(results):
    excluded = {
        url
        for r in results
        for url in [r.hero_url, *r.screenshot_urls, *(u for _, u in r.background_media)]
        if url
    }
    candidates = {}
    for index, result in enumerate(results):
        for url in [result.cover_url, *result.cover_urls, *result.cover_metadata]:
            if not url or url in excluded or url in candidates:
                continue
            meta = result.cover_metadata.get(url, {})
            kind = str(meta.get("kind") or "").casefold()
            if meta.get("layout") in ("collage", "stacked", "screenshot", "background"):
                continue
            try:
                path = unquote(urlsplit(url).path)
            except ValueError:
                continue
            if re.search(
                r"(?:^|[./_-])(?:screenshots?|backgrounds?|collage|mosaic|pkgback|banner|hero|stacked)(?:[./_-]|$)",
                path,
                re.I,
            ):
                continue
            if kind not in ("", "cover", "front", "dig", "digital", "pkgfront", "package_front", "primary"):
                continue
            release = meta.get("release_title")
            if release and (
                edition_keys(release) != edition_keys(result.title)
                or title_number_groups(release) != title_number_groups(result.title)
            ):
                continue
            if str(meta.get("work_id") or meta.get("official_work_id") or result.source_id) != str(
                result.source_id
            ):
                continue
            lang, original = _language(meta.get("language")), _language(meta.get("original_language"))
            if lang and original and lang not in ("zh", original):
                continue
            wide = meta.get("width", 0) > meta.get("height", 0) > 0
            candidates[url] = (wide, 0 if lang == "zh" else 1 if lang and lang == original else 2, index)
    return sorted(candidates.items(), key=lambda pair: pair[1])


async def choose_images(results, client, cover, background, report):
    changes = {}
    if cover:
        best = None
        for url, (_, other, index) in _covers(results)[:12]:
            checkpoint()
            if best and (False, other, index) >= best[0]:
                continue
            asset = await fetch_image(client, url, cover=True)
            if asset:
                data, w, h = asset
                rank = (w >= h, other, index)
                if best is None or rank < best[0]:
                    best = (rank, data)
        if best:
            changes["cover_path"] = best[1]
        else:
            report.image_issues.append("没有可用的作品正封")
    if background:
        from services.agent.backgrounds import ranked_backgrounds

        urls = ranked_backgrounds("artwork", results, saved_ids=report.anchors)
        for url in urls[:10]:
            checkpoint()
            asset = await fetch_image(client, url, cover=False)
            if asset:
                changes["bg_path"] = asset[0]
                break
        else:
            report.image_issues.append("没有可用的横向背景或截图")
    return changes


def same_content(path, data):
    if not path:
        return False
    try:
        return Path(path).stat().st_size == len(data) and Path(path).read_bytes() == data
    except OSError:
        return False
