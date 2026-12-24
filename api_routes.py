"""ELF-MN1 Spatial Reality Display addon API routes.

Mounted by SAIVerse at ``/api/addon/saiverse-srd-display-addon``.
Delegates process lifecycle and status inspection to the shared
``viewer_runtime`` singleton so API routes and ``server_hooks`` stay in sync.
"""
from __future__ import annotations

import importlib.util
import sys
from pathlib import Path
from typing import Any, Dict

from fastapi import APIRouter, HTTPException

router = APIRouter()

ADDON_DIR = Path(__file__).resolve().parent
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


@router.get("/health")
@router.get("/status")
def status() -> Dict[str, Any]:
    return _get_runtime().get_status()


@router.post("/launch")
def launch_viewer() -> Dict[str, Any]:
    try:
        return _get_runtime().launch_viewer()
    except ValueError as exc:
        raise HTTPException(status_code=400, detail=str(exc)) from exc


@router.post("/stop")
def stop_viewer() -> Dict[str, Any]:
    return _get_runtime().stop_viewer(managed_only=False)


@router.post("/restart")
def restart_viewer() -> Dict[str, Any]:
    try:
        return _get_runtime().restart_viewer()
    except ValueError as exc:
        raise HTTPException(status_code=400, detail=str(exc)) from exc
