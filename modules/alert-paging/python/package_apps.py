"""Deterministic stdlib zip packager for Flex Consumption Python apps (intake, ack, guard)."""

from __future__ import annotations

import argparse
import hashlib
import json
import pathlib
import tomllib
import zipfile
from collections import defaultdict
from typing import Any

ZIP_FIXED_TIMESTAMP = (2026, 12, 15, 0, 0, 0)
APP_NAMES = ("intake", "ack", "guard")


def export_requirements_from_uv_lock(lock_path: pathlib.Path, python_minor: int = 12) -> str:
    """Resolve pinned runtime requirements for Python 3.<python_minor> directly from uv.lock."""
    with lock_path.open("rb") as handle:
        lock = tomllib.load(handle)

    by_name: dict[str, list[dict[str, Any]]] = defaultdict(list)
    for pkg in lock.get("package", []):
        by_name[str(pkg["name"])].append(pkg)

    def _select_pkg(name: str, marker: str = "") -> dict[str, Any]:
        candidates = by_name[name]
        if len(candidates) == 1:
            return candidates[0]
        # Prefer entries matching Python < 3.13 for Python 3.12 target runtime.
        if python_minor < 13:
            for cand in candidates:
                src = str(cand.get("resolution-markers", ""))
                if "< '3.13'" in marker or "< '3.13'" in src:
                    return cand
            for cand in candidates:
                # Choose lowest version < 2.x when split across Python 3.12 / 3.13+
                if str(cand["version"]).startswith("1."):
                    return cand
        return candidates[0]

    root = by_name["avd-alert-paging"][0]
    pinned: dict[str, str] = {}
    queue: list[tuple[str, str, list[str]]] = [
        (str(dep["name"]), str(dep.get("marker", "")), [str(e) for e in dep.get("extra", [])])
        for dep in root.get("dependencies", [])
    ]
    visited_extras: set[tuple[str, tuple[str, ...]]] = set()

    while queue:
        pkg_name, marker, extras = queue.pop(0)
        if ">= '3.13'" in marker and python_minor < 13:
            continue
        extra_key = (pkg_name, tuple(sorted(extras)))
        if extra_key in visited_extras:
            continue
        visited_extras.add(extra_key)

        pkg = _select_pkg(pkg_name, marker)
        pinned[pkg_name] = str(pkg["version"])

        for dep in pkg.get("dependencies", []):
            queue.append(
                (
                    str(dep["name"]),
                    str(dep.get("marker", "")),
                    [str(e) for e in dep.get("extra", [])],
                )
            )
        opt_deps = pkg.get("optional-dependencies", {})
        for extra in extras:
            for dep in opt_deps.get(extra, []):
                queue.append(
                    (
                        str(dep["name"]),
                        str(dep.get("marker", "")),
                        [str(e) for e in dep.get("extra", [])],
                    )
                )

    lines = [f"{name}=={pinned[name]}" for name in sorted(pinned)]
    return "\n".join(lines) + "\n"


def _add_deterministic_bytes(zf: zipfile.ZipFile, arcname: str, data: bytes) -> None:
    info = zipfile.ZipInfo(filename=arcname, date_time=ZIP_FIXED_TIMESTAMP)
    info.compress_type = zipfile.ZIP_DEFLATED
    info.create_system = 3  # POSIX
    info.external_attr = 0o644 << 16
    zf.writestr(info, data)


def build_app_zip(
    python_root: pathlib.Path,
    app_name: str,
    out_zip: pathlib.Path,
    requirements_txt: str,
) -> str:
    """Build a deterministic deployment zip for apps/<app_name> and return its SHA-256 hex digest."""
    if app_name not in APP_NAMES:
        raise ValueError(f"Unsupported app_name '{app_name}'; expected one of {APP_NAMES}.")
    app_dir = python_root / "apps" / app_name
    core_dir = python_root / "paging_core"
    out_zip.parent.mkdir(parents=True, exist_ok=True)

    entries: list[tuple[str, bytes]] = []
    for root_file in ("function_app.py", "host.json"):
        src = app_dir / root_file
        raw = src.read_bytes().replace(b"\r\n", b"\n")
        entries.append((root_file, raw))

    entries.append(("requirements.txt", requirements_txt.encode("utf-8")))

    for py_file in sorted(core_dir.glob("*.py")):
        raw = py_file.read_bytes().replace(b"\r\n", b"\n")
        entries.append((f"paging_core/{py_file.name}", raw))

    entries.sort(key=lambda item: item[0])
    with zipfile.ZipFile(out_zip, mode="w", compression=zipfile.ZIP_DEFLATED) as zf:
        for arcname, payload in entries:
            _add_deterministic_bytes(zf, arcname, payload)

    return hashlib.sha256(out_zip.read_bytes()).hexdigest()


def package_all_apps(python_root: pathlib.Path, out_dir: pathlib.Path) -> dict[str, Any]:
    """Package intake, ack, and guard deterministically and return SHA-256 metadata."""
    req_txt = export_requirements_from_uv_lock(python_root / "uv.lock")
    manifest: dict[str, Any] = {"runtime": "python", "version": "3.12", "apps": {}}
    for app_name in APP_NAMES:
        zip_name = f"func-paging-{app_name}-python.zip"
        digest = build_app_zip(python_root, app_name, out_dir / zip_name, req_txt)
        manifest["apps"][app_name] = {
            "zipName": zip_name,
            "sha256": digest,
        }
    manifest_path = out_dir / "bundle-hashes.json"
    manifest_path.write_text(json.dumps(manifest, indent=2) + "\n", encoding="utf-8")
    return manifest


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument(
        "--out-dir",
        default="dist",
        help="Output directory for deterministic zips and bundle-hashes.json (default: dist).",
    )
    args = parser.parse_args()
    python_root = pathlib.Path(__file__).resolve().parent
    manifest = package_all_apps(python_root, python_root / args.out_dir)
    print(json.dumps(manifest, indent=2))
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
