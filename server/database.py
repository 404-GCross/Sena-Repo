"""SQLAlchemy async engine and session management — with sync fallback for background tasks."""

from __future__ import annotations

import logging
import re
from contextlib import contextmanager

from sqlalchemy import create_engine as create_sync_engine
from sqlalchemy.ext.asyncio import AsyncSession, async_sessionmaker, create_async_engine
from sqlalchemy.orm import DeclarativeBase, Session

from config import Config
from utils.regex_patterns import DEFAULT_PLATFORM, LEGACY_UNCATEGORIZED

logger = logging.getLogger(__name__)

_engine = None
_session_factory: async_sessionmaker[AsyncSession] | None = None
_sync_session_factory: Session | None = None


class Base(DeclarativeBase):
    pass


def _archive_marker(pattern: str) -> tuple[str, str]:
    # Platform tags in a filename must not override the APK/IPA container.
    return ("regex", rf"(?:{pattern})(?!.*\.(?:apk|ipa)\Z)")


_IOS_TAG = r"(?<![a-z0-9])ios(?![a-z0-9])"


DEFAULT_PLATFORM_CATEGORIES: list[tuple[str, list[tuple[str, str]]]] = [
    ("PC", [_archive_marker(r"[\[\(（]PC[\]\)）]")]),
    (
        "手机模拟器",
        [
            _archive_marker(r"krkr|kirikiroid|onscripter|tyranor|手机模拟器"),
            _archive_marker(r"^KR_|[\[\(（【](?:KR|ONS|Ty|Ar)[\]\)）】]"),
        ],
    ),
    (
        "安卓直装",
        [
            ("regex", r"\.apk\Z"),
            _archive_marker(rf"^(?!.*{_IOS_TAG}).*(?:直装|安卓|(?<![a-z0-9])android(?![a-z0-9]))"),
        ],
    ),
    ("iOS", [("regex", r"\.ipa\Z"), _archive_marker(_IOS_TAG)]),
]


async def _seed_platform_categories(conn) -> None:
    """Insert the default platform categories and rules on first run."""
    for index, (name, rules) in enumerate(DEFAULT_PLATFORM_CATEGORIES):
        await conn.exec_driver_sql(
            "INSERT INTO platform_categories (name, sort_order, is_system) VALUES (?, ?, ?)",
            (name, index, name == DEFAULT_PLATFORM),
        )
        category_id = (
            await conn.exec_driver_sql(
                "SELECT id FROM platform_categories WHERE name = ?", (name,)
            )
        ).scalar()
        for rule_index, (kind, pattern) in enumerate(rules):
            await conn.exec_driver_sql(
                "INSERT INTO platform_category_rules (category_id, kind, pattern, sort_order) VALUES (?, ?, ?, ?)",
                (category_id, kind, pattern, rule_index),
            )


async def _migrate_default_platform(conn) -> None:
    existing = (
        await conn.exec_driver_sql(
            "SELECT id, name FROM platform_categories WHERE lower(name) = lower(?) "
            "ORDER BY name = ? DESC, id LIMIT 1",
            (DEFAULT_PLATFORM, DEFAULT_PLATFORM),
        )
    ).first()
    if existing is None:
        await conn.exec_driver_sql(
            "INSERT INTO platform_categories (name, sort_order, is_system) VALUES (?, 0, 1)",
            (DEFAULT_PLATFORM,),
        )
    else:
        await conn.exec_driver_sql(
            "UPDATE platform_categories SET name = ?, is_system = 1 WHERE id = ?",
            (DEFAULT_PLATFORM, existing[0]),
        )
        if existing[1] != DEFAULT_PLATFORM:
            await conn.exec_driver_sql(
                "UPDATE game_versions SET platform = ? WHERE platform = ?",
                (DEFAULT_PLATFORM, existing[1]),
            )
    # Existing PC choices stay protected; only legacy unknowns become reclassifiable.
    migrated = await conn.exec_driver_sql(
        "UPDATE game_versions SET platform = ?, platform_is_fallback = 1 "
        "WHERE platform = ? OR trim(platform) = '' OR platform IS NULL",
        (DEFAULT_PLATFORM, LEGACY_UNCATEGORIZED),
    )
    if migrated.rowcount:
        logger.info("Migrated %s legacy platform assignments to PC", migrated.rowcount)
    await conn.exec_driver_sql(
        "DELETE FROM platform_category_rules WHERE category_id IN "
        "(SELECT id FROM platform_categories WHERE name = ?)",
        (LEGACY_UNCATEGORIZED,),
    )
    await conn.exec_driver_sql(
        "DELETE FROM platform_categories WHERE name = ?", (LEGACY_UNCATEGORIZED,)
    )


def init_database(config: Config):
    """Initialize both async and sync engines."""
    global _engine, _session_factory, _sync_session_factory

    _engine = create_async_engine(
        config.database_url,
        echo=False,
        connect_args={"check_same_thread": False},
    )
    _session_factory = async_sessionmaker(
        _engine,
        class_=AsyncSession,
        expire_on_commit=False,
    )
    # Sync fallback for background tasks — avoids greenlet issues
    _sync_session_factory = Session(
        create_sync_engine(
            config.database_url.replace("+aiosqlite", ""),
            echo=False,
            connect_args={"check_same_thread": False},
        ),
    )


@contextmanager
def get_sync_session():
    """Context manager: yields a synchronous database session. Use in background threads only."""
    if _sync_session_factory is None:
        raise RuntimeError("Database not initialized.")
    s = Session(bind=_sync_session_factory.get_bind())
    try:
        yield s
        s.commit()
    except Exception:
        s.rollback()
        raise
    finally:
        s.close()


async def get_session() -> AsyncSession:
    """Dependency: yields an async database session."""
    if _session_factory is None:
        raise RuntimeError("Database not initialized. Call init_database() first.")
    async with _session_factory() as session:
        try:
            yield session
        finally:
            await session.close()


async def create_tables():
    """Create all tables if they don't exist."""
    if _engine is None:
        raise RuntimeError("Database not initialized. Call init_database() first.")
    import models  # noqa: F401

    async with _engine.begin() as conn:
        await conn.run_sync(Base.metadata.create_all)
        config_columns = {row[1] for row in await conn.exec_driver_sql('PRAGMA table_info(agent_config)')}
        if 'model_pause' not in config_columns:
            await conn.exec_driver_sql('ALTER TABLE agent_config ADD COLUMN model_pause JSON')
        agent_columns = {row[1] for row in await conn.exec_driver_sql("PRAGMA table_info(agent_jobs)")}
        for column in ("item_plan", "current_item"):
            if column not in agent_columns:
                await conn.exec_driver_sql(f"ALTER TABLE agent_jobs ADD COLUMN {column} JSON")
        game_columns = {row[1] for row in await conn.exec_driver_sql("PRAGMA table_info(games)")}
        if "merged_into_id" not in game_columns:
            await conn.exec_driver_sql("ALTER TABLE games ADD COLUMN merged_into_id INTEGER")
        await conn.exec_driver_sql("CREATE INDEX IF NOT EXISTS ix_games_merged_into_id ON games(merged_into_id)")
        if "is_nsfw" not in game_columns:
            await conn.exec_driver_sql(
                "ALTER TABLE games ADD COLUMN is_nsfw BOOLEAN NOT NULL DEFAULT 0"
            )
        if "nsfw_manual" not in game_columns:
            await conn.exec_driver_sql(
                "ALTER TABLE games ADD COLUMN nsfw_manual BOOLEAN NOT NULL DEFAULT 0"
            )
        if "nsfw_image_checked" not in game_columns:
            await conn.exec_driver_sql(
                "ALTER TABLE games ADD COLUMN nsfw_image_checked BOOLEAN NOT NULL DEFAULT 0"
            )
            # Completed checks from the previous version count as the first assessment.
            await conn.exec_driver_sql(
                "UPDATE games SET nsfw_image_checked = 1 WHERE EXISTS ("
                "SELECT 1 FROM agent_results r JOIN agent_jobs j ON j.id = r.job_id "
                "WHERE r.key = CAST(games.id AS TEXT) "
                "AND r.status IN ('nsfw_checked', 'nsfw_enabled') "
                "AND j.finished_at >= games.imported_at)"
            )
        if "hikarinagi_id" not in game_columns:
            await conn.exec_driver_sql(
                "ALTER TABLE games ADD COLUMN hikarinagi_id VARCHAR(64)"
            )
        if "nextmoe_id" not in game_columns:
            await conn.exec_driver_sql(
                "ALTER TABLE games ADD COLUMN nextmoe_id VARCHAR(32)"
            )
        if "entry_source" not in game_columns:
            await conn.exec_driver_sql(
                "ALTER TABLE games ADD COLUMN entry_source VARCHAR(32) NOT NULL DEFAULT 'library'"
            )
            await conn.exec_driver_sql(
                """
                UPDATE games
                SET entry_source = 'manual'
                WHERE folder_path LIKE '/virtual/%'
                   OR folder_path LIKE 'manual://%'
                   OR folder_path LIKE 'metadata://%'
                """
            )
        if "alias" not in game_columns:
            await conn.exec_driver_sql("ALTER TABLE games ADD COLUMN alias VARCHAR(512)")
        if "metadata_locked" not in game_columns:
            await conn.exec_driver_sql(
                "ALTER TABLE games ADD COLUMN metadata_locked BOOLEAN NOT NULL DEFAULT 0"
            )
        if "name_locked" not in game_columns:
            await conn.exec_driver_sql(
                "ALTER TABLE games ADD COLUMN name_locked BOOLEAN NOT NULL DEFAULT 0"
            )
        # One-time backfill: library rows whose display name differs from the
        # cleaned folder name were renamed or scraped, so preserve them.
        schema_version = int(
            (await conn.exec_driver_sql("PRAGMA user_version")).scalar() or 0
        )
        if schema_version < 1:
            from services.cleaner import _clean_name

            rows = (
                await conn.exec_driver_sql(
                    "SELECT id, name, folder_path FROM games "
                    "WHERE entry_source = 'library'"
                )
            ).fetchall()
            locked = 0
            for game_id, name, folder_path in rows:
                base = str(folder_path or "").replace("\\", "/").rstrip("/")
                base = base.rsplit("/", 1)[-1]
                base = re.sub(
                    r"\.(7z|zip|rar|tar|gz|bz2|xz|zst)$",
                    "",
                    base,
                    flags=re.IGNORECASE,
                )
                cleaned = _clean_name(base)
                if name and cleaned and name != cleaned:
                    await conn.exec_driver_sql(
                        "UPDATE games SET name_locked = 1 WHERE id = ?", (game_id,)
                    )
                    locked += 1
            await conn.exec_driver_sql("PRAGMA user_version = 1")
            if locked:
                logger.info("Backfilled name_locked for %s games", locked)
        columns = await conn.exec_driver_sql("PRAGMA table_info(game_versions)")
        version_columns = {row[1] for row in columns}
        if "platform_is_fallback" not in version_columns:
            await conn.exec_driver_sql(
                "ALTER TABLE game_versions ADD COLUMN platform_is_fallback BOOLEAN NOT NULL DEFAULT 0"
            )
        if "extract_password" not in version_columns:
            await conn.exec_driver_sql("ALTER TABLE game_versions ADD COLUMN extract_password VARCHAR(256)")
        if "source_type" not in version_columns:
            await conn.exec_driver_sql("ALTER TABLE game_versions ADD COLUMN source_type VARCHAR(32) NOT NULL DEFAULT 'local'")
        if "source_id" not in version_columns:
            await conn.exec_driver_sql("ALTER TABLE game_versions ADD COLUMN source_id INTEGER")
        if "source_path" not in version_columns:
            await conn.exec_driver_sql("ALTER TABLE game_versions ADD COLUMN source_path VARCHAR(1024)")
        if "source_revision" not in version_columns:
            await conn.exec_driver_sql("ALTER TABLE game_versions ADD COLUMN source_revision VARCHAR(128)")
        if "checksum_algo" not in version_columns:
            await conn.exec_driver_sql("ALTER TABLE game_versions ADD COLUMN checksum_algo VARCHAR(16)")
        if "checksum" not in version_columns:
            await conn.exec_driver_sql("ALTER TABLE game_versions ADD COLUMN checksum VARCHAR(128)")
        if "checksum_updated_at" not in version_columns:
            await conn.exec_driver_sql("ALTER TABLE game_versions ADD COLUMN checksum_updated_at DATETIME")

        columns = await conn.exec_driver_sql("PRAGMA table_info(game_tags)")
        game_tag_columns = {row[1] for row in columns}
        if "source" not in game_tag_columns:
            await conn.exec_driver_sql(
                "ALTER TABLE game_tags ADD COLUMN source VARCHAR(32) NOT NULL DEFAULT 'user'"
            )
        if "weight" not in game_tag_columns:
            await conn.exec_driver_sql(
                "ALTER TABLE game_tags ADD COLUMN weight FLOAT NOT NULL DEFAULT 0"
            )
        if "is_spoiler" not in game_tag_columns:
            await conn.exec_driver_sql(
                "ALTER TABLE game_tags ADD COLUMN is_spoiler BOOLEAN NOT NULL DEFAULT 0"
            )

        columns = await conn.exec_driver_sql("PRAGMA table_info(root_directories)")
        root_columns = {row[1] for row in columns}
        if "source_type" not in root_columns:
            await conn.exec_driver_sql("ALTER TABLE root_directories ADD COLUMN source_type VARCHAR(32) NOT NULL DEFAULT 'local'")
        if "source_id" not in root_columns:
            await conn.exec_driver_sql("ALTER TABLE root_directories ADD COLUMN source_id INTEGER")
        if "source_name" not in root_columns:
            await conn.exec_driver_sql("ALTER TABLE root_directories ADD COLUMN source_name VARCHAR(255)")
        if "source_path" not in root_columns:
            await conn.exec_driver_sql("ALTER TABLE root_directories ADD COLUMN source_path VARCHAR(1024)")
        await conn.exec_driver_sql(
            """
            UPDATE root_directories
            SET source_path = substr(path, length('openlist://') + instr(substr(path, length('openlist://') + 1), '/'))
            WHERE source_type = 'openlist'
              AND (source_path IS NULL OR source_path = '')
              AND path LIKE 'openlist://%/%'
            """
        )

        columns = await conn.exec_driver_sql("PRAGMA table_info(steam_patch_roots)")
        steam_patch_root_columns = {row[1] for row in columns}
        if "analysis_mode" not in steam_patch_root_columns:
            await conn.exec_driver_sql(
                "ALTER TABLE steam_patch_roots ADD COLUMN analysis_mode VARCHAR(32) NOT NULL DEFAULT 'auto'"
            )
            await conn.exec_driver_sql(
                "UPDATE steam_patch_roots SET analysis_mode = 'manual' WHERE source_type = 'openlist'"
            )

        columns = await conn.exec_driver_sql("PRAGMA table_info(scrape_jobs)")
        scrape_job_columns = {row[1] for row in columns}
        for field in ('partial_games', 'skipped_games'):
            if field not in scrape_job_columns:
                await conn.exec_driver_sql(f'ALTER TABLE scrape_jobs ADD COLUMN {field} INTEGER NOT NULL DEFAULT 0')
        if 'request' not in scrape_job_columns:
            await conn.exec_driver_sql('ALTER TABLE scrape_jobs ADD COLUMN request JSON')
        if "processed_games" not in scrape_job_columns:
            await conn.exec_driver_sql(
                "ALTER TABLE scrape_jobs ADD COLUMN processed_games INTEGER NOT NULL DEFAULT 0"
            )
            await conn.exec_driver_sql(
                "UPDATE scrape_jobs SET processed_games = completed_games WHERE processed_games = 0"
            )
        if "successful_games" not in scrape_job_columns:
            await conn.exec_driver_sql(
                "ALTER TABLE scrape_jobs ADD COLUMN successful_games INTEGER NOT NULL DEFAULT 0"
            )
            await conn.exec_driver_sql(
                """
                UPDATE scrape_jobs
                SET successful_games = CASE
                    WHEN status = 'COMPLETED' AND total_games > 0 AND completed_games > failed_games
                        THEN completed_games - failed_games
                    WHEN status = 'COMPLETED' AND total_games > 0
                        THEN 0
                    ELSE completed_games
                END
                WHERE successful_games = 0
                """
            )
        if "current_game_id" not in scrape_job_columns:
            await conn.exec_driver_sql("ALTER TABLE scrape_jobs ADD COLUMN current_game_id INTEGER")
        if "current_source" not in scrape_job_columns:
            await conn.exec_driver_sql("ALTER TABLE scrape_jobs ADD COLUMN current_source VARCHAR(64)")
        if "current_query" not in scrape_job_columns:
            await conn.exec_driver_sql("ALTER TABLE scrape_jobs ADD COLUMN current_query VARCHAR(512)")
        if "current_stage" not in scrape_job_columns:
            await conn.exec_driver_sql("ALTER TABLE scrape_jobs ADD COLUMN current_stage VARCHAR(64)")
        if "last_error" not in scrape_job_columns:
            await conn.exec_driver_sql("ALTER TABLE scrape_jobs ADD COLUMN last_error TEXT")
        if "heartbeat_at" not in scrape_job_columns:
            await conn.exec_driver_sql("ALTER TABLE scrape_jobs ADD COLUMN heartbeat_at DATETIME")

        # ── users.role migration (v2) ──────────────────────────────────────
        user_cols = {row[1] for row in await conn.exec_driver_sql("PRAGMA table_info(users)")}
        if "role" not in user_cols:
            await conn.exec_driver_sql(
                "ALTER TABLE users ADD COLUMN role VARCHAR(16) NOT NULL DEFAULT 'user'"
            )
            # promote existing admins
            await conn.exec_driver_sql("UPDATE users SET role = 'admin' WHERE is_admin = 1")
        # The owner role no longer exists: keep existing installations manageable.
        await conn.exec_driver_sql(
            "UPDATE users SET role = 'admin', is_admin = 1 WHERE role = 'owner'"
        )
        await conn.exec_driver_sql("DROP INDEX IF EXISTS uq_users_owner_role")
        if "oauth_provider" not in user_cols:
            await conn.exec_driver_sql(
                "ALTER TABLE users ADD COLUMN oauth_provider VARCHAR(32)"
            )
        if "oauth_subject" not in user_cols:
            await conn.exec_driver_sql(
                "ALTER TABLE users ADD COLUMN oauth_subject VARCHAR(128)"
            )
        if "oauth_name" not in user_cols:
            await conn.exec_driver_sql(
                "ALTER TABLE users ADD COLUMN oauth_name VARCHAR(128)"
            )
        if "oauth_user_id" not in user_cols:
            await conn.exec_driver_sql(
                "ALTER TABLE users ADD COLUMN oauth_user_id INTEGER"
            )
        if "password_set" not in user_cols:
            await conn.exec_driver_sql(
                "ALTER TABLE users ADD COLUMN password_set BOOLEAN NOT NULL DEFAULT 1"
            )
        await conn.exec_driver_sql(
            """
            CREATE UNIQUE INDEX IF NOT EXISTS ix_users_oauth_subject
            ON users (oauth_subject)
            WHERE oauth_subject IS NOT NULL
            """
        )
        await conn.exec_driver_sql(
            """
            CREATE UNIQUE INDEX IF NOT EXISTS ix_users_oauth_user_id
            ON users (oauth_provider, oauth_user_id)
            WHERE oauth_user_id IS NOT NULL
            """
        )

        # ── user_oauth_bindings migration ──────────────────────────────────
        await conn.exec_driver_sql(
            """
            CREATE UNIQUE INDEX IF NOT EXISTS uq_user_oauth_bindings_provider_subject
            ON user_oauth_bindings (provider, subject)
            WHERE subject IS NOT NULL
            """
        )
        await conn.exec_driver_sql(
            """
            CREATE UNIQUE INDEX IF NOT EXISTS uq_user_oauth_bindings_user_provider
            ON user_oauth_bindings (user_id, provider)
            """
        )
        await conn.exec_driver_sql(
            """
            CREATE UNIQUE INDEX IF NOT EXISTS uq_user_oauth_bindings_provider_user_id
            ON user_oauth_bindings (provider, oauth_user_id)
            WHERE oauth_user_id IS NOT NULL
            """
        )
        oauth_schema_version = int(
            (await conn.exec_driver_sql("PRAGMA user_version")).scalar() or 0
        )
        if oauth_schema_version < 2:
            await conn.exec_driver_sql(
                """
                INSERT OR IGNORE INTO user_oauth_bindings
                    (user_id, provider, subject, name, oauth_user_id, created_at, updated_at)
                SELECT id,
                       COALESCE(NULLIF(oauth_provider, ''), 'nextmoe'),
                       oauth_subject,
                       oauth_name,
                       oauth_user_id,
                       COALESCE(created_at, CURRENT_TIMESTAMP),
                       COALESCE(created_at, CURRENT_TIMESTAMP)
                FROM users
                WHERE oauth_subject IS NOT NULL OR oauth_user_id IS NOT NULL
                """
            )
            await conn.exec_driver_sql("PRAGMA user_version = 2")
        from utils.secrets import encrypt_secret, is_encrypted

        source_rows = await conn.exec_driver_sql(
            "SELECT id, password FROM file_sources WHERE password IS NOT NULL AND password != ''"
        )
        for source_id, password in source_rows:
            if not is_encrypted(password):
                await conn.exec_driver_sql(
                    "UPDATE file_sources SET password = ? WHERE id = ?",
                    (encrypt_secret(password), source_id),
                )
        await conn.exec_driver_sql(
            "CREATE INDEX IF NOT EXISTS ix_user_sessions_user_id ON user_sessions (user_id)"
        )
        await conn.exec_driver_sql(
            "CREATE UNIQUE INDEX IF NOT EXISTS ix_user_sessions_token_hash ON user_sessions (token_hash)"
        )

        # ── platform categories seed ───────────────────────────────────────
        category_count = (
            await conn.exec_driver_sql("SELECT COUNT(*) FROM platform_categories")
        ).scalar() or 0
        if category_count == 0:
            await _seed_platform_categories(conn)
        await _migrate_default_platform(conn)
        if 'merged_into_id' not in game_columns:
            from services.library_identity import reconcile_library
            roots = (await conn.exec_driver_sql('SELECT id FROM root_directories')).scalars().all()
            async with AsyncSession(bind=conn) as session:
                await reconcile_library(session, roots)
                await session.commit()
