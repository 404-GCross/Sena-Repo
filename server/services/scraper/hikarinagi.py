"""Hikarinagi v4 Galgame catalog, using user or application tokens."""

from __future__ import annotations

import logging
import re
import time
from typing import Awaitable, Callable

import httpx

from services.hikarinagi_api import HIKARINAGI_BASE, response_data
from services.oauth_tokens import OAuthTokenError

from .base import (
    MAX_SCRAPED_TAGS,
    BaseScraper,
    ScrapedTag,
    ScraperResult,
    _parse_retry_after,
    clean_title,
)

logger = logging.getLogger(__name__)

HIKARINAGI_TOKEN_URL = "https://id.hikarinagi.org/oidc/token"


class HikarinagiScraper(BaseScraper):
    """Scrape Hikarinagi Galgame metadata."""

    source_name = "hikarinagi"
    max_retries = 2
    retry_delay = 1.2
    throttle_interval = 1.1

    def __init__(
        self,
        proxy: str = "",
        client: httpx.AsyncClient | None = None,
        client_id: str = "",
        client_secret: str = "",
        scope: str = "catalog:full",
        access_token: str = "",
        token_provider: Callable[[bool], Awaitable[str | None]] | None = None,
    ):
        super().__init__(proxy=proxy, client=client)
        self._client_id = client_id
        self._client_secret = client_secret
        self._scope = scope or "catalog:full"
        self._access_token = access_token
        self._token_provider = token_provider
        self._token = ""
        self._token_expires = 0.0

    async def _app_token(self, client: httpx.AsyncClient, *, refresh: bool) -> str:
        if not self._client_id or not self._client_secret:
            raise OAuthTokenError(
                "Hikarinagi 用户授权或客户端凭据未配置，请先绑定 Hikarinagi 账号"
            )

        now = time.monotonic()
        if not refresh and self._token and now < self._token_expires:
            return self._token

        resp = await self._request_with_retry(
            client,
            "POST",
            HIKARINAGI_TOKEN_URL,
            timeout=15.0,
            data={
                "grant_type": "client_credentials",
                "scope": self._scope,
            },
            auth=httpx.BasicAuth(self._client_id, self._client_secret),
            headers={
                "Accept": "application/json",
                "Content-Type": "application/x-www-form-urlencoded",
            },
        )
        data = _object(resp.json())
        token = _text(data.get("access_token"))
        if not token:
            raise RuntimeError("Hikarinagi Token 响应为空")
        expires_in = int(data.get("expires_in") or 3600)
        self._token = token
        refresh_before = 60 if expires_in > 60 else 0
        self._token_expires = now + max(0, expires_in - refresh_before)
        return token

    def _backoff_delay(self, attempt: int, resp: httpx.Response | None = None) -> float:
        delay = super()._backoff_delay(attempt, resp)
        if resp is not None and resp.status_code == 429:
            # The shared retry jitter must not shorten the application's rate-limit window.
            return max(delay, _parse_retry_after(resp.headers.get("Retry-After")) or 0)
        return delay

    async def _api_get(
        self,
        client: httpx.AsyncClient,
        path: str,
        params: dict | None = None,
    ) -> dict:
        headers = {
            "Accept": "application/json",
            "User-Agent": "SenaRepo/0.1 (https://github.com/404-GCross/Sena-Repo)",
        }
        user_token = self._access_token
        if self._token_provider is not None:
            user_token = await self._token_provider(False) or user_token
        for refresh in (False, True):
            token = user_token or await self._app_token(client, refresh=refresh)
            headers["Authorization"] = f"Bearer {token}"
            try:
                resp = await self._request_with_retry(
                    client,
                    "GET",
                    f"{HIKARINAGI_BASE}{path}",
                    params=params,
                    headers=headers,
                    timeout=15.0,
                )
            except httpx.HTTPStatusError as e:
                if e.response.status_code == 401 and not refresh:
                    if not user_token:
                        continue
                    if self._token_provider is not None:
                        user_token = await self._token_provider(True)
                        if user_token:
                            continue
                if e.response.status_code in (401, 403):
                    break
                raise
            return response_data(resp)
        raise OAuthTokenError("Hikarinagi 授权不足或已失效，请检查目录读取权限")

    async def search(
        self,
        name: str,
        company_hint: str | None = None,
        refs_hint: str | None = None,
    ) -> list[ScraperResult]:
        return await self._search(name, best_only=False)

    async def search_best(
        self,
        name: str,
        company_hint: str | None = None,
        refs_hint: str | None = None,
    ) -> ScraperResult | None:
        matches = await self._search(name, best_only=True, company_hint=company_hint)
        return matches[0] if matches else None

    async def _search(self, name: str, *, best_only: bool, company_hint=None) -> list[ScraperResult]:
        # Title cleaning strips bare VNDB identifiers (v17) as version suffixes.
        external = re.fullmatch(r"(v|bgm|steam)([1-9][0-9]*)", name.strip().lower())
        keyword = name.strip() if external else clean_title(name)
        if not keyword:
            return []

        try:
            client = await self._get_client()
            game_id = _normalize_hikarinagi_id(keyword.lower().removeprefix("hn"))
            if game_id:
                detail = await self._get_detail(client, game_id)
                return [detail] if detail else []

            if external:
                prefix, number = external.groups()
                site = {"v": "VNDB", "bgm": "BANGUMI", "steam": "STEAM"}[prefix]
                value = f"v{number}" if prefix == "v" else number
                ids = await self._lookup_games(client, site, value)
                if best_only and len(ids) > 1:
                    self.last_issue = '候选存在歧义，外部编号对应多个作品'
                    logger.info("Hikarinagi lookup ambiguous: site=%s matches=%d", site, len(ids))
                    return []
                results = {}
                for ident in ids[:5]:
                    detail = await self._get_detail(client, ident)
                    if detail and detail.external_ids.get(site.lower(), value) == value:
                        results[detail.source_id] = detail
                return list(results.values())

            hits = await self._search_hits(client, keyword, page_size=5)
            candidates = [row for hit in hits if (row := self._parse_hit(hit))]
            if best_only:
                best = self.pick(keyword, candidates, company_hint)
                candidates = [best] if best else []

            results = {}
            for row in candidates:
                if row.source_id in results:
                    continue
                detail = await self._get_detail(client, row.source_id, row, allow_summary=not best_only)
                if detail:
                    results[detail.source_id] = detail
            return list(results.values())
        except OAuthTokenError:
            raise
        except (httpx.HTTPError, ValueError, RuntimeError) as exc:
            self.last_issue = self.last_issue or 'Hikarinagi 来源异常'
            logger.warning("Hikarinagi search failed: reason=%s", type(exc).__name__)
            return []

    async def _search_hits(
        self,
        client: httpx.AsyncClient,
        keyword: str,
        page_size: int,
    ) -> list[dict]:
        data = await self._api_get(
            client,
            "/search",
            params={"q": keyword, "types": "GALGAME", "page": 1, "page_size": page_size},
        )
        items = data.get("items")
        if not isinstance(items, list):
            raise ValueError("Hikarinagi 搜索结果格式错误")
        return [item for item in items if isinstance(item, dict) and item.get("type") == "GALGAME"]

    async def _lookup_games(self, client: httpx.AsyncClient, site: str, value: str) -> list[str]:
        # Steam identifies releases; only their Galgame parents are work IDs.
        kind = "RELEASE" if site == "STEAM" else "GALGAME"
        data = await self._api_get(client, "/lookup", {"site": site, "values": value, "type": kind})
        ids = {}
        for row in _array(data.get("items")):
            if not isinstance(row, dict) or row.get("value") != value:
                continue
            for match in _array(row.get("matches")):
                if not isinstance(match, dict) or match.get("type") != kind:
                    continue
                works = _array(match.get("parents")) if kind == "RELEASE" else [match]
                for work in works:
                    if _object(work).get("type") != "GALGAME":
                        continue
                    if ident := _normalize_hikarinagi_id(work.get("id")):
                        ids[ident] = None
        return list(ids)

    async def _get_detail(
        self,
        client: httpx.AsyncClient,
        game_id: str,
        fallback: ScraperResult | None = None,
        *,
        allow_summary: bool = False,
    ) -> ScraperResult | None:
        current = _normalize_hikarinagi_id(game_id)
        visited = set()
        while current and current not in visited and len(visited) < 5:
            visited.add(current)
            try:
                data = await self._api_get(client, f"/galgames/{current}")
            except httpx.HTTPStatusError as exc:
                if exc.response.status_code == 404:
                    current = _merged_id(exc.response)
                    if not current:
                        return None
                    logger.info("Hikarinagi game merged: source_id=%s target_id=%s", game_id, current)
                    fallback = None
                    continue
                if exc.response.status_code < 500:
                    raise
                logger.warning("Hikarinagi detail unavailable: source_id=%s status=%s", current, exc.response.status_code)
                return fallback if allow_summary else None
            except httpx.RequestError as exc:
                logger.warning("Hikarinagi detail unavailable: source_id=%s reason=%s", current, type(exc).__name__)
                return fallback if allow_summary else None
            except ValueError:
                logger.warning("Hikarinagi detail response invalid: source_id=%s", current)
                return None
            if data.get("type") != "GALGAME" or _normalize_hikarinagi_id(data.get("id")) != current:
                logger.warning("Hikarinagi detail identity mismatch: source_id=%s", current)
                return None
            return self._parse_detail(data, fallback)
        logger.warning("Hikarinagi merge chain rejected: source_id=%s hops=%d", game_id, len(visited))
        return None

    def _parse_hit(self, item: dict) -> ScraperResult | None:
        source_id = _normalize_hikarinagi_id(item.get("id"))
        titles = _titles(item)
        if not source_id or not titles or item.get("type") != "GALGAME":
            return None
        cover_url = _media_url(item.get("cover"))
        return ScraperResult(
            title=titles[0],
            cover_titles=titles[1:],
            developer=_makers(item.get("makers")),
            release_date=_text(_object(item.get("date")).get("date")),
            cover_url=cover_url,
            cover_urls=[cover_url] if cover_url else [],
            source_id=source_id,
            source_name=self.source_name,
            is_nsfw=item.get("nsfw") if isinstance(item.get("nsfw"), bool) else None,
        )

    def _parse_detail(self, item: dict, fallback: ScraperResult | None) -> ScraperResult | None:
        fallback = fallback or ScraperResult()
        titles = _titles(item) or ([fallback.title, *fallback.cover_titles] if fallback.title else [])
        if not titles:
            return None
        intro = _object(item.get("intro"))
        description = _text(intro.get("chinese")) or _text(intro.get("original"))
        covers = _covers(item)
        urls = list(covers)[:12] or fallback.cover_urls
        screenshots = list(dict.fromkeys(
            url for img in _array(item.get("screenshots")) if (url := _media_url(img))
        ))
        return ScraperResult(
            title=titles[0],
            cover_titles=titles[1:],
            developer=_makers(item.get("developers")) or fallback.developer,
            description=description[:2000],
            release_date=_text(_object(item.get("release")).get("date")) or fallback.release_date,
            cover_url=urls[0] if urls else "",
            cover_urls=urls,
            cover_metadata=covers,
            hero_url=screenshots[0] if screenshots else "",
            screenshot_urls=screenshots,
            external_ids=_external_ids(item),
            source_id=_normalize_hikarinagi_id(item.get("id")),
            source_name=self.source_name,
            is_nsfw=item.get("nsfw") if isinstance(item.get("nsfw"), bool) else fallback.is_nsfw,
            tags=_tags_from_detail(item),
            aliases=list(dict.fromkeys(a for v in _array(item.get("aliases")) if (a := _text(v)))),
        )


def _text(value: object) -> str:
    return value.strip() if isinstance(value, str) else ""


def _object(value: object) -> dict:
    return value if isinstance(value, dict) else {}


def _array(value: object) -> list:
    return value if isinstance(value, list) else []


def _normalize_hikarinagi_id(value: object) -> str:
    text = str(value).strip().lstrip("0")
    return text if re.fullmatch(r"[1-9][0-9]*", text) else ""


def _merged_id(response: httpx.Response) -> str:
    try:
        error = _object(_object(response.json()).get("error"))
    except ValueError:
        return ""
    if error.get("code") != "WIKI_RESOURCE_MERGED":
        return ""
    return _normalize_hikarinagi_id(_object(error.get("details")).get("merged_into"))


def _titles(item: dict) -> list[str]:
    title = _object(item.get("title"))
    return list(dict.fromkeys(
        t for key in ("chinese", "original", "english") if (t := _text(title.get(key)))
    ))


def _makers(values: list | None) -> str:
    names = dict.fromkeys(name for entry in _array(values) if (name := _text(_object(entry).get("name"))))
    return ", ".join(list(names)[:3])


def _external_ids(item: dict) -> dict[str, str]:
    anchors: dict[str, set[str]] = {}
    for entry in _array(item.get("external_ids")):
        site = _text(_object(entry).get("site")).lower()
        value = _text(_object(entry).get("value")).lower()
        if site == "vndb" and re.fullmatch(r"v[1-9][0-9]*", value):
            anchors.setdefault(site, set()).add(value)
        elif site in {"bangumi", "steam"} and re.fullmatch(r"[1-9][0-9]*", value):
            anchors.setdefault(site, set()).add(value)
    return {site: next(iter(ids)) for site, ids in anchors.items() if len(ids) == 1}


def _media_url(image: object) -> str:
    url = _text(_object(image).get("url"))
    return url if url.startswith(("https://", "http://")) else ""


def _covers(item: dict) -> dict[str, dict]:
    original = _text(item.get("original_language")).lower().split("-")[0]
    candidates = []
    for cover in _array(item.get("covers")):
        url = _media_url(cover)
        if not url or cover.get("kind") not in (None, "DIG", "PKGFRONT"):
            continue
        width, height, votes = (
            n if type(n) is int else 0 for n in (cover.get("width"), cover.get("height"), cover.get("votes"))
        )
        language = _text(cover.get("language"))
        lang = language.lower().split("-")[0]
        preference = 0 if lang == "zh" else 1 if not original or lang == original else 2
        rank = (preference == 2, not (height > width > 0), preference, -votes)
        candidates.append((rank, url, {"width": width, "height": height, "language": language,
                                       'original_language': original, 'kind': cover.get('kind')}))
    result = {}
    for _, url, metadata in sorted(candidates, key=lambda row: row[0]):
        result.setdefault(url, metadata)
    return result


def _tags_from_detail(item: dict) -> list[ScrapedTag]:
    values = item.get("tags")
    if not isinstance(values, list):
        return []

    result: list[ScrapedTag] = []
    seen: set[str] = set()
    for entry in values:
        if isinstance(entry, str):
            name = entry.strip()
            likes = 0.0
        elif isinstance(entry, dict):
            name = _text(entry.get("name"))
            likes = _tag_likes(entry.get("likes"))
        else:
            continue
        key = name.casefold()
        if not name or key in seen:
            continue
        seen.add(key)
        result.append(ScrapedTag(name=name, rating=likes))
    result.sort(key=lambda tag: tag.rating, reverse=True)
    return result[:MAX_SCRAPED_TAGS]


def _tag_likes(value: object) -> float:
    try:
        return float(value or 0)
    except (TypeError, ValueError):
        return 0.0
