from __future__ import annotations

from typing import Any

from models.user import User, UserOAuthBinding, UserSession
from services.backup.common import _parse_dt, media_dirs
from sqlalchemy import delete, select
from utils.operation_error import fail


async def _restore_user_bindings(
    session,
    user: User,
    entry: dict[str, Any],
    stats: dict[str, int],
    notes: list[str],
) -> None:
    raw_bindings = entry.get("oauth_bindings")
    bindings: list[dict[str, Any]] = []
    if isinstance(raw_bindings, list):
        bindings = [item for item in raw_bindings if isinstance(item, dict)]
    if not bindings:
        provider = str(entry.get("oauth_provider") or "").strip()
        subject = entry.get("oauth_subject")
        oauth_user_id = entry.get("oauth_user_id")
        if provider and (subject or oauth_user_id is not None):
            bindings = [
                {
                    "provider": provider,
                    "subject": subject,
                    "name": entry.get("oauth_name"),
                    "user_id": oauth_user_id,
                }
            ]
    for item in bindings:
        provider = str(item.get("provider") or "").strip()
        if not provider:
            continue
        subject = str(item.get("subject") or "").strip() or None
        name = str(item.get("name") or "").strip() or None
        oauth_user_id = item.get("user_id")
        try:
            oauth_user_id = int(oauth_user_id) if oauth_user_id is not None else None
        except (TypeError, ValueError):
            oauth_user_id = None
        if subject:
            taken = (
                await session.execute(
                    select(UserOAuthBinding).where(
                        UserOAuthBinding.provider == provider,
                        UserOAuthBinding.subject == subject,
                        UserOAuthBinding.user_id != user.id,
                    )
                )
            ).scalar_one_or_none()
            if taken is not None:
                notes.append(
                    f"{provider} 账号已绑定其他用户，已跳过 {user.username} 的该绑定"
                )
                stats["users_skipped"] += 1
                continue
        if oauth_user_id is not None:
            taken_id = (
                await session.execute(
                    select(UserOAuthBinding).where(
                        UserOAuthBinding.provider == provider,
                        UserOAuthBinding.oauth_user_id == oauth_user_id,
                        UserOAuthBinding.user_id != user.id,
                    )
                )
            ).scalar_one_or_none()
            if taken_id is not None:
                notes.append(
                    f"{provider} 用户 ID 已被其他账号占用，已跳过 {user.username} 的该绑定"
                )
                stats["users_skipped"] += 1
                continue
        binding = (
            await session.execute(
                select(UserOAuthBinding).where(
                    UserOAuthBinding.user_id == user.id,
                    UserOAuthBinding.provider == provider,
                )
            )
        ).scalar_one_or_none()
        if binding is None:
            binding = UserOAuthBinding(user_id=user.id, provider=provider)
            session.add(binding)
        elif binding.subject != subject or binding.oauth_user_id != oauth_user_id:
            binding.access_token = None
            binding.refresh_token = None
            binding.expires_at = None
            binding.scope = None
        binding.subject = subject
        binding.name = name
        binding.oauth_user_id = oauth_user_id
    if bindings:
        await session.flush()


async def import_accounts(
    config,
    session,
    accounts: dict[str, Any],
    *,
    available_media: dict[str, set[str]],
) -> tuple[dict[str, int], list[str]]:
    stats = {"users_new": 0, "users_updated": 0, "users_skipped": 0, "sessions_revoked": 0}
    notes: list[str] = []
    entries = accounts.get("users") or []
    if not entries:
        return stats, notes

    avatars_dir = media_dirs(config)["avatars"]
    existing = {
        user.username: user for user in (await session.execute(select(User))).scalars()
    }
    for entry in entries:
        username = str(entry.get("username") or "").strip()
        if not username:
            stats["users_skipped"] += 1
            continue
        role = str(entry.get("role") or "user")
        if role not in ("admin", "user"):
            # Older archives may still say "owner"; there is only one admin role now.
            role = "admin"
        avatar_key = entry.get("avatar")
        fields: dict[str, Any] = {
            "password_hash": entry.get("password_hash") or "",
            "salt": entry.get("salt") or "",
            "role": role,
            "is_admin": role == "admin",
            "status": str(entry.get("status") or "active"),
        }
        if avatar_key and avatar_key in available_media["avatars"]:
            fields["avatar_path"] = str(avatars_dir / avatar_key)
        for key in ("oauth_provider", "oauth_subject", "oauth_name", "oauth_user_id"):
            fields[key] = entry.get(key)
        if "password_set" in entry:
            fields["password_set"] = bool(entry.get("password_set"))

        user = existing.get(username)
        if user is None:
            user = User(username=username, **fields)
            created_at = _parse_dt(entry.get("created_at"))
            if created_at is not None:
                user.created_at = created_at
            session.add(user)
            await session.flush()
            await _restore_user_bindings(session, user, entry, stats, notes)
            existing[username] = user
            stats["users_new"] += 1
            continue

        password_changed = user.password_hash != fields["password_hash"]
        for field_name, value in fields.items():
            setattr(user, field_name, value)
        await _restore_user_bindings(session, user, entry, stats, notes)
        stats["users_updated"] += 1
        if password_changed:
            revoked = await session.execute(
                delete(UserSession).where(UserSession.user_id == user.id)
            )
            stats["sessions_revoked"] += int(revoked.rowcount or 0)

    return stats, notes


async def _ensure_admin(session) -> None:
    """Refuse to finish a restore that would leave no usable administrator."""
    admins = list(
        (await session.execute(select(User).where(User.role == "admin"))).scalars()
    )
    if not admins:
        fail("恢复后没有任何管理员账号，已取消本次恢复", 4)
    bound_user_ids = set(
        (
            await session.execute(
                select(UserOAuthBinding.user_id).where(
                    UserOAuthBinding.subject.isnot(None)
                )
            )
        ).scalars()
    )
    usable = any(
        admin.status == "active"
        and (
            (admin.password_hash or "").strip()
            or admin.oauth_subject
            or admin.id in bound_user_ids
        )
        for admin in admins
    )
    if not usable:
        fail(
            "恢复后没有可用的管理员账号（需要启用状态，并设置密码或绑定第三方账号），"
            "已取消本次恢复",
            4,
        )
