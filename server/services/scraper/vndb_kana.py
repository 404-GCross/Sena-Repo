"""VNDB Kana scraper — improved with LunaBox alignment."""

from __future__ import annotations

from utils.log_redaction import redact_exception

import logging
import re

from .base import (
    MAX_SCRAPED_TAGS,
    BaseScraper,
    ScrapedTag,
    ScraperResult,
    edition_keys,
    title_number_groups,
)

logger = logging.getLogger(__name__)

VNDB_FIELDS = (
    "id,title,titles.lang,titles.title,titles.latin,titles.official,titles.main,"
    "aliases,"
    "image.url,image.sexual,screenshots.url,description,rating,released,"
    "length,length_minutes,"
    "developers.name,tags.name,tags.rating,tags.spoiler"
)


def _tag_rating(value: object) -> float:
    try:
        return float(value or 0)
    except (TypeError, ValueError):
        return 0.0


def _normalize_vndb_id(value: str) -> str | None:
    query = value.strip().lower()
    if re.fullmatch(r"v?\d+", query):
        return query if query.startswith("v") else f"v{query}"
    return None


def _build_vndb_body(query: str, *, fields: str, results: int = 5) -> dict:
    vndb_id = _normalize_vndb_id(query)
    if vndb_id:
        return {
            "filters": ["id", "=", vndb_id],
            "fields": fields,
            "results": 1,
        }
    return {
        "filters": ["search", "=", query],
        "fields": fields,
        "sort": "searchrank",
        "results": results,
    }


class _VndbScraper(BaseScraper):
    def __init__(self, proxy='', client=None, token=''):
        super().__init__(proxy, client)
        self.headers = {'Content-Type': 'application/json'}
        if token.strip():
            self.headers['Authorization'] = f'Token {token.strip()}'


class VndbKanaScraper(_VndbScraper):
    """VNDB Kana API scraper with Chinese title preference and tag extraction."""

    source_name = "vndb_kana"
    base_url = "https://api.vndb.org/kana/vn"

    async def search(
        self,
        name: str,
        company_hint: str | None = None,
        refs_hint: str | None = None,
    ) -> list[ScraperResult]:
        return await self._search(name, results=5)

    async def search_best(
        self,
        name: str,
        company_hint: str | None = None,
        refs_hint: str | None = None,
    ) -> ScraperResult | None:
        if _normalize_vndb_id(name):
            results = await self._search(name, results=1)
            return results[0] if results else None
        results = await self._search(name, results=5)
        return self.pick(name, results, company_hint)

    async def _search(self, name: str, *, results: int) -> list[ScraperResult]:
        client = await self._get_client()
        parsed_results = []
        try:
            body = _build_vndb_body(name, fields=VNDB_FIELDS, results=results)
            resp = await self._request_with_retry(
                client, "POST", self.base_url,
                json=body,
                headers=self.headers,
            )
            items = resp.json().get("results", [])
            for item in items:
                default = (item.get('image') or {}).get('url') or ''
                row = self._parse(item, default)
                covers = await self._chinese_covers(client, row.source_id, row.title)
                row.cover_metadata = covers
                row.cover_urls = list(dict.fromkeys([*covers, *row.cover_urls]))
                row.cover_url = next(iter(covers), default)
                parsed_results.append(row)
        except Exception as e:
            self.last_issue = self.last_issue or 'VNDB 响应异常'
            logger.warning("VNDB Kana failed for '%s': %s", name, redact_exception(e))
        return parsed_results

    async def _chinese_covers(self, client, vndb_id, title):
        if not vndb_id:
            return {}
        try:
            resp = await self._request_with_retry(
                client,
                "POST",
                "https://api.vndb.org/kana/release",
                json={
                    "filters": ["vn", "=", ["id", "=", vndb_id]],
                    "fields": "id,title,languages.lang,images.url,images.type,images.dims,vns.id,official,released",
                    "sort": "released",
                    "reverse": True,
                    "results": 100,
                },
                headers=self.headers,
            )
            releases = resp.json().get("results", [])
        except Exception as e:
            logger.debug('VNDB release lookup failed: %s', type(e).__name__)
            return {}
        candidates = []
        for release in releases:
            if {vn.get('id') for vn in release.get('vns') or []} != {vndb_id}:
                continue
            release_title = release.get('title') or ''
            if (edition_keys(release_title) != edition_keys(title) or
                    title_number_groups(release_title) != title_number_groups(title)):
                continue
            langs = {
                (lang.get("lang") or "")
                for lang in (release.get("languages") or [])
                if isinstance(lang, dict)
            }
            score = -1
            if "zh-Hans" in langs:
                score = 40
            elif "zh-Hant" in langs:
                score = 35
            elif "zh" in langs:
                score = 30
            if score < 0:
                continue
            if release.get("official"):
                score += 5
            for image in release.get('images') or []:
                if image.get('type') not in ('pkgfront', 'dig') or not image.get('url'):
                    continue
                width, height = image.get('dims') or [0, 0]
                candidates.append(((height <= width, -score), image['url'], {
                    'width': width, 'height': height, 'language': 'zh', 'kind': image['type'],
                    'official_work_id': vndb_id,
                }))
        return {url: meta for _, url, meta in sorted(candidates, key=lambda x: x[0])[:10]}

    def _parse(self, item: dict, cover: str) -> ScraperResult:
        # Pick best display title (Chinese preferred, like LunaBox)
        titles = item.get("titles", [])
        title = self._pick_title(titles) or item.get("title", "")

        # Developer
        devs = item.get("developers", [])
        developer = devs[0].get("name", "") if devs else ""

        # Hero: first landscape screenshot, all screenshots for picker
        screenshots = item.get("screenshots") or []
        hero = screenshots[0].get("url", "") if screenshots else ""
        all_shots = [s.get("url", "") for s in screenshots if s.get("url")]

        # Tags (filter rating >= 1.5, sort by rating desc)
        tags = item.get("tags", [])
        filtered = [t for t in tags if _tag_rating(t.get("rating")) >= 1.5]
        filtered.sort(key=lambda t: _tag_rating(t.get("rating")), reverse=True)
        tag_items = [
            ScrapedTag(
                name=str(t.get("name", "")).strip(),
                rating=_tag_rating(t.get("rating")),
                is_spoiler=bool(t.get("spoiler")),
            )
            for t in filtered[:MAX_SCRAPED_TAGS]
            if str(t.get("name", "")).strip()
        ]

        aliases = [
            str(alias).strip()
            for alias in (item.get("aliases") or [])
            if str(alias or "").strip()
        ]
        cover_titles = [text for row in titles for text in (row.get("title"), row.get("latin")) if text]
        if item.get("title"):
            cover_titles.insert(0, item["title"])

        return ScraperResult(
            title=title,
            developer=developer,
            description=(item.get("description") or ""),
            release_date=(item.get("released") or ""),
            cover_url=cover,
            cover_urls=[item["image"]["url"]] if (item.get("image") or {}).get("url") else [],
            hero_url=hero,
            screenshot_urls=all_shots,
            source_id=str(item.get("id", "")),
            source_name=self.source_name,
            length=(item.get("length") or 0),
            length_minutes=(item.get("length_minutes") or 0),
            is_nsfw=float((item.get("image") or {}).get("sexual") or 0) >= 2.0,
            tags=tag_items,
            aliases=aliases,
            cover_titles=cover_titles,
        )

    def _pick_title(self, titles: list[dict]) -> str:
        """Pick best display title: Chinese > main > official > first."""
        for lang in ("zh-Hans", "zh-Hant", "zh"):
            for t in titles:
                if t.get("lang") == lang:
                    return t.get("title") or t.get("latin") or ""

        # Prefer main + official
        best, best_score = "", -1
        for t in titles:
            name = t.get("title") or t.get("latin") or ""
            if not name:
                continue
            score = 0
            if t.get("main"):
                score += 2
            if t.get("official"):
                score += 1
            if score > best_score:
                best_score = score
                best = name
        return best


class VndbTitlesScraper(_VndbScraper):
    """Legacy VNDB scraper — uses simpler Kana call without titles array."""

    source_name = "vndb"
    base_url = "https://api.vndb.org/kana/vn"

    async def search(
        self,
        name: str,
        company_hint: str | None = None,
        refs_hint: str | None = None,
    ) -> list[ScraperResult]:
        client = await self._get_client()
        results = []
        try:
            fields = "id,title,image.url,image.sexual,screenshots.url,description,rating,released,developers.name"
            body = _build_vndb_body(name, fields=fields)
            resp = await self._request_with_retry(
                client, "POST", self.base_url,
                json=body,
                headers=self.headers,
            )
            for item in resp.json().get("results", []):
                devs = item.get("developers", [])
                image = item.get("image") or {}
                screenshots = item.get("screenshots") or []
                hero = screenshots[0].get("url", "") if screenshots else ""
                all_shots = [s.get("url", "") for s in screenshots if s.get("url")]
                results.append(ScraperResult(
                    title=item.get("title", ""),
                    developer=devs[0].get("name", "") if devs else "",
                    description=item.get("description", ""),
                    release_date=item.get("released", ""),
                    cover_url=image.get("url", ""),
                    hero_url=hero,
                    screenshot_urls=all_shots,
                    source_id=str(item.get("id", "")),
                    source_name=self.source_name,
                    is_nsfw=float((image.get("sexual") or 0)) >= 2.0,
                ))
        except Exception as e:
            self.last_issue = self.last_issue or 'VNDB 响应异常'
            logger.warning("VNDB failed for '%s': %s", name, redact_exception(e))
        return results
