"""Scan steam_patches directory and generate/update patches.json template.

Usage:
  python scan_patches.py                           # scan, generate template
  python scan_patches.py --dir /path/to/patches    # custom dir
  python scan_patches.py --add 123456 v2.zip "汉化补丁" "data" "汉化 v2" "translation"
                                                        # add one entry
"""

from __future__ import annotations

import argparse
from copy import deepcopy
from pathlib import Path

from services.patch_discovery import scan_patches_dir
from services.patch_index import load_existing, merge, publish_scan_index


def main():
    parser = argparse.ArgumentParser(description="Manage patches.json")
    parser.add_argument("--dir", type=str, help="Patch directory path")
    parser.add_argument("--add", nargs=6, metavar=("APP_ID", "FILE", "PATCH_DIR", "TARGET_DIR", "LABEL", "TYPE"),
                        help="Add a single entry (type: translation/voice/story/extra/misc)")
    args = parser.parse_args()

    base_dir = Path(args.dir) if args.dir else Path(__file__).parent / "steam_patches"

    if args.add:
        app_id, file_path, patch_dir, target_dir, label, ptype = args.add
        json_path = base_dir / "patches.json"
        existing = load_existing(json_path)
        patches = list(existing["patches"]) if existing else []
        patches.append({
            "app_id": int(app_id),
            "file": file_path,
            "patch_dir": patch_dir,
            "target_dir": target_dir,
            "label": label,
            "type": ptype,
            "manifest_status": "confirmed",
        })
        publish_scan_index(json_path, {"patches": patches}, expected=existing)
        print(f"已添加: {file_path}")
        return

    # Scan mode
    json_path = base_dir / "patches.json"
    existing = load_existing(json_path)
    scanned = scan_patches_dir(base_dir)

    if not scanned:
        print(f"未在 {base_dir} 找到任何压缩包")
        return

    patches = merge(deepcopy(existing["patches"]) if existing else [], scanned)

    # Show summary
    print(f"扫描 {base_dir}")
    print(f"找到 {len(scanned)} 个补丁文件\n")
    for p in patches:
        configured = p.get("manifest_status") == "confirmed"
        status = "✓" if configured else "○"
        app_id = p.get("app_id")
        print(f"  [{status}] AppID={app_id}  {p['file']}")
        if configured or p.get("patch_dir") or p.get("target_dir"):
            print(f"       patch={p.get('patch_dir', '')} -> target={p.get('target_dir', '')}")
        if p.get("label"):
            print(f"       label={p['label']}")

    publish_scan_index(json_path, {"patches": patches}, expected=existing)

    todo = sum(1 for p in patches if p.get("manifest_status") != "confirmed")
    if todo:
        print(f"\n⚠ {todo} 个补丁尚未确认注入规则，请编辑 {json_path} 或在客户端保存规则")
    else:
        print(f"\n✓ 全部配置完成，共 {len(patches)} 个补丁")


if __name__ == "__main__":
    main()
