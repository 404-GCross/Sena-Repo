import os
from pathlib import Path

SERVER_DIR = Path(__file__).resolve().parents[1]
DEFAULT_ENV_FILE = Path("/etc/sena-repo/sena-repo.env")


def in_docker() -> bool:
    if Path("/.dockerenv").exists():
        return True
    try:
        cgroup = Path("/proc/1/cgroup").read_text(encoding="utf-8", errors="ignore")
    except OSError:
        return False
    return any(token in cgroup for token in ("docker", "containerd", "kubepods"))


def install_root() -> Path:
    configured = os.environ.get("SENA_INSTALL_ROOT", "").strip()
    if configured:
        return Path(configured)
    parent = SERVER_DIR.parent
    if (parent / "install.sh").is_file():
        return parent
    return Path("/opt/sena-repo")


def read_version_metadata() -> dict[str, str]:
    path = install_root() / ".version"
    if not path.is_file():
        return {}
    result: dict[str, str] = {}
    for line in path.read_text(encoding="utf-8", errors="ignore").splitlines():
        if "=" not in line:
            continue
        key, value = line.split("=", 1)
        result[key.strip()] = value.strip()
    return result


DEFAULT_GH_MIRROR = "https://gh-proxy.com/"


def gh_mirror_base() -> str:
    """Configured GitHub mirror prefix; an explicitly empty value disables it."""
    if "SENA_GH_MIRROR" in os.environ:
        return os.environ.get("SENA_GH_MIRROR", "").strip()
    return DEFAULT_GH_MIRROR


def mirror_candidates(repo_url: str) -> list[str]:
    """Alternate git URLs to try when the configured one is unreachable."""
    base = gh_mirror_base().rstrip("/")
    if not base:
        return []
    if repo_url.startswith(f"{base}/"):
        direct = repo_url[len(base) + 1 :]
        return [direct] if direct else []
    if "github.com" in repo_url:
        return [f"{base}/{repo_url}"]
    return []
