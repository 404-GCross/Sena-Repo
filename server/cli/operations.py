"""Local maintenance commands for senacli."""

from __future__ import annotations

import os
import re
import stat
import subprocess
import tempfile
import time
from datetime import datetime
from pathlib import Path

import database as db
from cli.common import (
    audit,
    choose,
    confirm,
    confirm_phrase,
    echo,
    fail,
    installer_path,
    is_interactive,
    prepare_app,
    print_kv,
    print_table,
    remote_refs_via_git,
    remote_refs_via_http,
    run_command,
    short_sha,
    uninstaller_path,
)
from services.host_install import in_docker, install_root, mirror_candidates, read_version_metadata
from services.versions import installed_version, source_version
from config import Config
from models.file_source import FileSource
from models.game import Game, GameVersion
from models.root_directory import RootDirectory
from models.scrape_job import JobStatus, ScrapeJob
from models.tag import Tag
from models.user import User
from services.importer import clear_scanned_games, import_from_root, verified_snapshots
from services.scraper.orchestrator import _build_scrapers, run_batch_scrape, select_scrapers
from sqlalchemy import func, select, update
from sqlalchemy.ext.asyncio import AsyncSession
from utils.process_lock import process_lock, scan_lock_path

DEFAULT_REPO_URL = "https://github.com/404-GCross/Sena-Repo.git"
CHANNELS = ("dev", "beta", "release")
CHANNEL_ALIASES = {"stable": "release"}
SCRAPE_MODES = ("none", "missing", "overwrite", "metadata", "images")


def normalize_channel(value: str) -> str:
    text = (value or "").strip().lower()
    text = CHANNEL_ALIASES.get(text, text)
    return text if text in CHANNELS else ""


def channel_from_ref(ref: str) -> str:
    text = (ref or "").strip()
    if text in ("main", "master"):
        return "dev"
    if text.startswith("v") and "-" in text:
        return "beta"
    if text.startswith("v"):
        return "release"
    return ""


def _version_sort_key(tag: str) -> tuple:
    return tuple(int(part) if i % 2 else part for i, part in enumerate(re.split(r"([0-9]+)", tag)))


def _status_value(value) -> str:
    return value.value if hasattr(value, "value") else str(value or "")


def _format_dt(value: datetime | None) -> str:
    return value.strftime("%Y-%m-%d %H:%M:%S") if value else "-"


def _systemd_value(name: str, prop: str) -> str:
    try:
        proc = subprocess.run(
            ["systemctl", "show", name, f"--property={prop}", "--value"],
            check=False,
            stdout=subprocess.PIPE,
            stderr=subprocess.DEVNULL,
            text=True,
        )
    except OSError:
        return ""
    if proc.returncode != 0:
        return ""
    return proc.stdout.strip()


def _systemd_is_active(name: str) -> str:
    try:
        proc = subprocess.run(
            ["systemctl", "is-active", name],
            check=False,
            stdout=subprocess.PIPE,
            stderr=subprocess.DEVNULL,
            text=True,
        )
    except OSError:
        return "unknown"
    return proc.stdout.strip() or "unknown"


def _detect_server_pid() -> int | None:
    if in_docker():
        return 1 if Path("/proc/1").exists() else None
    pid_text = _systemd_value("sena-repo.service", "MainPID")
    if pid_text.isdigit() and int(pid_text) > 0:
        return int(pid_text)
    try:
        proc = subprocess.run(
            ["pgrep", "-fo", "uvicorn.*main:app|python.*main:app"],
            check=False,
            stdout=subprocess.PIPE,
            stderr=subprocess.DEVNULL,
            text=True,
        )
    except OSError:
        return None
    value = proc.stdout.strip()
    return int(value) if proc.returncode == 0 and value.isdigit() else None


def _process_stats(pid: int | None) -> tuple[str, str, str]:
    if not pid:
        return "-", "-", "-"
    try:
        proc = subprocess.run(
            ["ps", "-p", str(pid), "-o", "%cpu=,rss=,etime="],
            check=False,
            stdout=subprocess.PIPE,
            stderr=subprocess.DEVNULL,
            text=True,
        )
        parts = proc.stdout.split()
        if proc.returncode == 0 and len(parts) >= 3:
            cpu = f"{float(parts[0]):.1f}%"
            rss = f"{int(parts[1]) / 1024:.1f} MB"
            return cpu, rss, parts[2]
    except (OSError, ValueError):
        pass

    status_path = Path(f"/proc/{pid}/status")
    if status_path.is_file():
        for line in status_path.read_text(encoding="utf-8", errors="ignore").splitlines():
            if line.startswith("VmRSS:"):
                parts = line.split()
                if len(parts) >= 2 and parts[1].isdigit():
                    return "-", f"{int(parts[1]) / 1024:.1f} MB", "-"
    return "-", "-", "-"


def _parse_sources(value: str | None) -> list[str] | None:
    if not value:
        return None
    sources = [item.strip() for item in value.split(",") if item.strip()]
    return sources or None


def _resolve_scrape_mode(requested: str | None) -> str:
    if requested:
        return requested
    if not is_interactive():
        return "none"
    return choose(
        "扫描完成后是否刮削？",
        [
            ("none", "只扫描，不刮削"),
            ("missing", "只刮削缺失封面的游戏"),
            ("overwrite", "覆盖刮削全部游戏"),
            ("metadata", "只补文本元数据"),
            ("images", "只刷新图片"),
        ],
        default="none",
    )


async def _active_scrape_job(session: AsyncSession) -> ScrapeJob | None:
    result = await session.execute(
        select(ScrapeJob)
        .where(ScrapeJob.status.in_([JobStatus.PENDING, JobStatus.RUNNING, JobStatus.STOPPING]))
        .order_by(ScrapeJob.created_at.desc())
    )
    return result.scalars().first()


async def _run_scan(
    config: Config,
    *,
    root_ids: list[int] | None,
    scrape_mode: str,
    sources: list[str] | None,
    update_last: bool,
    clear_existing: bool = False,
) -> int:
    from services.scan_settings import load_scan_settings, mark_auto_scan

    load_scan_settings(config)
    if scrape_mode != 'none':
        try:
            select_scrapers(_build_scrapers(config), sources)
        except ValueError as exc:
            fail(str(exc), 2)
    lock_path = scan_lock_path(config.data_path)
    with process_lock(lock_path, blocking=False) as locked:
        if not locked:
            fail("已有扫描任务正在运行，请稍后再试", 5)

        async with db._session_factory() as session:
            query = select(RootDirectory).order_by(RootDirectory.id)
            if root_ids is not None:
                query = query.where(RootDirectory.id.in_(root_ids))
            result = await session.execute(query)
            roots = list(result.scalars().all())
            if root_ids is not None and set(root_ids) != {root.id for root in roots}:
                fail('指定的根目录不存在，已停止扫描', 2)
            if not roots:
                echo("没有可扫描的根目录")
                return 0

            rows = []
            total_games = 0
            failed = False
            snapshots = (
                await verified_snapshots(roots, config, session)
                if clear_existing
                else {}
            )
            for root_id, root_type, label in [
                (r.id, r.source_type or "local", r.source_path or r.path) for r in roots
            ]:
                echo(f"扫描目录 #{root_id}: {label}")
                try:
                    if clear_existing:
                        await clear_scanned_games(session, [root_id])
                    stats = await import_from_root(root_id, config, session, scan_override=snapshots.get(root_id), preserve_unseen=clear_existing)
                    total_games += int(stats.get("total_games") or 0)
                    rows.append(
                        [
                            root_id,
                            root_type,
                            int(stats.get("new_versions") or 0),
                            int(stats.get("total_games") or 0),
                            int(stats.get("orphaned") or 0),
                        ]
                    )
                except Exception as exc:
                    await session.rollback()
                    failed = True
                    rows.append([root_id, root_type, "ERROR", "-", "-"])
                    echo(f"目录 #{root_id} 扫描失败: {exc}", err=True)

            print_table(["Root", "Type", "NewVersions", "Games", "Orphaned"], rows)
            echo(f"扫描完成，共处理 {len(roots)} 个目录，当前有效游戏 {total_games} 个")

            if update_last:
                try:
                    mark_auto_scan(config, time.time())
                except Exception as exc:
                    echo(f"记录自动扫描时间失败: {exc}", err=True)

            if failed:
                return 1
            if scrape_mode == "none":
                return 0

            await session.execute(update(ScrapeJob).where(False).values(updated_at=datetime.utcnow()))
            active_job = await _active_scrape_job(session)
            if active_job is not None:
                fail(f"已有刮削任务正在运行: #{active_job.id}", 5)

            now = datetime.utcnow()
            job = ScrapeJob(
                status=JobStatus.PENDING,
                current_stage="queued",
                heartbeat_at=now,
                updated_at=now,
            )
            session.add(job)
            await session.commit()
            await session.refresh(job)
            echo(f"开始批量刮削: job #{job.id}, mode={scrape_mode}")
            stats = await run_batch_scrape(
                config,
                None,
                session,
                job,
                sources=sources,
                mode=scrape_mode,
                root_ids=[root.id for root in roots],
            )
            if stats.get('status') == 'cancelled':
                echo('刮削任务已停止，已提交的结果保留')
                return 0
            echo(
                "刮削完成: "
                f"total={stats.get('total', 0)}, "
                f"successful={stats.get('successful', 0)}, "
                f"partial={stats.get('partial', 0)}, skipped={stats.get('skipped', 0)}, "
                f"failed={stats.get('failed', 0)}"
            )
            if stats.get('status') == 'failed':
                return 1
    return 0


def _reported_version(metadata: dict[str, str]) -> str:
    """Use the runtime build version, falling back to installed source metadata."""
    return installed_version(metadata)


async def cmd_status(args) -> int:
    config = await prepare_app()
    metadata = read_version_metadata()
    pid = _detect_server_pid()
    cpu, memory, uptime = _process_stats(pid)
    with process_lock(scan_lock_path(config.data_path), blocking=False) as scan_idle:
        scan_state = "idle" if scan_idle else "running"

    async with db._session_factory() as session:
        counts = {}
        for key, model in (
            ("games", Game),
            ("versions", GameVersion),
            ("tags", Tag),
            ("roots", RootDirectory),
            ("file_sources", FileSource),
            ("users", User),
        ):
            counts[key] = int(
                (await session.execute(select(func.count()).select_from(model))).scalar_one()
                or 0
            )

        latest_job = (
            await session.execute(select(ScrapeJob).order_by(ScrapeJob.id.desc()).limit(1))
        ).scalar_one_or_none()
        active_job = await _active_scrape_job(session)
        roots = list(
            (
                await session.execute(select(RootDirectory).order_by(RootDirectory.id))
            ).scalars().all()
        )

    service_state = "docker" if in_docker() else _systemd_is_active("sena-repo.service")
    print_kv(
        [
            ("Install root", install_root()),
            ("Data path", config.data_path),
            ("Games path", config.games_path),
            ("Patch dir", config.patch_dir),
            ("Bind", f"{config.server.host}:{config.server.port}"),
            ("Deployment", "docker" if in_docker() else "bare-metal/source"),
            ("Service", service_state),
            ("Server PID", pid or "-"),
            ("CPU", cpu),
            ("Memory", memory),
            ("Uptime", uptime),
            ("Version", _reported_version(metadata)),
            ("Update channel", metadata.get("SOURCE_CHANNEL", "-")),
            ("Source ref", metadata.get("SOURCE_REF", "-")),
            ("Source SHA", short_sha(metadata.get("SOURCE_SHA", ""))),
            ("Scan state", scan_state),
            ("Games", counts["games"]),
            ("Versions", counts["versions"]),
            ("Tags", counts["tags"]),
            ("Roots", counts["roots"]),
            ("File sources", counts["file_sources"]),
            ("Users", counts["users"]),
        ]
    )
    if latest_job is not None:
        echo()
        print_kv(
            [
                ("Latest scrape job", f"#{latest_job.id} {_status_value(latest_job.status)}"),
                ("Progress", f"{latest_job.processed_games or latest_job.completed_games or 0}/{latest_job.total_games or 0}"),
                ("Successful", latest_job.successful_games or 0),
                ("Failed", latest_job.failed_games or 0),
                ("Current game", latest_job.current_game or "-"),
                ("Stage", latest_job.current_stage or "-"),
                ("Updated", _format_dt(latest_job.updated_at)),
            ]
        )
    if active_job is not None:
        echo(f"当前有刮削任务正在运行: #{active_job.id}")
    if args.roots and roots:
        echo()
        print_table(
            ["ID", "Type", "Source", "Path", "BatchScrape"],
            [
                [
                    root.id,
                    root.source_type or "local",
                    root.source_name or "-",
                    root.source_path or root.path,
                    "yes" if root.enable_batch_scrape else "no",
                ]
                for root in roots
            ],
        )
    return 0


async def cmd_scan(args) -> int:
    config = await prepare_app()
    scrape_mode = _resolve_scrape_mode(args.scrape)
    audit("cli.scan", root_ids=args.root_id or [], scrape=scrape_mode)
    return await _run_scan(
        config,
        root_ids=args.root_id,
        scrape_mode=scrape_mode,
        sources=_parse_sources(args.sources),
        update_last=True,
    )


async def cmd_clear(args) -> int:
    config = await prepare_app()
    if not args.force:
        if not confirm("确认清空所有游戏条目并重新扫描？"):
            echo("已取消")
            return 130
        if not confirm_phrase(
            "验证所有来源后重建可重建条目；手动或锁定条目和配置会保留。",
            "CLEAR",
        ):
            echo("已取消")
            return 130

    audit('cli.clear')
    scrape_mode = _resolve_scrape_mode(args.scrape)
    return await _run_scan(
        config,
        root_ids=None,
        scrape_mode=scrape_mode,
        sources=_parse_sources(args.sources),
        update_last=True,
        clear_existing=True,
    )


def resolve_remote_source(repo_url: str, channel: str, ref: str) -> tuple[str, str, str]:
    tags_only = channel in ("beta", "release")
    names = [f"refs/tags/{ref}^{{}}", f"refs/tags/{ref}", f"refs/heads/{ref}"]
    if ref == "HEAD" or ref.startswith("refs/"):
        names = [f"{ref}^{{}}", ref]
    patterns = ["refs/tags/v*"] if tags_only else names
    sources = [repo_url, *mirror_candidates(repo_url)]
    echo(f"正在检查远程版本（{channel or ref}）…", err=True)
    for http in (False, True):
        if http:
            echo("Git 查询失败，正在通过 HTTP 检查版本…", err=True)
        for i, url in enumerate(sources):
            if i:
                echo("当前源不可用，正在尝试备用源…", err=True)
            refs = remote_refs_via_http(url) if http else remote_refs_via_git(url, patterns)
            if refs is None:
                continue
            if tags_only:
                tags = (key.removeprefix("refs/tags/") for key in refs
                        if key.startswith("refs/tags/v") and not key.endswith("^{}"))
                ref = max((tag for tag in tags if channel == "beta" or "-" not in tag),
                          key=_version_sort_key, default="")
                if not ref or (channel == "beta" and "-" not in ref):
                    fail(f"当前通道 {channel} 没有可用版本；可用 --channel 切换通道或 --ref 指定版本", 2)
                names = [f"refs/tags/{ref}^{{}}", f"refs/tags/{ref}"]
            for name in names:
                if name in refs:
                    return ref, refs[name], url
            fail(f"远程不存在指定的分支或标签：{ref}", 2)
    fail("无法连接更新源；请检查网络后重试 senacli update --check，或用 --repo-url 指定来源", 2)


def docker_channel_tag() -> str:
    """Moving Docker tag that matches the running server version."""
    channel = normalize_channel(read_version_metadata().get("SOURCE_CHANNEL", ""))
    if channel == "dev":
        return "dev"
    if channel == "beta":
        return "beta"
    if channel == "release":
        return "latest"
    version = os.environ.get("SENA_VERSION", "").strip()
    if not version:
        ref = read_version_metadata().get("SOURCE_REF", "").strip()
        if ref in ("main", "master"):
            version = "dev"
        elif ref.startswith("v"):
            version = ref[1:]
    if version.startswith("dev"):
        return "dev"
    if "-" in version:
        return "beta"
    return "latest"


def _persist_update_channel(channel: str, *, expected_sha: str) -> None:
    path = install_root().resolve() / ".version"
    temporary: Path | None = None
    try:
        before = path.lstat()
        if not stat.S_ISREG(before.st_mode):
            fail("版本元数据不是普通文件，无法保存更新通道", 2)
        with path.open("r", encoding="utf-8", newline="") as handle:
            content = handle.read()
        metadata = dict(tuple(part.strip() for part in line.split("=", 1)) for line in content.splitlines() if "=" in line)
        if metadata.get("SOURCE_SHA", "").strip() != expected_sha:
            fail("安装版本已变化，请重新运行更新命令", 2)
        newline = "\r\n" if "\r\n" in content else "\n"
        lines = []
        replaced = False
        for line in content.splitlines(keepends=True):
            if line.split("=", 1)[0].strip() == "SOURCE_CHANNEL":
                if not replaced:
                    lines.append(f"SOURCE_CHANNEL={channel}{newline}")
                    replaced = True
            else:
                lines.append(line)
        if not replaced:
            if lines and not lines[-1].endswith(("\n", "\r")):
                lines[-1] += newline
            lines.append(f"SOURCE_CHANNEL={channel}{newline}")
        fd, name = tempfile.mkstemp(prefix=".version.channel-", dir=path.parent)
        temporary = Path(name)
        with os.fdopen(fd, "w", encoding="utf-8", newline="") as handle:
            os.fchmod(handle.fileno(), stat.S_IMODE(before.st_mode))
            handle.write("".join(lines))
            handle.flush()
            os.fsync(handle.fileno())
        after = path.lstat()
        if (before.st_dev, before.st_ino, before.st_mtime_ns, before.st_size) != (
            after.st_dev, after.st_ino, after.st_mtime_ns, after.st_size
        ):
            fail("版本元数据已变化，请重新运行更新命令", 2)
        os.replace(temporary, path)
        temporary = None
    except (OSError, UnicodeError):
        fail("无法保存更新通道，请检查安装目录权限后重试", 2)
    finally:
        if temporary is not None and temporary.parent == path.parent and temporary.name.startswith(".version.channel-"):
            temporary.unlink(missing_ok=True)


def cmd_update(args) -> int:
    if in_docker():
        tag = docker_channel_tag()
        echo("Docker 部署不能在容器内自更新。请在宿主机执行：")
        echo("")
        echo("  # docker compose 部署")
        echo("  docker compose pull && docker compose up -d")
        echo("")
        echo("  # docker run 部署（挂载路径按实际情况替换）")
        echo(f"  docker pull 404gcross/sena-repo:{tag}")
        echo("  docker stop sena-repo && docker rm sena-repo")
        echo("  docker run -d --name sena-repo --restart unless-stopped \\")
        echo("    -p 11451:11451 \\")
        echo("    -v /path/to/games:/games \\")
        echo("    -v /path/to/data:/data \\")
        echo("    -v /path/to/steam_patches:/steam_patch \\")
        echo(f"    404gcross/sena-repo:{tag}")
        echo("")
        echo("标签：latest 正式版 / beta 测试版 / dev 开发版")
        return 2

    metadata = read_version_metadata()
    repo_url = args.repo_url or metadata.get("SOURCE_URL") or DEFAULT_REPO_URL
    stored_ref = metadata.get("SOURCE_REF", "").strip()
    stored_channel = (
        normalize_channel(metadata.get("SOURCE_CHANNEL", ""))
        or channel_from_ref(stored_ref)
    )

    channel = "" if args.ref else normalize_channel(args.channel) or stored_channel
    repo_ref = args.ref or ("main" if channel else stored_ref or "main")
    current_sha = metadata.get("SOURCE_SHA", "")
    repo_ref, remote_sha, active_url = resolve_remote_source(repo_url, channel, repo_ref)
    if active_url != repo_url:
        echo("已通过备用源找到目标版本")
    current_version = _reported_version(metadata)
    target_version = source_version(repo_ref, remote_sha)
    echo(f"当前版本: {current_version}")
    echo(f"目标版本: {target_version}")
    echo(f"更新通道: {channel or channel_from_ref(repo_ref) or '指定来源'} / {repo_ref}")
    echo(f"当前提交: {short_sha(current_sha) or '未知'}")
    echo(f"目标提交: {short_sha(remote_sha)}")

    if getattr(args, "check", False):
        if current_sha and current_sha == remote_sha:
            echo("已经是最新版本")
            return 0
        echo(f"有新构建可用: {current_version} -> {target_version}")
        return 1

    if current_sha == remote_sha and not args.force:
        if args.channel and not args.ref and channel and metadata.get("SOURCE_CHANNEL", "") != channel:
            if not args.yes and not confirm(f"当前版本已是最新，确认将后续更新通道切换为 {channel}？"):
                echo("已取消")
                return 130
            _persist_update_channel(channel, expected_sha=current_sha)
            echo(f"已经是最新版本，后续更新通道已保存为 {channel}")
        else:
            echo("已经是最新版本")
        from cli.update_access import install_access
        from config import load_config
        install_access(Path(load_config().data_path), interactive=not args.yes)
        return 0
    if not args.yes and not confirm(f"确认更新到 {target_version}，提交 {short_sha(remote_sha)}？"):
        echo("已取消")
        return 130
    env = {
        "SENA_REPO_URL": active_url,
        "SENA_REPO_REF": repo_ref,
        "SENA_EXPECTED_SHA": remote_sha,
        "SENA_REBUILD_VENV": "1" if args.force else "0",
        "SENA_CHANNEL": channel,
        "SENA_UPDATE_NONINTERACTIVE": "1" if args.yes else "0",
    }
    return run_command(["bash", str(installer_path()), "--update"], env=env)


def cmd_uninstall(args) -> int:
    if in_docker():
        echo("Docker 部署不能在容器内卸载宿主机服务。")
        echo("请在宿主机停止并删除容器；如需清数据，再删除挂载的数据目录。")
        return 2
    command = ["bash", str(uninstaller_path())]
    if args.purge_data:
        command.append("--purge-data")
    elif args.keep_data:
        command.append("--keep-data")
    return run_command(command)
