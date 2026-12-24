"""Shared process lifecycle and hardware status runtime for ELF-MN1 viewer.

Both ``api_routes.py`` (FastAPI endpoints) and ``lifecycle_hooks.py``
(``server_started`` / ``server_shutdown`` hooks) load this module through
``get_runtime()`` under a single canonical ``sys.modules`` key so they always
share the exact same ``_viewer_lock`` and ``_viewer_process`` singleton even
when SAIVerse's addon loader reloads hook modules on enable/disable.
"""
from __future__ import annotations

import importlib.util
import logging
import os
import subprocess
import sys
import tempfile
import threading
import time
import uuid
from pathlib import Path
from typing import Any, Dict, List, Optional, Tuple
from urllib.parse import urlparse

LOGGER = logging.getLogger(__name__)

ADDON_NAME = "saiverse-srd-display-addon"
ADDON_DIR = Path(__file__).resolve().parent
VIEWER_DIR = ADDON_DIR / "srd-viewer"
LAUNCHER_PS1 = ADDON_DIR / "launch_viewer.ps1"
DEFAULT_WS_PORT = 8000
DEFAULT_WS_URL = f"ws://127.0.0.1:{DEFAULT_WS_PORT}/api/room-view/live?role=viewer"
GODOT_EXE_NAME = "Godot_v4.8-stable_win64.exe"
VIEWER_WINDOW_TITLE_SUBSTR = "SAIVerse Spatial Reality Display Viewer"
RUNTIME_MODULE_KEY = "_saiverse_srd_display_viewer_runtime"


def load_shared_runtime(addon_dir: Path):
    """Return the process-wide singleton ``viewer_runtime`` module."""
    existing = sys.modules.get(RUNTIME_MODULE_KEY)
    if existing is not None:
        return existing
    runtime_file = addon_dir / "viewer_runtime.py"
    spec = importlib.util.spec_from_file_location(RUNTIME_MODULE_KEY, runtime_file)
    if spec is None or spec.loader is None:
        raise ImportError(f"Could not load viewer_runtime from {runtime_file}")
    mod = importlib.util.module_from_spec(spec)
    sys.modules[RUNTIME_MODULE_KEY] = mod
    spec.loader.exec_module(mod)
    return mod


_viewer_lock = threading.Lock()
_viewer_process: Optional[subprocess.Popen] = None
_stop_signal_file: Optional[Path] = None
_detected_ui_port: Optional[int] = None


def set_detected_ui_port(ui_port: Optional[int]) -> None:
    global _detected_ui_port
    if isinstance(ui_port, int) and 1 <= ui_port <= 65535:
        _detected_ui_port = ui_port


def load_addon_params() -> Dict[str, Any]:
    try:
        from saiverse.addon_config import get_addon_params

        params = get_addon_params(ADDON_NAME)
        return params if isinstance(params, dict) else {}
    except Exception:
        LOGGER.debug("[srd-display] could not read addon params", exc_info=True)
        return {}


def is_auto_launch_enabled(params: Dict[str, Any]) -> bool:
    raw = params.get("auto_launch_on_startup", True)
    if raw is None:
        return True
    if isinstance(raw, bool):
        return raw
    if isinstance(raw, (int, float)):
        return bool(raw)
    if isinstance(raw, str):
        norm = raw.strip().lower()
        if norm in ("false", "0", "no", "off", ""):
            return False
        if norm in ("true", "1", "yes", "on"):
            return True
    return True


def _get_addon_data_dir() -> Path:
    try:
        from saiverse.addon_paths import get_addon_data_dir

        return get_addon_data_dir(ADDON_NAME)
    except Exception:
        home_env = os.environ.get("SAIVERSE_HOME", "").strip()
        base = Path(home_env) if home_env else (Path.home() / ".saiverse")
        return base / "user_data" / "addon_data" / ADDON_NAME


def _default_ws_url_for_port(ui_port: Optional[int]) -> str:
    port = ui_port if (isinstance(ui_port, int) and 1 <= ui_port <= 65535) else _detected_ui_port
    if isinstance(port, int) and 1 <= port <= 65535:
        return f"ws://127.0.0.1:{port}/api/room-view/live?role=viewer"
    return DEFAULT_WS_URL


def resolve_ws_url(
    params: Dict[str, Any],
    *,
    ui_port: Optional[int] = None,
    strict: bool = False,
) -> str:
    raw = str(params.get("backend_ws_url") or "").strip()
    if not raw:
        return _default_ws_url_for_port(ui_port)
    parsed = urlparse(raw)
    if parsed.scheme in ("ws", "wss") and parsed.netloc:
        return raw
    if strict:
        raise ValueError(
            f"backend_ws_url は ws:// または wss:// URL を指定してください ({raw!r})。"
        )
    return _default_ws_url_for_port(ui_port)


def resolve_godot_exe(params: Dict[str, Any]) -> Tuple[Optional[Path], str]:
    """Resolve Godot 4.8 executable path and return (path_or_none, source)."""
    configured = str(params.get("godot_exe_path") or "").strip()
    if configured:
        p = Path(configured)
        return (p if p.is_file() else None), "addon_param"

    env_path = os.environ.get("GODOT48_EXE", "").strip()
    if env_path:
        p = Path(env_path)
        if p.is_file():
            return p, "env"

    addon_data_exe = _get_addon_data_dir() / "godot" / GODOT_EXE_NAME
    if addon_data_exe.is_file():
        return addon_data_exe, "addon_data"

    local_exe = ADDON_DIR / "godot" / GODOT_EXE_NAME
    if local_exe.is_file():
        return local_exe, "addon_dir"

    return None, "missing"


def detect_elf_mn1_windows() -> Tuple[bool, Optional[str]]:
    """Fast (<2ms) Win32 EnumDisplayDevicesW probe for Sony ELF-MN1 (SNY0879)."""
    if sys.platform != "win32":
        return False, None
    try:
        import ctypes
        from ctypes import wintypes

        EDD_GET_DEVICE_INTERFACE_NAME = 0x00000001
        DISPLAY_DEVICE_ATTACHED_TO_DESKTOP = 0x00000001
        DISPLAY_DEVICE_ACTIVE = 0x00000001

        class DISPLAY_DEVICEW(ctypes.Structure):
            _fields_ = [
                ("cb", wintypes.DWORD),
                ("DeviceName", wintypes.WCHAR * 32),
                ("DeviceString", wintypes.WCHAR * 128),
                ("StateFlags", wintypes.DWORD),
                ("DeviceID", wintypes.WCHAR * 128),
                ("DeviceKey", wintypes.WCHAR * 128),
            ]

        user32 = ctypes.windll.user32
        enum_devices = user32.EnumDisplayDevicesW
        enum_devices.argtypes = [
            wintypes.LPCWSTR,
            wintypes.DWORD,
            ctypes.POINTER(DISPLAY_DEVICEW),
            wintypes.DWORD,
        ]
        enum_devices.restype = wintypes.BOOL

        adapter = DISPLAY_DEVICEW()
        adapter.cb = ctypes.sizeof(DISPLAY_DEVICEW)
        idx = 0
        while enum_devices(None, idx, ctypes.byref(adapter), 0):
            idx += 1
            if not (adapter.StateFlags & DISPLAY_DEVICE_ATTACHED_TO_DESKTOP):
                continue
            mon = DISPLAY_DEVICEW()
            mon.cb = ctypes.sizeof(DISPLAY_DEVICEW)
            m_idx = 0
            while enum_devices(
                adapter.DeviceName,
                m_idx,
                ctypes.byref(mon),
                EDD_GET_DEVICE_INTERFACE_NAME,
            ):
                m_idx += 1
                if (mon.StateFlags & DISPLAY_DEVICE_ACTIVE) and (
                    "SNY0879" in (mon.DeviceID or "").upper()
                ):
                    return True, adapter.DeviceName
        return False, None
    except Exception:
        LOGGER.debug("[srd-display] ELF-MN1 Win32 probe failed", exc_info=True)
        return False, None


def _find_viewer_windows_windows() -> List[Tuple[int, int]]:
    """Return list of (hwnd, pid) for windows belonging to our SRD viewer."""
    if sys.platform != "win32":
        return []
    try:
        import ctypes
        from ctypes import wintypes

        user32 = ctypes.windll.user32
        found: List[Tuple[int, int]] = []

        @ctypes.WINFUNCTYPE(wintypes.BOOL, wintypes.HWND, wintypes.LPARAM)
        def _cb(hwnd: int, _lparam: int) -> bool:
            length = user32.GetWindowTextLengthW(hwnd)
            if length <= 0:
                return True
            buf = ctypes.create_unicode_buffer(length + 1)
            user32.GetWindowTextW(hwnd, buf, length + 1)
            if VIEWER_WINDOW_TITLE_SUBSTR in buf.value:
                pid = wintypes.DWORD(0)
                user32.GetWindowThreadProcessId(hwnd, ctypes.byref(pid))
                if pid.value:
                    found.append((int(hwnd), int(pid.value)))
            return True

        user32.EnumWindows(_cb, 0)
        return found
    except Exception:
        LOGGER.debug("[srd-display] viewer window probe failed", exc_info=True)
        return []


def _post_wm_close_windows(hwnds: List[int]) -> None:
    if sys.platform != "win32" or not hwnds:
        return
    try:
        import ctypes
        from ctypes import wintypes

        WM_CLOSE = 0x0010
        post_msg = ctypes.windll.user32.PostMessageW
        post_msg.argtypes = [wintypes.HWND, wintypes.UINT, wintypes.WPARAM, wintypes.LPARAM]
        post_msg.restype = wintypes.BOOL
        for hwnd in hwnds:
            post_msg(hwnd, WM_CLOSE, 0, 0)
    except Exception:
        LOGGER.debug("[srd-display] PostMessageW(WM_CLOSE) failed", exc_info=True)


def _live_bridge_summary() -> Dict[str, Any]:
    try:
        from saiverse.room_view_live import get_room_view_live_hub

        hub = get_room_view_live_hub()
        snap = hub.last_snapshot or {}
        return {
            "viewer_count": hub.viewer_count,
            "publisher_count": hub.publisher_count,
            "has_snapshot": hub.last_snapshot is not None,
            "building_name": snap.get("building_name"),
            "persona_name": snap.get("persona_name"),
            "has_vrm": bool(snap.get("avatar_vrm_path")),
        }
    except Exception:
        LOGGER.debug("[srd-display] could not query room_view_live hub", exc_info=True)
        return {
            "viewer_count": 0,
            "publisher_count": 0,
            "has_snapshot": False,
            "building_name": None,
            "persona_name": None,
            "has_vrm": False,
        }


def merge_path_segments(prefix_raw: str, existing_raw: str) -> str:
    seen: set[str] = set()
    merged: List[str] = []
    for raw_block in (prefix_raw, existing_raw):
        expanded = os.path.expandvars(raw_block)
        for seg in expanded.split(os.pathsep):
            clean = seg.strip()
            if not clean:
                continue
            key = os.path.normcase(os.path.normpath(clean))
            if key in seen:
                continue
            seen.add(key)
            merged.append(clean)
    return os.pathsep.join(merged)


def _build_launch_env(params: Dict[str, Any], ws_url: str) -> Dict[str, str]:
    env = dict(os.environ)
    env["SAIVERSE_WS_URL"] = ws_url
    # 実機検証で Sony OpenXR ランタイムへ XR_RUNTIME_JSON を明示指定すると
    # レンチキュラー色分離 (黄/紫) が発生するため、明示設定があるときのみ渡す。
    runtime_json = str(params.get("srd_openxr_runtime_json") or "").strip()
    if runtime_json and Path(runtime_json).is_file():
        env["XR_RUNTIME_JSON"] = runtime_json
    else:
        env.pop("XR_RUNTIME_JSON", None)

    if sys.platform == "win32":
        # Spatial Reality Display Settings のインストール直後に起動していたプロセスからでも
        # OMRON_SENTECH / Sony SRD DLL を解決できるよう、最新のシステム環境変数を補う。
        try:
            import winreg

            with winreg.OpenKey(
                winreg.HKEY_LOCAL_MACHINE,
                r"SYSTEM\CurrentControlSet\Control\Session Manager\Environment",
            ) as key:
                for name in (
                    "Path",
                    "GENICAM_GENTL64_PATH",
                    "STAPI_GENICAM_GENTL64_PATH_V1_5",
                    "STAPI_BIN_PATH_V1_1",
                ):
                    try:
                        val, _ = winreg.QueryValueEx(key, name)
                    except OSError:
                        continue
                    if not isinstance(val, str) or not val:
                        continue
                    if name.lower() == "path":
                        env["PATH"] = merge_path_segments(val, env.get("PATH", ""))
                    else:
                        env[name] = os.path.expandvars(val)
        except Exception:
            LOGGER.debug("[srd-display] could not read machine env from registry", exc_info=True)
    return env


def _managed_running() -> bool:
    return _viewer_process is not None and _viewer_process.poll() is None


def _viewer_state() -> Tuple[bool, Optional[int], bool]:
    """Return (is_running, pid, managed_by_api)."""
    if _managed_running() and _viewer_process is not None:
        return True, _viewer_process.pid, True
    wins = _find_viewer_windows_windows()
    if wins:
        return True, wins[0][1], False
    return False, None, False


def _stop_viewer_locked(*, managed_only: bool = False) -> Dict[str, Any]:
    global _viewer_process, _stop_signal_file
    running, pid, managed = _viewer_state()
    if not running:
        _viewer_process = None
        if _stop_signal_file is not None:
            try:
                _stop_signal_file.unlink(missing_ok=True)
            except OSError:
                pass
            _stop_signal_file = None
        return {"stopped": False, "was_running": False}
    if managed_only and not managed:
        return {"stopped": False, "was_running": True, "skipped_external": True, "pid": pid}

    proc = _viewer_process if managed else None
    sig_file = _stop_signal_file if managed else None
    if sys.platform == "win32":
        # 監視スクリプト (launch_viewer.ps1) に明示的な停止シグナルファイルを渡している場合は
        # それを先に立てる。待機中なら即座に終了し、Godot 起動途中／実行中ならスーパーバイザ自身が
        # 追跡中の子プロセスへ WM_CLOSE を送って綺麗に閉じるため、起動途中の Godot を孤児化しない。
        if sig_file is not None:
            try:
                sig_file.write_text("stop\n", encoding="utf-8")
            except OSError:
                LOGGER.debug("[srd-display] could not create stop signal file %s", sig_file, exc_info=True)

        # 外部起動 (managed=False) やシグナル未使用経路でも安全に閉じられるよう、
        # SRD ビューア自身のウィンドウへ WM_CLOSE を送る (他の Godot プロセスには触れない)。
        deadline = time.monotonic() + 9.0
        last_sent = 0.0
        while time.monotonic() < deadline:
            wins = _find_viewer_windows_windows()
            if wins and (not managed or sig_file is None) and (time.monotonic() - last_sent >= 1.0):
                _post_wm_close_windows([hwnd for hwnd, _ in wins])
                last_sent = time.monotonic()
            proc_done = proc is None or proc.poll() is not None
            if not wins and proc_done:
                break
            time.sleep(0.25)

        if proc is not None and proc.poll() is None:
            # 9 秒待っても終了しなかった場合のみ最終フォールバックで終了する
            try:
                proc.terminate()
                proc.wait(timeout=3.0)
            except subprocess.TimeoutExpired:
                try:
                    proc.kill()
                    proc.wait(timeout=2.0)
                except Exception:
                    pass
            except Exception:
                pass
    elif proc is not None:
        try:
            proc.terminate()
            proc.wait(timeout=5.0)
        except subprocess.TimeoutExpired:
            try:
                proc.kill()
                proc.wait(timeout=2.0)
            except Exception:
                pass
        except Exception:
            pass

    if sig_file is not None:
        try:
            sig_file.unlink(missing_ok=True)
        except OSError:
            pass
    if proc is None or proc.poll() is not None:
        _viewer_process = None
        _stop_signal_file = None
    still_running, _, _ = _viewer_state()
    return {"stopped": not still_running, "was_running": True, "pid": pid}


def _launch_viewer_locked(*, ui_port: Optional[int] = None) -> Dict[str, Any]:
    global _viewer_process, _stop_signal_file
    running, pid, _managed = _viewer_state()
    if running and pid is not None:
        return {"started": False, "already_running": True, "pid": pid}

    params = load_addon_params()
    ws_url = resolve_ws_url(params, ui_port=ui_port, strict=True)
    godot_exe, _source = resolve_godot_exe(params)
    if godot_exe is None:
        raise ValueError(
            "Godot 4.8 実行ファイルが見つかりません。"
            "アドオンのセットアップを実行するか、詳細設定の godot_exe_path を指定してください。"
        )

    env = _build_launch_env(params, ws_url)
    creationflags = 0
    supervised = bool(sys.platform == "win32" and LAUNCHER_PS1.is_file())
    new_sig_file: Optional[Path] = None
    if supervised:
        new_sig_file = Path(tempfile.gettempdir()) / f"saiverse_srd_stop_{uuid.uuid4().hex}.flag"
        try:
            new_sig_file.unlink(missing_ok=True)
        except OSError:
            pass
        cmd = [
            "powershell",
            "-NoProfile",
            "-ExecutionPolicy",
            "Bypass",
            "-File",
            str(LAUNCHER_PS1),
            "-GodotExe",
            str(godot_exe),
            "-WsUrl",
            ws_url,
            "-StopSignalFile",
            str(new_sig_file),
        ]
        if env.get("XR_RUNTIME_JSON"):
            cmd.extend(["-OpenXrJson", env["XR_RUNTIME_JSON"]])
        creationflags = getattr(subprocess, "CREATE_NO_WINDOW", 0)
    else:
        cmd = [str(godot_exe), "--path", str(VIEWER_DIR), "--xr-mode", "on"]
    _viewer_process = subprocess.Popen(cmd, env=env, creationflags=creationflags)
    _stop_signal_file = new_sig_file
    return {
        "started": True,
        "already_running": False,
        "pid": _viewer_process.pid,
        "supervised": supervised,
    }


def get_status() -> Dict[str, Any]:
    params = load_addon_params()
    godot_exe, godot_source = resolve_godot_exe(params)
    with _viewer_lock:
        running, pid, managed = _viewer_state()
    elf_connected, elf_device = detect_elf_mn1_windows()
    return {
        "status": "ok",
        "addon": ADDON_NAME,
        "viewer_running": running,
        "viewer_pid": pid,
        "viewer_managed": managed,
        "auto_launch_on_startup": is_auto_launch_enabled(params),
        "elf_mn1_connected": elf_connected,
        "elf_mn1_device": elf_device,
        "viewer_dir": str(VIEWER_DIR),
        "godot_exe_configured": bool(str(params.get("godot_exe_path") or "").strip()),
        "godot_exe_exists": godot_exe is not None,
        "godot_exe_path": str(godot_exe) if godot_exe is not None else None,
        "godot_exe_source": godot_source,
        "ws_url": resolve_ws_url(params),
        "live_bridge": _live_bridge_summary(),
    }


def launch_viewer(*, ui_port: Optional[int] = None) -> Dict[str, Any]:
    with _viewer_lock:
        return _launch_viewer_locked(ui_port=ui_port)


def stop_viewer(*, managed_only: bool = False) -> Dict[str, Any]:
    with _viewer_lock:
        return _stop_viewer_locked(managed_only=managed_only)


def restart_viewer() -> Dict[str, Any]:
    with _viewer_lock:
        _stop_viewer_locked(managed_only=False)
        return _launch_viewer_locked()
