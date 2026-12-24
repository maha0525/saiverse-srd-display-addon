"""SAIVerse server lifecycle hooks for ELF-MN1 Spatial Reality Display addon.

Registered via ``addon.json`` ``server_hooks``:
- ``server_started`` -> ``lifecycle_hooks:on_server_started``
- ``server_shutdown`` -> ``lifecycle_hooks:on_server_shutdown``
"""
from __future__ import annotations

import importlib.util
import logging
import sys
from pathlib import Path
from typing import Any, Optional

LOGGER = logging.getLogger(__name__)
ADDON_DIR = Path(__file__).resolve().parent
ADDON_NAME = "saiverse-srd-display-addon"
RUNTIME_MODULE_KEY = "_saiverse_srd_display_viewer_runtime"


def _get_runtime():
    existing = sys.modules.get(RUNTIME_MODULE_KEY)
    if existing is not None:
        return existing
    runtime_file = ADDON_DIR / "viewer_runtime.py"
    spec = importlib.util.spec_from_file_location(RUNTIME_MODULE_KEY, runtime_file)
    if spec is None or spec.loader is None:
        raise ImportError(f"Could not load viewer_runtime from {runtime_file}")
    mod = importlib.util.module_from_spec(spec)
    sys.modules[RUNTIME_MODULE_KEY] = mod
    spec.loader.exec_module(mod)
    return mod


def _is_addon_enabled() -> bool:
    try:
        from saiverse.addon_config import is_addon_enabled

        return bool(is_addon_enabled(ADDON_NAME))
    except Exception:
        LOGGER.debug("[srd-display] could not check addon enabled state", exc_info=True)
        return True


def on_server_started(
    city_id: Optional[str] = None,
    ui_port: Optional[int] = None,
    listen_host: Optional[str] = None,
    **_kwargs: Any,
) -> None:
    """Auto-launch the supervised ELF-MN1 viewer when SAIVerse starts.

    If ELF-MN1 is powered off or unplugged at startup, the supervisor waits
    invisibly in the background and launches the viewer automatically once
    ELF-MN1 (SNY0879) connects.
    """
    runtime = _get_runtime()
    runtime.set_detected_ui_port(ui_port)

    if not _is_addon_enabled():
        LOGGER.info("[srd-display] addon is disabled; skipping auto-launch")
        return

    params = runtime.load_addon_params()
    if not runtime.is_auto_launch_enabled(params):
        LOGGER.info("[srd-display] auto_launch_on_startup is OFF; skipping auto-launch")
        return

    try:
        res = runtime.launch_viewer(ui_port=ui_port)
        LOGGER.info(
            "[srd-display] server_started auto-launch result (city=%s port=%s): %s",
            city_id,
            ui_port,
            res,
        )
    except ValueError as exc:
        LOGGER.warning("[srd-display] auto-launch skipped: %s", exc)
    except Exception:
        LOGGER.exception("[srd-display] auto-launch failed unexpectedly")


def on_server_shutdown(
    city_id: Optional[str] = None,
    ui_port: Optional[int] = None,
    **_kwargs: Any,
) -> None:
    """Gracefully close the SAIVerse-managed ELF-MN1 viewer when SAIVerse exits."""
    runtime = _get_runtime()
    try:
        res = runtime.stop_viewer(managed_only=True)
        if res.get("was_running"):
            LOGGER.info(
                "[srd-display] server_shutdown closed viewer (city=%s port=%s): %s",
                city_id,
                ui_port,
                res,
            )
    except Exception:
        LOGGER.exception("[srd-display] error while closing viewer on server_shutdown")
