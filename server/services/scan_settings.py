import json
import logging
from pathlib import Path

from services.scanner import normalize_game_depth, structure_from_depth

logger = logging.getLogger(__name__)


def _scan_settings_path(config) -> Path:
    return Path(config.data_path) / "scan_settings.json"


def load_scan_settings(config):
    """Load persisted scan settings from JSON file."""
    path = _scan_settings_path(config)
    if path.is_file():
        try:
            data = json.loads(path.read_text(encoding="utf-8"))
            config._auto_scan = data.get("auto_scan", False)
            config._scan_interval = max(1, int(data.get("scan_interval", 24)))
            structure = data.get("scan_structure", "company_game")
            depth = normalize_game_depth(structure, data.get("scan_depth"))
            config._scan_depth = depth
            config._scan_structure = structure_from_depth(depth)
            config._last_auto_scan = float(data.get("last_auto_scan", 0) or 0)
        except (OSError, ValueError, TypeError, AttributeError) as exc:
            logger.warning("Ignoring invalid scan settings: %s", type(exc).__name__)


def save_scan_settings(config):
    """Persist scan settings to JSON file."""
    path = _scan_settings_path(config)
    path.parent.mkdir(parents=True, exist_ok=True)
    path.write_text(json.dumps({
        "auto_scan": getattr(config, "_auto_scan", False),
        "scan_interval": getattr(config, "_scan_interval", 24),
        "scan_structure": structure_from_depth(getattr(config, "_scan_depth", 2)),
        "scan_depth": getattr(config, "_scan_depth", 2),
        "last_auto_scan": getattr(config, "_last_auto_scan", 0),
    }, ensure_ascii=False, indent=2), encoding="utf-8")


def mark_auto_scan(config, timestamp: float):
    config._last_auto_scan = timestamp
    save_scan_settings(config)
