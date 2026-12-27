"""Application configuration loaded from YAML, env vars, and CLI args."""

from __future__ import annotations

import argparse
import json
import logging
import os
from dataclasses import dataclass, field, fields as dataclass_fields
from pathlib import Path

import yaml

logger = logging.getLogger(__name__)


def _parse_csv_list(value) -> list[str]:
    if value is None:
        return []
    if isinstance(value, str):
        values = value.split(",")
    else:
        values = value
    return [str(item).strip() for item in values if str(item).strip()]


def _parse_positive_int(value, default: int) -> int:
    try:
        parsed = int(value)
    except (TypeError, ValueError):
        return default
    return parsed if parsed > 0 else default


def _parse_bool(value, default: bool = False) -> bool:
    if isinstance(value, bool):
        return value
    if isinstance(value, str):
        normalized = value.strip().lower()
        if normalized in {"1", "true", "yes", "on"}:
            return True
        if normalized in {"0", "false", "no", "off"}:
            return False
    return default


SCRAPER_SOURCE_ORDER = ["hikarinagi", "vndb_kana", "bangumi", "steam", "nextmoe"]
DEFAULT_ENABLED_SCRAPERS = ["hikarinagi", "vndb_kana", "bangumi", "steam"]


def _normalize_source_list(value, default: list[str]) -> list[str]:
    allowed = set(SCRAPER_SOURCE_ORDER)
    result: list[str] = []
    if isinstance(value, list):
        for source in value:
            source = str(source).strip()
            if source in allowed and source not in result:
                result.append(source)
        return result
    return list(default)


def normalize_scraper_config(config: "ScraperConfig") -> None:
    if not config.hikarinagi_scope.strip():
        config.hikarinagi_scope = "catalog:full"
    if config.nextmoe_patch_name_source not in ("nextmoe", "steam"):
        config.nextmoe_patch_name_source = "nextmoe"
    order = _normalize_source_list(
        config.scraper_order, SCRAPER_SOURCE_ORDER
    )
    for source in SCRAPER_SOURCE_ORDER:
        if source not in order:
            order.append(source)
    config.scraper_order = order
    config.enabled_scrapers = [
        source
        for source in _normalize_source_list(
            config.enabled_scrapers, DEFAULT_ENABLED_SCRAPERS
        )
        if source in config.scraper_order
    ]
    if 'nextmoe' in config.enabled_scrapers:
        config.enabled_scrapers = ['nextmoe']


def _dataclass_kwargs(cls, data: dict | None) -> dict:
    if not isinstance(data, dict):
        return {}
    valid_fields = {item.name for item in dataclass_fields(cls)}
    return {key: value for key, value in data.items() if key in valid_fields}


def _parse_oauth_providers(value) -> dict[str, "OAuthProviderConfig"]:
    if not isinstance(value, dict):
        return {}
    result: dict[str, OAuthProviderConfig] = {}
    for key, item in value.items():
        if not isinstance(item, dict):
            continue
        kwargs = _dataclass_kwargs(OAuthProviderConfig, item)
        if "enabled" in kwargs:
            kwargs["enabled"] = _parse_bool(kwargs["enabled"], True)
        if "numeric_user_id" in kwargs:
            kwargs["numeric_user_id"] = _parse_bool(
                kwargs["numeric_user_id"], True
            )
        result[str(key).strip().lower()] = OAuthProviderConfig(**kwargs)
    return result


@dataclass
class ServerConfig:
    host: str = "0.0.0.0"
    port: int = 11451
    allowed_origins: list[str] = field(default_factory=list)
    token_expire_days: int = 30


@dataclass
class CustomRegex:
    pattern: str = ""
    platform: str = ""  # platform category name (see 分类管理)
    description: str = ""


@dataclass
class ScraperConfig:
    bangumi_token: str = ""
    vndb_token: str = ""
    hikarinagi_client_id: str = ""
    hikarinagi_client_secret: str = ""
    hikarinagi_scope: str = "catalog:full"
    nextmoe_api_key: str = ""
    nextmoe_patch_name_source: str = "nextmoe"
    scraper_order: list[str] = field(default_factory=lambda: list(SCRAPER_SOURCE_ORDER))
    enabled_scrapers: list[str] = field(
        default_factory=lambda: list(DEFAULT_ENABLED_SCRAPERS)
    )


@dataclass
class OAuthProviderConfig:
    enabled: bool | None = None
    name: str = ""
    issuer: str = ""
    client_id: str = ""
    scopes: str = ""
    authorize_path: str = ""
    token_path: str = ""
    userinfo_path: str = ""
    redirect_uri: str = ""
    prompt: str = ""
    numeric_user_id: bool | None = None


@dataclass
class OAuthConfig:
    enabled: bool = True
    issuer: str = "https://account.nextmoe.com/api/v1"
    client_id: str = "5b726fdccdb94ded61628f503e072ac5"
    scopes: str = "openid profile catalog:read"
    hikarinagi_enabled: bool = True
    hikarinagi_issuer: str = "https://id.hikarinagi.org/oidc"
    hikarinagi_client_id: str = "hkn_OhbUMMUl1xZODdiz"
    hikarinagi_scopes: str = "openid profile offline_access catalog:full user:read"
    providers: dict[str, OAuthProviderConfig] = field(default_factory=dict)


@dataclass
class Config:
    server: ServerConfig = field(default_factory=ServerConfig)
    games_path: str = "/games"
    data_path: str = "/data"
    patch_dir: str = "/steam_patch"
    steam_dir: str = ""
    proxy: str = ""
    custom_regex: list[CustomRegex] = field(default_factory=list)
    scrapers: ScraperConfig = field(default_factory=ScraperConfig)
    oauth: OAuthConfig = field(default_factory=OAuthConfig)

    @property
    def database_url(self) -> str:
        """SQLite database URL. DB file is stored in data_path."""
        db_dir = Path(self.data_path)
        db_dir.mkdir(parents=True, exist_ok=True)
        return f"sqlite+aiosqlite:///{db_dir / 'sena_repo.db'}"

    @property
    def covers_path(self) -> Path:
        p = Path(self.data_path) / "covers"
        p.mkdir(parents=True, exist_ok=True)
        return p

    @property
    def backgrounds_path(self) -> Path:
        p = Path(self.data_path) / "backgrounds"
        p.mkdir(parents=True, exist_ok=True)
        return p


def _parse_args() -> argparse.Namespace:
    parser = argparse.ArgumentParser(description="Sena Repo Server")
    parser.add_argument("--host", type=str, help="Bind host")
    parser.add_argument("--port", type=int, help="Bind port")
    parser.add_argument("--games-path", type=str, help="Path to game files")
    parser.add_argument("--data-path", type=str, help="Path to data directory")
    parser.add_argument("--config", type=str, default="config.yaml", help="Config file path")
    # parse_known_args ignores unknown args (e.g. uvicorn's "main:app")
    known, _ = parser.parse_known_args()
    return known


_cached_config: Config | None = None


def _decrypt_persisted_secret(value: str, key: str) -> str | None:
    """Decrypt a persisted credential, or None when it cannot be recovered."""
    try:
        from utils.secrets import decrypt_secret

        return decrypt_secret(value)
    except Exception:
        logger.warning(
            "Persisted %s could not be decrypted; ignoring the stored value", key
        )
        return None


def _apply_persisted_scraper_config(config: Config) -> None:
    path = Path(config.data_path) / "scraper_config.json"
    try:
        config._scraper_config_stamp = path.stat().st_mtime_ns
    except OSError:
        config._scraper_config_stamp = None
    if not path.is_file():
        return
    try:
        data = json.loads(path.read_text(encoding="utf-8"))
    except Exception:
        return

    fields = {
        "bangumi_token": ("scrapers", "SENA_BANGUMI_TOKEN"),
        "vndb_token": ("scrapers", "SENA_VNDB_TOKEN"),
        "hikarinagi_client_id": ("scrapers", "SENA_HIKARINAGI_CLIENT_ID"),
        "hikarinagi_client_secret": ("scrapers", "SENA_HIKARINAGI_CLIENT_SECRET"),
        "hikarinagi_scope": ("scrapers", "SENA_HIKARINAGI_SCOPE"),
        "nextmoe_api_key": ("scrapers", "SENA_NEXTMOE_API_KEY"),
        "proxy": ("config", "SENA_PROXY"),
    }
    for key, (target, env_name) in fields.items():
        if os.environ.get(env_name):
            continue
        value = data.get(key)
        if not isinstance(value, str) or "****" in value:
            continue
        plain = _decrypt_persisted_secret(value, key)
        if plain is None:
            continue
        if target == "scrapers":
            setattr(config.scrapers, key, plain)
        else:
            setattr(config, key, plain)
    if isinstance(data.get("scraper_order"), list):
        config.scrapers.scraper_order = data["scraper_order"]
    if isinstance(data.get("enabled_scrapers"), list):
        config.scrapers.enabled_scrapers = data["enabled_scrapers"]
    if data.get("nextmoe_patch_name_source") in ("nextmoe", "steam"):
        config.scrapers.nextmoe_patch_name_source = data["nextmoe_patch_name_source"]


def reload_persisted_scraper_config(config: Config) -> bool:
    """Re-apply scraper settings when another process (senacli) rewrote the file."""
    path = Path(config.data_path) / "scraper_config.json"
    try:
        stamp = path.stat().st_mtime_ns
    except OSError:
        return False
    if getattr(config, "_scraper_config_stamp", None) == stamp:
        return False
    _apply_persisted_scraper_config(config)
    normalize_scraper_config(config.scrapers)
    return True


def load_config(config_path: str | None = None) -> Config:
    """Load configuration from YAML file, env vars, and CLI args.

    Priority: CLI args and env vars > persisted scraper settings > YAML file > defaults

    Returns a singleton — subsequent calls return the same instance,
    so dynamic attributes (e.g. auto_scan) set via API are visible everywhere.
    """
    global _cached_config
    if _cached_config is not None:
        return _cached_config

    config = Config()
    args = _parse_args()

    # 1. Load YAML file if it exists
    yaml_path = config_path or args.config
    if os.path.isfile(yaml_path):
        with open(yaml_path, "r", encoding="utf-8") as f:
            data = yaml.safe_load(f) or {}

        if "server" in data:
            config.server = ServerConfig(
                **_dataclass_kwargs(ServerConfig, data["server"])
            )
            config.server.allowed_origins = _parse_csv_list(config.server.allowed_origins)
            config.server.token_expire_days = _parse_positive_int(
                config.server.token_expire_days, 30
            )
        if "games_path" in data:
            config.games_path = data["games_path"]
        if "data_path" in data:
            config.data_path = data["data_path"]
        if "patch_dir" in data:
            config.patch_dir = data["patch_dir"]
        if "steam_dir" in data:
            config.steam_dir = data["steam_dir"]
        if "custom_regex" in data:
            config.custom_regex = [
                CustomRegex(**_dataclass_kwargs(CustomRegex, r))
                for r in data["custom_regex"]
                if isinstance(r, dict) and r.get("pattern")
            ]
        if "scrapers" in data:
            config.scrapers = ScraperConfig(
                **_dataclass_kwargs(ScraperConfig, data["scrapers"])
            )
        if "oauth" in data:
            oauth_data = data["oauth"]
            config.oauth = OAuthConfig(
                **_dataclass_kwargs(OAuthConfig, oauth_data)
            )
            config.oauth.providers = _parse_oauth_providers(
                oauth_data.get("providers")
            )

    # 2. Env var overrides
    if os.environ.get("SENA_GAMES_PATH"):
        config.games_path = os.environ["SENA_GAMES_PATH"]
    if os.environ.get("SENA_DATA_PATH"):
        config.data_path = os.environ["SENA_DATA_PATH"]
    if os.environ.get("SENA_PATCH_DIR"):
        config.patch_dir = os.environ["SENA_PATCH_DIR"]
    if os.environ.get("SENA_HOST"):
        config.server.host = os.environ["SENA_HOST"]
    if os.environ.get("SENA_PORT"):
        config.server.port = int(os.environ["SENA_PORT"])
    if os.environ.get("SENA_ALLOWED_ORIGINS"):
        config.server.allowed_origins = _parse_csv_list(os.environ["SENA_ALLOWED_ORIGINS"])
    if os.environ.get("SENA_TOKEN_EXPIRE_DAYS"):
        config.server.token_expire_days = _parse_positive_int(
            os.environ["SENA_TOKEN_EXPIRE_DAYS"], config.server.token_expire_days
        )
    if os.environ.get("SENA_PROXY"):
        config.proxy = os.environ["SENA_PROXY"]

    # Scraper API keys (env vars — safer than config files)
    if os.environ.get("SENA_BANGUMI_TOKEN"):
        config.scrapers.bangumi_token = os.environ["SENA_BANGUMI_TOKEN"]
    if os.environ.get("SENA_VNDB_TOKEN"):
        config.scrapers.vndb_token = os.environ["SENA_VNDB_TOKEN"]
    if os.environ.get("SENA_HIKARINAGI_CLIENT_ID"):
        config.scrapers.hikarinagi_client_id = os.environ["SENA_HIKARINAGI_CLIENT_ID"]
    if os.environ.get("SENA_HIKARINAGI_CLIENT_SECRET"):
        config.scrapers.hikarinagi_client_secret = os.environ["SENA_HIKARINAGI_CLIENT_SECRET"]
    if os.environ.get("SENA_HIKARINAGI_SCOPE"):
        config.scrapers.hikarinagi_scope = os.environ["SENA_HIKARINAGI_SCOPE"]
    if os.environ.get("SENA_NEXTMOE_API_KEY"):
        config.scrapers.nextmoe_api_key = os.environ["SENA_NEXTMOE_API_KEY"]

    # NextMoe OAuth (public client, PKCE)
    if os.environ.get("SENA_OAUTH_ENABLED"):
        config.oauth.enabled = _parse_bool(os.environ["SENA_OAUTH_ENABLED"], False)
    if os.environ.get("SENA_OAUTH_ISSUER"):
        config.oauth.issuer = os.environ["SENA_OAUTH_ISSUER"].strip()
    if os.environ.get("SENA_OAUTH_CLIENT_ID"):
        config.oauth.client_id = os.environ["SENA_OAUTH_CLIENT_ID"].strip()
    if os.environ.get("SENA_OAUTH_SCOPES"):
        config.oauth.scopes = os.environ["SENA_OAUTH_SCOPES"].strip()
    if os.environ.get("SENA_OAUTH_HIKARINAGI_ENABLED"):
        config.oauth.hikarinagi_enabled = _parse_bool(
            os.environ["SENA_OAUTH_HIKARINAGI_ENABLED"], False
        )
    if os.environ.get("SENA_OAUTH_HIKARINAGI_ISSUER"):
        config.oauth.hikarinagi_issuer = os.environ[
            "SENA_OAUTH_HIKARINAGI_ISSUER"
        ].strip()
    if os.environ.get("SENA_OAUTH_HIKARINAGI_CLIENT_ID"):
        config.oauth.hikarinagi_client_id = os.environ[
            "SENA_OAUTH_HIKARINAGI_CLIENT_ID"
        ].strip()
    if os.environ.get("SENA_OAUTH_HIKARINAGI_SCOPES"):
        config.oauth.hikarinagi_scopes = os.environ[
            "SENA_OAUTH_HIKARINAGI_SCOPES"
        ].strip()

    # Per-provider overrides (oauth.providers.*) via environment.
    for provider_key in ("nextmoe", "hikarinagi"):
        prefix = f"SENA_OAUTH_{provider_key.upper()}_"
        overrides: dict = {}
        env_fields = {
            "ENABLED": ("enabled", _parse_bool),
            "NAME": ("name", str),
            "ISSUER": ("issuer", str),
            "CLIENT_ID": ("client_id", str),
            "SCOPES": ("scopes", str),
            "AUTHORIZE_PATH": ("authorize_path", str),
            "TOKEN_PATH": ("token_path", str),
            "USERINFO_PATH": ("userinfo_path", str),
            "REDIRECT_URI": ("redirect_uri", str),
            "PROMPT": ("prompt", str),
            "NUMERIC_USER_ID": ("numeric_user_id", _parse_bool),
        }
        for suffix, (field_name, converter) in env_fields.items():
            env_name = f"{prefix}{suffix}"
            if not os.environ.get(env_name):
                continue
            value = os.environ[env_name]
            overrides[field_name] = (
                converter(value, True)
                if converter is _parse_bool
                else value.strip()
            )
        if overrides:
            existing = config.oauth.providers.get(provider_key)
            kwargs = (
                {
                    field_name: getattr(existing, field_name)
                    for field_name in dataclass_fields(OAuthProviderConfig)
                    if getattr(existing, field_name) not in (None, "")
                }
                if existing is not None
                else {}
            )
            kwargs.update(overrides)
            config.oauth.providers[provider_key] = OAuthProviderConfig(
                **kwargs
            )

    # 3. CLI arg overrides
    if args.host:
        config.server.host = args.host
    if args.port:
        config.server.port = args.port
    if args.games_path:
        config.games_path = args.games_path
    if args.data_path:
        config.data_path = args.data_path

    # Cache before applying persisted config: decrypting credentials loads the
    # encryption key through load_config() and must not recurse into a rebuild.
    _cached_config = config
    _apply_persisted_scraper_config(config)
    normalize_scraper_config(config.scrapers)

    return config
