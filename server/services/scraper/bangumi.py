"""Bangumi scraper — v0 POST API with mirror fallback."""

from __future__ import annotations

import logging

import httpx

from .base import (
    MAX_SCRAPED_TAGS,
    BaseScraper,
    ScrapedTag,
    ScraperResult,
    clean_title,
)

logger = logging.getLogger(__name__)

BGM_MAIN = "https://api.bgm.tv"
BGM_MIRROR = "https://api.bangumi.one"


class BangumiScraper(BaseScraper):
    """Scrape Bangumi via v0 POST API with optional token + mirror fallback."""

    source_name = "bangumi"

    def __init__(
        self,
        proxy: str = "",
        token: str = "",
        client: httpx.AsyncClient | None = None,
    ):
        super().__init__(proxy=proxy, client=client)
        self.token = token

    async def search(
        self,
        name: str,
        company_hint: str | None = None,
        refs_hint: str | None = None,
    ) -> list[ScraperResult]:
        keyword = clean_title(name)
        if not keyword:
            return []

        # Try main endpoint first, then mirror (shorter timeout in CN)
        for endpoint, timeout in [(BGM_MAIN, 8.0), (BGM_MIRROR, 12.0)]:
            try:
                if keyword.isdigit():
                    results = await self._get_subject(endpoint, keyword, timeout)
                else:
                    results = await self._do_search(endpoint, keyword, timeout)
                if results:
                    return results
            except Exception as e:
                self.last_issue = self.last_issue or 'Bangumi 响应异常'
                logger.debug('Bangumi query failed: %s', type(e).__name__)
                if isinstance(e, httpx.HTTPStatusError) and e.response.status_code in (401, 403, 429):
                    break
        return []

    async def search_best(
        self,
        name: str,
        company_hint: str | None = None,
        refs_hint: str | None = None,
    ) -> ScraperResult | None:
        """Batch path: pick from legacy search, then enrich aliases via v0 detail."""
        keyword = clean_title(name)
        if not keyword:
            return None
        results = await self.search(name, company_hint)
        if not results:
            return None
        if keyword.isdigit():
            return results[0]
        best = self.pick(keyword, results, company_hint)
        if best is None or not best.source_id.isdigit():
            return best
        for endpoint, timeout in [(BGM_MAIN, 8.0), (BGM_MIRROR, 12.0)]:
            try:
                detail = await self._get_subject(endpoint, best.source_id, timeout)
            except Exception as e:
                logger.debug('Bangumi detail failed: %s', type(e).__name__)
                if isinstance(e, httpx.HTTPStatusError) and e.response.status_code in (401, 403, 429):
                    return None
                continue
            if detail and detail[0].source_id == best.source_id:
                return detail[0]
        return best

    async def _do_search(
        self, endpoint: str, keyword: str, timeout: float
    ) -> list[ScraperResult]:
        kwargs = {"timeout": httpx.Timeout(timeout)}
        if self.proxy:
            kwargs["proxy"] = self.proxy
        async with httpx.AsyncClient(**kwargs) as client:
            headers = {
                "Accept": "application/json",
                "User-Agent": "SenaRepo/0.1 (https://github.com/404-GCross/Sena-Repo)",
            }
            # Old API for better Chinese search (same as Playnite)
            if endpoint == BGM_MAIN and self.token.strip():
                headers['Authorization'] = f'Bearer {self.token.strip()}'
            from urllib.parse import quote as url_quote
            url = f"{endpoint}/search/subject/{url_quote(keyword)}?type=4&responseGroup=large&max_results=5"
            resp = await self._request_with_retry(client, "GET", url, headers=headers)
            data = resp.json()
            results = []
            for item in data.get("list", []):
                results.append(self._parse(item))
            return results

    async def _get_subject(
        self, endpoint: str, subject_id: str, timeout: float
    ) -> list[ScraperResult]:
        kwargs = {"timeout": httpx.Timeout(timeout)}
        if self.proxy:
            kwargs["proxy"] = self.proxy
        async with httpx.AsyncClient(**kwargs) as client:
            headers = {
                "Accept": "application/json",
                "User-Agent": "SenaRepo/0.1 (https://github.com/404-GCross/Sena-Repo)",
            }
            if endpoint == BGM_MAIN and self.token.strip():
                headers['Authorization'] = f'Bearer {self.token.strip()}'
            resp = await self._request_with_retry(
                client, "GET", f"{endpoint}/v0/subjects/{subject_id}", headers=headers
            )
            item = resp.json()
            if item.get('type', 4) != 4 or str(item.get('id')) != subject_id:
                self.last_issue = '候选类型或编号不符'
                return []
            return [self._parse(item)]

    def _parse(self, item: dict) -> ScraperResult:
        images = item.get('images') or {}
        cover = images.get("large", "") or images.get("common", "") or images.get("grid", "")
        if cover.startswith("//"):
            cover = "https:" + cover

        tag_items: list[ScrapedTag] = []
        seen_tags: set[str] = set()
        for tag in item.get("tags", []) or []:
            name = str(tag.get("name", "")).strip() if isinstance(tag, dict) else ""
            key = name.casefold()
            if not name or key in seen_tags:
                continue
            seen_tags.add(key)
            tag_items.append(ScrapedTag(name=name))
            if len(tag_items) >= MAX_SCRAPED_TAGS:
                break

        return ScraperResult(
            title=item.get("name_cn", "") or item.get("name", ""),
            developer=next((row['value'] for row in item.get('infobox') or [] if isinstance(row, dict)
                            and row.get('key') in ('开发', '开发商') and isinstance(row.get('value'), str)), ''),
            description=item.get("summary", ""),
            release_date=item.get("date", "") or item.get("air_date", ""),
            cover_url=cover,
            cover_titles=[name for name in (item.get("name"), item.get("name_cn")) if name],
            source_id=str(item.get("id", "")),
            source_name=self.source_name,
            is_nsfw=item.get('nsfw') if isinstance(item.get('nsfw'), bool) else None,
            tags=tag_items,
            aliases=_infobox_aliases(item.get("infobox")),
        )


def _infobox_aliases(value) -> list[str]:
    """Read the 别名 rows from a Bangumi infobox block."""
    if not isinstance(value, list):
        return []
    aliases: list[str] = []
    for row in value:
        if not isinstance(row, dict):
            continue
        if str(row.get("key") or "").strip() != "别名":
            continue
        entry = row.get("value")
        if isinstance(entry, str):
            aliases.append(entry)
        elif isinstance(entry, list):
            for item in entry:
                if isinstance(item, dict):
                    aliases.append(str(item.get("v") or ""))
                elif isinstance(item, str):
                    aliases.append(item)
    return [alias.strip() for alias in aliases if alias.strip()]
