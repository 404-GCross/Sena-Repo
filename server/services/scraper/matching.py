from __future__ import annotations

import asyncio
import logging
import re
from dataclasses import dataclass, field
from pathlib import Path

from services.oauth_tokens import OAuthTokenError
from services.task_stop import stoppable_request

from .base import clean_title, edition_keys, result_score, title_number_groups, title_search_key

logger = logging.getLogger(__name__)
SITES = ("vndb", "steam", "bangumi", "hikarinagi", "nextmoe")


def site(source):
    return "vndb" if source == "vndb_kana" else source


def number(key, value):
    value = str(value or "").strip().lower()
    if key == "vndb":
        value = value.removeprefix("v")
    return value if re.fullmatch("[1-9][0-9]*", value) else ""


def anchors(game):
    return {k: value for k in SITES if (value := number(k, getattr(game, f"{k}_id")))}


def identifiers(source, result):
    ids = {}
    for name, raw in [*result.external_ids.items(), (source, result.source_id)]:
        key = site(name)
        if key not in SITES or not raw:
            continue
        value = number(key, raw)
        if not value or key in ids and ids[key] != value:
            raise ValueError("invalid identifier")
        ids[key] = value
    return ids


@dataclass
class Outcome:
    sources: list[str] = field(default_factory=list)
    attempted: list[str] = field(default_factory=list)
    fields: list[str] = field(default_factory=list)
    errors: list[str] = field(default_factory=list)
    reviews: list[str] = field(default_factory=list)
    image_issues: list[str] = field(default_factory=list)
    anchors: dict[str, str] = field(default_factory=dict)
    skip: str = ""
    pending_images: list[str] = field(default_factory=list)
    replaced_images: dict[str, str] = field(default_factory=dict)

    def discard_images(self):
        for path in self.pending_images:
            try:
                Path(path).unlink(missing_ok=True)
            except OSError:
                logger.warning("Scrape image staging cleanup failed")
        self.pending_images.clear()

    def result(self):
        if self.skip:
            return "skipped", self.skip
        notes = self.reviews + self.errors + self.image_issues
        message = "；".join(dict.fromkeys(notes))[:900]
        if self.fields:
            return ("partial", message) if message else ("success", "资料已保存")
        if self.reviews:
            return "review", message
        if self.errors:
            return "source_error", message
        if self.image_issues:
            return "image_failed", message
        if self.sources:
            return "unchanged", "匹配成功，未发现可写入的变化"
        return "unmatched", "未匹配到可用元数据"


def _queries(game, key, saved):
    if key in saved or getattr(game, f"{key}_id", None):
        if key in saved:
            yield ("v" if key == "vndb" else "") + saved[key], None
        return
    if key == "hikarinagi":
        for anchor, prefix in [("vndb", "v"), ("bangumi", "bgm"), ("steam", "steam")]:
            if anchor in saved:
                yield prefix + saved[anchor], None
    refs = (
        ",".join(
            f"{s}:{'v' if s == 'vndb' else ''}{saved[s]}" for s in ("vndb", "bangumi", "steam") if s in saved
        )
        if key == "nextmoe"
        else ""
    )
    seen = set()
    for title in [game.name, *re.split(r"[、\n]", game.alias or "")[:5]]:
        if edition_keys(title) != edition_keys(game.name) or title_number_groups(
            clean_title(title)
        ) != title_number_groups(clean_title(game.name)):
            continue
        text = clean_title(title)
        if not text or text in seen or re.fullmatch(r"(?:v|hn|bgm|steam)?\d+", text, re.I):
            continue
        seen.add(text)
        yield text, refs or None
        refs = ""


def _release_conflict(game, result, shared, previous):
    titles = [result.title, *result.cover_titles]
    markers = edition_keys(game.name)
    if (
        any(edition_keys(t) - markers for t in titles)
        or markers
        and not any(edition_keys(t) == markers for t in titles)
    ):
        return True
    numbers = title_number_groups(clean_title(game.name))
    release_numbers = {title_number_groups(clean_title(t)) for t in titles if t} - {()}
    if release_numbers != ({numbers} if numbers else set()):
        return True
    if shared:
        return False
    for record in [game, *previous]:
        dates = [str(row.release_date or "") for row in (record, result)]
        if all(re.fullmatch(r"\d{4}-\d{2}-\d{2}", d) for d in dates) and dates[0] != dates[1]:
            return True
        if record.developer and result.developer:
            makers = [
                {title_search_key(d) for d in re.split("[,、，]", row.developer)} for row in (record, result)
            ]
            if makers[0].isdisjoint(makers[1]):
                return True
    return False


async def match_game(game, scrapers, report, progress, timeout):
    known = anchors(game)
    matches = {}
    company = game.developer or getattr(game.__dict__.get("company"), "name", None)
    blocked = set()
    for scraper in sorted(scrapers, key=lambda s: site(s.source_name) not in known):
        source = scraper.source_name
        key = site(source)
        if key in blocked or source == "vndb" and "vndb_kana" in matches:
            continue
        queries = list(_queries(game, key, known))
        if not queries:
            report.reviews.append(f"{source}：编号或标题需要人工核对")
            continue
        for query, refs in queries:
            if source not in report.attempted:
                report.attempted.append(source)
            await progress(source, query)
            if hasattr(scraper, "last_issue"):
                scraper.last_issue = ""
            try:
                result = await asyncio.wait_for(
                    stoppable_request(scraper.search_best(query, company, refs_hint=refs)), timeout=timeout
                )
            except OAuthTokenError:
                if len(scrapers) == 1:
                    raise
                report.errors.append(f"{source} 授权不可用")
                break
            except asyncio.TimeoutError:
                report.errors.append(f"{source} 请求超时")
                break
            except Exception as exc:
                logger.warning(
                    "Scrape query failed game=%s source=%s reason=%s", game.id, source, type(exc).__name__
                )
                report.errors.append(f"{source} 请求失败")
                break
            if not result:
                issue = getattr(scraper, "last_issue", "")
                if issue:
                    bucket = report.reviews if issue.startswith("候选") else report.errors
                    bucket.append(f"{source}：{issue}")
                    if bucket is report.reviews or "授权" in issue or "额度" in issue or "限流" in issue:
                        blocked.add(key)
                    break
                continue
            try:
                ids = identifiers(source, result)
            except ValueError:
                report.reviews.append(f"{source}：来源编号无效或相互冲突")
                blocked.add(key)
                break
            shared = known.keys() & ids.keys()
            if (
                any(known[k] != ids[k] for k in shared)
                or key not in ids
                or getattr(scraper, "last_issue", "").startswith("候选")
                or result.source_name
                and site(result.source_name) != key
            ):
                report.reviews.append(f"{source}：与已绑定作品编号冲突")
                blocked.add(key)
                break
            linked = shared or (key == "hikarinagi" and re.fullmatch(r"(v|bgm|steam)\d+", query))
            if (
                not linked
                and result_score(query, result) < 78
                or _release_conflict(game, result, linked, matches.values())
            ):
                report.reviews.append(f"{source}：无法确认作品或发行版本")
                blocked.add(key)
                break
            if (
                result.hero_url
                and not result.background_media
                and result.hero_url not in result.screenshot_urls
            ):
                result.background_media = [("artwork", result.hero_url)]
            known.update(ids)
            matches[source] = result
            report.sources.append(source)
            break
    report.anchors = known
    return {s.source_name: matches[s.source_name] for s in scrapers if s.source_name in matches}
