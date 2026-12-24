from __future__ import annotations

import json
import logging
import re
import threading
import time
import unicodedata
from difflib import SequenceMatcher
from pathlib import Path

import httpx
from services.file_source import local_files
from services.patch_index import patch_identity
from services.task_stop import checkpoint
from utils.log_redaction import redact_exception

logger = logging.getLogger(__name__)


DEFAULT_TYPE_KEYWORDS = {
    "translation": ["_Steam_Chinese_Patch"],
    "voice": ["_Steam_Voice_Patch"],
    "story": ["_Steam_Story_Patch"],
    "extra": ["_Steam_Extra_Patch"],
    "misc": [],
}

# Suffix patterns to strip when extracting game name from filename
_NAME_STRIP_PATTERNS = [
    r"_Steam_.*_Patch",      # _Steam_Chinese_Patch, _Steam_extra_Patch
    r"_steam_.*_patch",
    r"_Steam_Patch",
    r"_steam_patch",
    r"_Patch$",
    r"_patch$",
    r"_Steam$",
    r"_steam$",
    r"\[Steam\]",
    r"\[steam\]",
]


def _load_keywords(base_dir: Path) -> dict[str, list[str]]:
    kw_path = base_dir / "patch_type_keywords.json"
    if kw_path.is_file():
        try:
            with open(kw_path, "r", encoding="utf-8") as f:
                data = json.load(f)
            if isinstance(data, dict):
                return {k: v for k, v in data.items() if isinstance(v, list)}
        except Exception:
            pass
    return dict(DEFAULT_TYPE_KEYWORDS)


def guess_type(filename: str, keywords: dict[str, list[str]]) -> str:
    """Case-insensitive keyword match against filename; return type or 'misc'."""
    lower = filename.lower()
    for ptype, words in keywords.items():
        if ptype == "misc":
            continue
        for w in words:
            if w.lower() in lower:
                return ptype
    return "misc"


def extract_game_name(filename: str) -> str:
    """Extract a candidate game name by stripping type suffixes and extension."""
    name = filename
    # Remove file extension
    for ext in (".zip", ".ZIP", ".rar", ".RAR", ".7z", ".7Z", ".tar", ".TAR", ".gz", ".GZ", ".xz", ".XZ"):
        if name.endswith(ext):
            name = name[:-len(ext)]
            break
    # Strip known Steam/patch patterns
    for pattern in _NAME_STRIP_PATTERNS:
        name = re.sub(pattern, "", name, flags=re.IGNORECASE)
    # Clean up separators
    name = name.replace("_", " ").replace("  ", " ").strip()
    return name


_STEAM_SEARCH_LIMIT = 5
_MATCH_ACCEPT_SCORE = 60
_MATCH_MARGIN = 15

# Words that usually mark a derivative release rather than the base game.
_DERIVATIVE_MARKERS = (
    "凸", "hd", "fhd", "remaster", "remastered", "完全版", "体験版", "体验版",
    "demo", "dlc", "fd", "fandisc", "append", "plus", "special", "deluxe",
    "ultimate", "collection", "限定版", "中文版", "汉化版", "汉化", "r18",
)

_APPDETAILS_CACHE: dict[int, dict] = {}
_APPDETAILS_LANGS: dict[int, set[str]] = {}
_STEAM_PROXY_CACHE: str | None = None


def _steam_proxy() -> str:
    global _STEAM_PROXY_CACHE
    if _STEAM_PROXY_CACHE is None:
        try:
            from config import load_config

            _STEAM_PROXY_CACHE = str(load_config().proxy or "").strip()
        except Exception:
            _STEAM_PROXY_CACHE = ""
    return _STEAM_PROXY_CACHE


def _steam_request_kwargs() -> dict:
    checkpoint()
    kwargs: dict = {"timeout": httpx.Timeout(10.0)}
    proxy = _steam_proxy()
    if proxy:
        kwargs["proxy"] = proxy
    return kwargs


_NEXTMOE_API_BASE = "https://api.nextmoe.dev/v2"
_NEXTMOE_THROTTLE_SECONDS = 1.1
_NEXTMOE_LAST_CALL = 0.0
_NEXTMOE_LOCK = threading.Lock()
_NEXTMOE_MATCH_ACCEPT = 60
_NEXTMOE_MATCH_MARGIN = 15
_NEXTMOE_DETAIL_ENRICH_LIMIT = 3


def _nextmoe_mode() -> bool:
    """NextMoe patch enrichment only runs in the exclusive NextMoe scraper mode."""
    try:
        from config import load_config

        enabled = [
            str(source).strip().lower()
            for source in (load_config().scrapers.enabled_scrapers or [])
        ]
        return enabled == ["nextmoe"]
    except Exception:
        return False


def patch_name_source() -> str:
    """Patch game name source in NextMoe mode: "nextmoe" or "steam"."""
    try:
        from config import load_config

        value = str(
            load_config().scrapers.nextmoe_patch_name_source or ""
        ).strip().lower()
    except Exception:
        return "nextmoe"
    return value if value in ("nextmoe", "steam") else "nextmoe"


def _nextmoe_api_key() -> str:
    try:
        from config import load_config

        return str(load_config().scrapers.nextmoe_api_key or "").strip()
    except Exception:
        return ""


def _nextmoe_get(path: str, params: dict) -> dict:
    checkpoint()
    global _NEXTMOE_LAST_CALL
    key = _nextmoe_api_key()
    if not key:
        return {}
    # Batch rescrape calls this from worker threads, so serialise the request
    # window to keep within the per-minute quota.
    with _NEXTMOE_LOCK:
        wait = _NEXTMOE_THROTTLE_SECONDS - (time.monotonic() - _NEXTMOE_LAST_CALL)
        if wait > 0:
            time.sleep(wait)
        checkpoint()
        try:
            with httpx.Client(**_steam_request_kwargs()) as client:
                resp = client.get(
                    f"{_NEXTMOE_API_BASE}{path}",
                    params=params,
                    headers={
                        "Accept": "application/json",
                        "Authorization": f"Bearer {key}",
                        "User-Agent": "SenaRepo/0.1 (https://github.com/404-GCross/Sena-Repo)",
                    },
                )
                resp.raise_for_status()
                payload = resp.json()
        except httpx.HTTPStatusError as exc:
            request_id = exc.response.headers.get("X-Request-ID", "")
            if request_id:
                logger.warning(
                    "NextMoe request failed (%s): %s (X-Request-ID: %s)",
                    path,
                    redact_exception(exc),
                    request_id,
                )
            else:
                logger.warning("NextMoe request failed (%s): %s", path, redact_exception(exc))
            return {}
        except Exception as exc:
            logger.warning("NextMoe request failed (%s): %s", path, exc)
            return {}
        finally:
            _NEXTMOE_LAST_CALL = time.monotonic()
    return payload if isinstance(payload, dict) else {}


def _nextmoe_work_items(name: str) -> list[dict]:
    payload = _nextmoe_get(
        "/catalog/works",
        {"q": name, "limit": "5", "nsfw": "true", "include": "titles,refs"},
    )
    items = payload.get("items")
    if not isinstance(items, list):
        return []
    return [item for item in items if isinstance(item, dict)]


def _nextmoe_work_by_steam_id(app_id: str) -> dict | None:
    payload = _nextmoe_get(
        "/catalog/works",
        {"refs": f"steam:{app_id}", "nsfw": "true", "include": "titles,refs"},
    )
    items = payload.get("items")
    if not isinstance(items, list):
        return None
    for item in items:
        if isinstance(item, dict) and _nextmoe_steam_id(item) == str(app_id):
            return item
    return None


def _nextmoe_localized_value(entry) -> tuple[str, bool]:
    if isinstance(entry, str):
        return entry.strip(), False
    if isinstance(entry, dict):
        value = str(entry.get("value") or entry.get("text") or "").strip()
        return value, bool(entry.get("is_machine"))
    return "", False


def _nextmoe_zh_title(item: dict) -> str:
    """Pick the authored Chinese title, falling back to machine translations."""
    machine = ""
    titles = item.get("titles")
    if isinstance(titles, list):
        for entry in titles:
            if not isinstance(entry, dict):
                continue
            title = str(entry.get("title") or "").strip()
            lang = str(entry.get("lang") or "").strip().lower()
            if not title or not lang.startswith("zh"):
                continue
            if entry.get("is_machine"):
                machine = machine or title
            else:
                return title
    localized = item.get("localized")
    if isinstance(localized, dict):
        for lang, entry in localized.items():
            if not str(lang).lower().startswith("zh"):
                continue
            value, is_machine = _nextmoe_localized_value(entry)
            if value and not is_machine:
                return value
            if value:
                machine = machine or value
    return machine


def _nextmoe_steam_id(item: dict) -> str:
    """Extract the Steam ref from a NextMoe work's identity anchors."""
    rows: list[tuple[str, str]] = []
    refs = item.get("refs")
    if isinstance(refs, dict):
        for source, entry in refs.items():
            if isinstance(entry, dict):
                rows.append(
                    (
                        str(source),
                        str(
                            entry.get("external_id")
                            or entry.get("id")
                            or entry.get("value")
                            or ""
                        ),
                    )
                )
            elif isinstance(entry, str):
                rows.append((str(source), entry))
    elif isinstance(refs, list):
        for entry in refs:
            if isinstance(entry, str):
                source, _, external = entry.partition(":")
                rows.append((source, external.strip()))
            elif isinstance(entry, dict):
                rows.append(
                    (
                        str(
                            entry.get("source")
                            or entry.get("kind")
                            or entry.get("type")
                            or ""
                        ),
                        str(
                            entry.get("external_id")
                            or entry.get("id")
                            or entry.get("value")
                            or entry.get("slug")
                            or ""
                        ),
                    )
                )
    for source, external in rows:
        if source.strip().lower() == "steam" and str(external).strip().isdigit():
            return str(external).strip()
    return ""


def nextmoe_match_by_name(name: str) -> tuple[str, str]:
    """Return (app_id, best_matching_title) for a unique best match.

    The title is the work's title that scored best against the query, so a
    patch named after an alias keeps that alias instead of the default zh-Hans
    title; it falls back to the zh-Hans title when nothing scored.
    """
    query = _normalize_for_match(name)
    if not query:
        return "", ""
    rows: list[tuple[int, str, str, str]] = []
    for item in _nextmoe_work_items(extract_game_name(name) or name):
        app_id = _nextmoe_steam_id(item)
        if not app_id:
            continue
        score, title = _best_nextmoe_title(query, item)
        rows.append(
            (
                score,
                app_id,
                title or _nextmoe_zh_title(item),
                str(item.get("id") or ""),
            )
        )
    if not rows:
        return "", ""
    rows.sort(key=lambda row: -row[0])
    if rows[0][0] < _NEXTMOE_MATCH_ACCEPT:
        # The list endpoint carries no `titles` block, so official English
        # names and player aliases only show up on the detail endpoint.
        rows = _enrich_nextmoe_rows(query, rows)
        rows.sort(key=lambda row: -row[0])
    best = rows[0]
    if best[0] < _NEXTMOE_MATCH_ACCEPT:
        return "", ""
    if len(rows) > 1 and best[0] - rows[1][0] < _NEXTMOE_MATCH_MARGIN:
        return "", ""
    return best[1], best[2]


def nextmoe_match_by_refs(app_id: str, name: str) -> tuple[str, str]:
    """Resolve (app_id, title) through the steam ref before falling back.

    Only accepted when the ref work still matches the patch name, so the
    lookup stays an equivalent shortcut of the name search.
    """
    query = _normalize_for_match(name)
    if not query:
        return "", ""
    work = _nextmoe_work_by_steam_id(str(app_id))
    if not work:
        return "", ""
    score, title = _best_nextmoe_title(query, work)
    if score < _NEXTMOE_MATCH_ACCEPT:
        return "", ""
    return _nextmoe_steam_id(work), title or _nextmoe_zh_title(work)


def _best_nextmoe_title(query: str, item: dict) -> tuple[int, str]:
    """Score every title a work carries and keep the best-scoring one."""
    best_score = 0
    best_title = ""
    for title in _nextmoe_candidate_titles(item):
        score = _name_match_score(query, _normalize_for_match(title))
        if score > best_score:
            best_score = score
            best_title = title
    return best_score, best_title


def _enrich_nextmoe_rows(
    query: str,
    rows: list[tuple[int, str, str, str]],
) -> list[tuple[int, str, str, str]]:
    """Rescore the top candidates against their detail titles.

    `titles` only exists on the single-work endpoint; no collection lane
    returns it, so this stays one detail request per candidate.
    """
    enriched: list[tuple[int, str, str, str]] = []
    for index, (score, app_id, title, work_id) in enumerate(rows):
        if index < _NEXTMOE_DETAIL_ENRICH_LIMIT and work_id:
            detail = _nextmoe_work_detail(work_id)
            if detail:
                detail_score, detail_title = _best_nextmoe_title(query, detail)
                if detail_score > score:
                    score = detail_score
                    title = detail_title
        enriched.append((score, app_id, title, work_id))
    return enriched


def _nextmoe_work_detail(work_id: str) -> dict:
    payload = _nextmoe_get(
        f"/catalog/works/{work_id}",
        {"nsfw": "true", "include": "titles,refs"},
    )
    return payload if isinstance(payload, dict) else {}


def _nextmoe_candidate_titles(item: dict) -> list[str]:
    """Collect every title a work carries.

    The list endpoint returns no `titles` block, so display_name, latin and
    the localized values are the only names available there.
    """
    titles: list[str] = []

    def add(value: object) -> None:
        text = str(value or "").strip()
        if text and text not in titles:
            titles.append(text)

    add(_nextmoe_zh_title(item))
    raw_titles = item.get("titles")
    if isinstance(raw_titles, list):
        for entry in raw_titles:
            if isinstance(entry, dict):
                add(entry.get("title"))
    add(item.get("display_name"))
    add(item.get("latin"))
    localized = item.get("localized")
    if isinstance(localized, dict):
        for entry in localized.values():
            value, _ = _nextmoe_localized_value(entry)
            add(value)
    return titles


def nextmoe_name_for_app_id(app_id: str) -> str:
    work = _nextmoe_work_by_steam_id(str(app_id))
    return _nextmoe_zh_title(work) if work else ""


def steam_name_for_app_id(app_id) -> str:
    try:
        return fetch_game_name(int(app_id)) or ""
    except (TypeError, ValueError):
        return ""


def enrich_identity(app_id: int | None, file_name: str) -> tuple[int | None, str]:
    """Resolve app_id/name; NextMoe mode goes through NextMoe only."""
    if _nextmoe_mode():
        nm_title = ""
        if not app_id:
            nm_id, nm_title = nextmoe_match_by_name(file_name)
            if nm_id.isdigit():
                app_id = int(nm_id)
        if app_id and patch_name_source() == "steam":
            game_name = (
                steam_name_for_app_id(app_id)
                or nm_title
                or nextmoe_name_for_app_id(str(app_id))
            )
        elif nm_title:
            game_name = nm_title
        elif app_id:
            game_name = nextmoe_name_for_app_id(str(app_id))
        else:
            game_name = ""
        return app_id, game_name
    game_name = steam_name_for_app_id(app_id) if app_id else ""
    return app_id, game_name


def _load_appdetails(app_id: int, langs: tuple[str, ...] = ("schinese",)) -> dict:
    """Cached Steam appdetails lookup: names, type and the parent app of a DLC.

    Titles differ per language ("LOVEPICAL-POPPY!" is "缘起甜韵趣恋丛生！" on the
    Chinese store), so callers can ask for the languages they need.
    """
    entry = _APPDETAILS_CACHE.setdefault(app_id, {"names": [], "type": "", "fullgame": None})
    fetched = _APPDETAILS_LANGS.setdefault(app_id, set())
    for lang in langs:
        if lang in fetched:
            continue
        try:
            with httpx.Client(**_steam_request_kwargs()) as client:
                resp = client.get(
                    "https://store.steampowered.com/api/appdetails",
                    params={"appids": app_id, "l": lang},
                    headers={"User-Agent": "Sena-Repo/1.0"},
                )
                resp.raise_for_status()
                data = resp.json()
        except Exception as exc:
            logger.warning("Steam appdetails failed for app_id=%s lang=%s: %s", app_id, lang, redact_exception(exc))
            continue
        # A completed request is required before the language is marked fetched,
        # so transient failures can be retried on the next call.
        fetched.add(lang)
        details = (data.get(str(app_id)) or {}).get("data") or {}
        if not details:
            continue
        name = str(details.get("name") or "")
        if name and name not in entry["names"]:
            entry["names"].append(name)
        if not entry["type"] and details.get("type"):
            entry["type"] = str(details["type"]).lower()
        fullgame = details.get("fullgame")
        if entry["fullgame"] is None and isinstance(fullgame, dict) and fullgame.get("appid"):
            try:
                entry["fullgame"] = int(fullgame["appid"])
            except (TypeError, ValueError):
                entry["fullgame"] = None
    return entry


def _appdetails(app_id: int) -> dict:
    return _load_appdetails(int(app_id), ("schinese", "english"))


def fetch_game_name(app_id: int) -> str:
    """Fetch game name from Steam Store API by app_id. Prefers schinese, falls back to english."""
    try:
        names = _appdetails(int(app_id)).get("names") or []
    except (TypeError, ValueError):
        return ""
    return names[0] if names else ""


def _normalize_for_match(value: str) -> str:
    """Normalize a title for comparison: strip patch/extension noise, full-width
    forms, separators and case."""
    text = unicodedata.normalize("NFKC", extract_game_name(value or ""))
    text = text.casefold()
    # Drop every separator/symbol ("Making*Lovers" vs "Making Lovers") but keep letters, digits and CJK.
    return re.sub(r"\W+", "", text)


def _has_derivative_marker(text: str) -> bool:
    return any(marker in text for marker in _DERIVATIVE_MARKERS)


def _name_match_score(query: str, candidate: str) -> int:
    """Score how well a Steam title matches the wanted game name."""
    if not query or not candidate:
        return 0
    if query == candidate:
        return 100
    if candidate.startswith(query):
        extra = candidate[len(query):]
        score = 85 - min(30, 5 * len(extra))
        if _has_derivative_marker(extra) or any(ch.isdigit() for ch in extra):
            score -= 25
        return max(0, score)
    if query.startswith(candidate):
        extra = query[len(candidate):]
        return max(0, 70 - 5 * len(extra))
    if query in candidate or candidate in query:
        upgraded = _fuzzy_match_score(query, candidate)
        return upgraded if upgraded else 45
    return _fuzzy_match_score(query, candidate)


def _fuzzy_match_score(query: str, candidate: str) -> int:
    """Similarity fallback for titles that differ by particles or extra words.

    Guessing is only allowed when the difference carries neither digits
    (sequels) nor derivative markers (FD/完全版/汉化版 ...).
    """
    ratio = SequenceMatcher(None, query, candidate).ratio()
    if ratio < 0.8:
        return 0
    difference = _difference_text(query, candidate)
    if any(ch.isdigit() for ch in difference) or _has_derivative_marker(difference):
        return 0
    return 60 + int((ratio - 0.8) * 75)


def _difference_text(left: str, right: str) -> str:
    return "".join(ch for ch in set(left + right) if (ch in left) != (ch in right))


def search_steam_app_id(game_name: str) -> int | None:
    """Search Steam for the base game of a patch.

    Steam's search ranks DLC and derivative releases first (for example
    "常轨脱离Creative凸" is a DLC of "常轨脱离Creative"), so candidates are scored
    by name and non-game entries are followed back to their ``fullgame``.
    Anything ambiguous returns None instead of guessing.
    """
    query = _normalize_for_match(game_name)
    if not query:
        return None
    try:
        with httpx.Client(**_steam_request_kwargs()) as client:
            resp = client.get(
                "https://store.steampowered.com/api/storesearch/",
                params={"term": game_name, "l": "schinese", "cc": "CN"},
                headers={"User-Agent": "Sena-Repo/1.0"},
            )
            resp.raise_for_status()
            data = resp.json()
    except Exception as exc:
        logger.warning("Steam search failed for %r: %s", game_name, redact_exception(exc))
        return None

    items = [item for item in (data.get("items") or [])[:_STEAM_SEARCH_LIMIT] if isinstance(item.get("id"), int)]

    def collect(langs: tuple[str, ...]) -> list[dict]:
        collected: list[dict] = []
        for item in items:
            app_id = int(item["id"])
            info = _load_appdetails(app_id, langs)
            names = info.get("names") or [str(item.get("name") or "")]
            best_name = names[0]
            best_score = _name_match_score(query, _normalize_for_match(best_name))
            for candidate_name in names[1:]:
                score = _name_match_score(query, _normalize_for_match(candidate_name))
                if score > best_score:
                    best_name, best_score = candidate_name, score
            collected.append({
                "app_id": app_id,
                "name": best_name,
                "normalized": _normalize_for_match(best_name),
                "type": info.get("type") or "",
                "fullgame": info.get("fullgame"),
                "score": best_score,
            })
        return collected

    candidates = collect(("schinese",))
    # Romanized titles are listed under a totally different Chinese name, so only
    # then pay for the extra languages (the schinese lookup stays cached).
    if query.isascii() and not any(
        c["normalized"] == query or (c["type"] == "game" and c["score"] >= _MATCH_ACCEPT_SCORE)
        for c in candidates
    ):
        candidates = collect(("schinese", "english", "japanese"))
    if not candidates:
        return None

    # 1) The patch name itself matches an entry exactly (base game or the DLC it targets).
    for candidate in sorted(candidates, key=lambda c: (c["type"] != "game", -c["score"])):
        if candidate["normalized"] == query:
            return candidate["app_id"]

    # 2) Closest candidate is a DLC/demo: fall back to its base game.
    best = max(candidates, key=lambda c: c["score"])
    if best["score"] > 0 and best["type"] != "game" and best["fullgame"]:
        parent_id = best["fullgame"]
        parent = _load_appdetails(parent_id, ("schinese", "english", "japanese"))
        parent_names = parent.get("names") or []
        parent_score = max(
            (_name_match_score(query, _normalize_for_match(name)) for name in parent_names),
            default=0,
        )
        if (parent.get("type") or "game") == "game" and parent_score >= _MATCH_ACCEPT_SCORE:
            logger.info(
                "Steam search %r: %s(%s) is %s, using base game %s(%s)",
                game_name, best["app_id"], best["name"], best["type"] or "not-a-game",
                parent_id, parent_names[0] if parent_names else "",
            )
            return parent_id

    # 3) Best plain game title, but only when it clearly wins.
    games = sorted(
        [c for c in candidates if c["type"] == "game" and c["score"] >= _MATCH_ACCEPT_SCORE],
        key=lambda c: -c["score"],
    )
    if games and (len(games) == 1 or games[0]["score"] - games[1]["score"] >= _MATCH_MARGIN):
        return games[0]["app_id"]

    logger.warning(
        "Steam search %r is ambiguous, leaving app_id empty; candidates=%s",
        game_name,
        [(c["app_id"], c["name"], c["type"] or "?", c["score"]) for c in candidates],
    )
    return None


def guess_app_id(rel_path: str, filename: str = "") -> int | None:
    """Try to get app_id from filename (numeric ID) or Steam search (game name)."""
    name = rel_path.split("/")[-1]

    # Try numeric extraction from filename: 123456.zip
    m = re.match(r"^(\d{3,8})\..+$", name)
    if m:
        return int(m.group(1))

    # Try numeric from parent folder: 123456/v2.zip
    parent = rel_path.split("/")[0] if "/" in rel_path else ""
    m = re.match(r"^(\d{3,8})$", parent)
    if m:
        return int(m.group(1))

    # NextMoe mode resolves by name through NextMoe in enrich_identity instead.
    if _nextmoe_mode():
        return None

    # Steam search by game name
    search_name = filename or name
    game_name = extract_game_name(search_name)
    if game_name:
        return search_steam_app_id(game_name)

    return None


def scan_patches_dir(
    base_dir: Path,
    analysis_mode: str = "auto",
    on_progress=None,
) -> list[dict]:
    """Scan recurisvely for archive files, auto-detect app_id and type from name."""
    keywords = _load_keywords(base_dir)
    archives = []
    exts = (".zip", ".ZIP", ".rar", ".RAR", ".7z", ".7Z", ".tar", ".TAR", ".gz", ".GZ", ".xz", ".XZ")
    files = {f: info.st_size for f, info in local_files(base_dir) if f.suffix.lower() in exts}
    ordered = sorted(files.keys())
    total = len(ordered)
    for index, f in enumerate(ordered, start=1):
        checkpoint()
        rel = str(f.relative_to(base_dir)).replace("\\", "/")
        app_id = guess_app_id(rel, f.name)
        app_id, game_name = enrich_identity(app_id, f.name)
        ptype = guess_type(f.name, keywords)
        # Use extracted game name as label if available
        label = extract_game_name(f.name) if not app_id else ""
        archives.append({
            "patch_id": patch_identity("local", None, rel),
            "app_id": app_id,
            "file": rel,
            "size": files[f],
            "analysis_mode": analysis_mode,
            "patch_dir": "",
            "target_dir": "",
            "manifest_status": "pending",
            "label": label,
            "type": ptype,
            "game_name": game_name,
        })
        if on_progress:
            on_progress(index, total, f.name)
    return archives


def scan_patches_source(
    source,
    root_path: str,
    source_type: str = "local",
    source_id: int | None = None,
    analysis_mode: str = "auto",
    on_progress=None,
) -> list[dict]:
    """Scan a generic file source for patch archive files."""
    from services.file_source import canonical_source_path

    keywords = dict(DEFAULT_TYPE_KEYWORDS)
    archives = []
    exts = (".zip", ".rar", ".7z", ".tar", ".gz", ".xz")
    root = root_path.rstrip("/")
    stack = [root_path]
    entries = []
    while stack:
        checkpoint()
        current = stack.pop()
        for entry in source.list(current):
            if entry.is_dir:
                stack.append(entry.path)
                continue
            if not entry.name.lower().endswith(exts):
                continue
            entries.append(entry)
    entries.sort(key=lambda e: e.path)
    total = len(entries)
    for index, entry in enumerate(entries, start=1):
        checkpoint()
        rel = entry.path[len(root):].lstrip("/") if entry.path.startswith(root) else entry.name
        app_id = guess_app_id(rel, entry.name)
        app_id, game_name = enrich_identity(app_id, entry.name)
        ptype = guess_type(entry.name, keywords)
        label = extract_game_name(entry.name) if not app_id else ""
        archives.append({
            "patch_id": patch_identity(source_type, source_id, entry.path),
            "app_id": app_id,
            "file": canonical_source_path(source_type, source_id, entry.path),
            "source_type": source_type,
            "source_id": source_id,
            "source_path": entry.path,
            "display_file": rel,
            "size": entry.size,
            "analysis_mode": analysis_mode,
            "patch_dir": "",
            "target_dir": "",
            "manifest_status": "pending",
            "label": label,
            "type": ptype,
            "game_name": game_name,
        })
        if on_progress:
            on_progress(index, total, entry.name)
    return archives
