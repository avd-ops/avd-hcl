"""Tests for deterministic Flex Consumption Python zip packaging."""

from __future__ import annotations

import pathlib
import zipfile

from package_apps import APP_NAMES, export_requirements_from_uv_lock, package_all_apps


def test_deterministic_zip_packaging_and_contents(tmp_path: pathlib.Path) -> None:
    python_root = pathlib.Path(__file__).resolve().parent.parent
    reqs = export_requirements_from_uv_lock(python_root / "uv.lock")
    assert "azure-functions==1.26.0" in reqs
    assert "cryptography==" in reqs
    assert "pyjwt==" in reqs

    m1 = package_all_apps(python_root, tmp_path / "run1")
    m2 = package_all_apps(python_root, tmp_path / "run2")

    for app_name in APP_NAMES:
        assert m1["apps"][app_name]["sha256"] == m2["apps"][app_name]["sha256"]
        zip_path = tmp_path / "run1" / m1["apps"][app_name]["zipName"]
        with zipfile.ZipFile(zip_path) as zf:
            names = set(zf.namelist())
            assert "host.json" in names
            assert "function_app.py" in names
            assert "requirements.txt" in names
            assert "paging_core/__init__.py" in names
            assert "paging_core/runtime.py" in names
