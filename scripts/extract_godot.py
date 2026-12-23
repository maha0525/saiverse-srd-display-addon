"""Extract downloaded Godot 4.8 archive into addon_data/saiverse-srd-display-addon/godot/.

Executed by SAIVerse's addon installer as a ``python_script`` setup step right
after ``download_file`` fetches and SHA256-verifies ``Godot_v4.8-stable_win64.exe.zip``
from the official Godot GitHub Release.
"""
from __future__ import annotations

import os
import sys
import tempfile
import zipfile
from pathlib import Path, PurePosixPath

ADDON_NAME = "saiverse-srd-display-addon"
ZIP_NAME = "Godot_v4.8-stable_win64.exe.zip"
TARGET_EXE = "Godot_v4.8-stable_win64.exe"
ALLOWED_SUFFIXES = (".exe", ".dll", ".pck")


def _resolve_addon_data_dir() -> Path:
    repo_root = Path(__file__).resolve().parents[3]
    if str(repo_root) not in sys.path:
        sys.path.insert(0, str(repo_root))
    try:
        from saiverse.addon_paths import get_addon_data_dir

        return get_addon_data_dir(ADDON_NAME)
    except Exception:
        home_env = os.environ.get("SAIVERSE_HOME", "").strip()
        base = Path(home_env) if home_env else (Path.home() / ".saiverse")
        path = base / "user_data" / "addon_data" / ADDON_NAME
        path.mkdir(parents=True, exist_ok=True)
        return path


def main() -> int:
    if hasattr(sys.stdout, "reconfigure"):
        sys.stdout.reconfigure(encoding="utf-8", errors="replace")

    godot_dir = _resolve_addon_data_dir() / "godot"
    godot_dir.mkdir(parents=True, exist_ok=True)
    zip_path = godot_dir / ZIP_NAME
    exe_path = godot_dir / TARGET_EXE

    if not zip_path.is_file():
        if exe_path.is_file() and exe_path.stat().st_size > 0:
            print(f"Godot 4.8 は配置済みです: {exe_path}", flush=True)
            return 0
        raise FileNotFoundError(f"Godot 4.8 アーカイブが見つかりません: {zip_path}")

    print(f"Godot 4.8 を展開中: {zip_path} -> {godot_dir}", flush=True)
    extracted = []
    godot_dir_resolved = godot_dir.resolve()
    with zipfile.ZipFile(zip_path, "r") as zf:
        for info in zf.infolist():
            if info.is_dir():
                continue
            member_name = PurePosixPath(info.filename.replace("\\", "/")).name
            if not member_name or member_name in (".", ".."):
                continue
            if not member_name.lower().endswith(ALLOWED_SUFFIXES):
                continue
            dest = (godot_dir / member_name).resolve()
            if dest.parent != godot_dir_resolved:
                raise RuntimeError(f"Unsafe zip member path: {info.filename}")
            # Write to sibling temp file first so interrupted extraction never leaves a truncated .exe
            fd, tmp_name = tempfile.mkstemp(prefix=".extract-", dir=str(godot_dir))
            tmp_path = Path(tmp_name)
            try:
                with os.fdopen(fd, "wb") as dst, zf.open(info, "r") as src:
                    while True:
                        chunk = src.read(1 << 20)
                        if not chunk:
                            break
                        dst.write(chunk)
                tmp_path.replace(dest)
            except BaseException:
                try:
                    tmp_path.unlink(missing_ok=True)
                except OSError:
                    pass
                raise
            extracted.append(member_name)

    if not exe_path.is_file() or exe_path.stat().st_size <= 0:
        raise RuntimeError(
            f"展開後に {TARGET_EXE} が見つかりませんでした (extracted={extracted})"
        )

    try:
        zip_path.unlink()
    except OSError:
        pass

    print(f"Godot 4.8 の配置が完了しました: {exe_path}", flush=True)
    return 0


if __name__ == "__main__":
    sys.exit(main())
