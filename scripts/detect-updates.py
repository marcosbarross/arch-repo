#!/usr/bin/env python3
"""
Detect package updates by combining:
  - packages/*/PKGBUILD current state
  - nvchecker upstream results (JSON)
  - existing GitHub Release assets (JSON)
  - manual workflow_dispatch filters / force_rebuild / skip_upstream_check

Outputs a 2-stage build plan (topologically ordered for internal repo dependencies)
suitable for GitHub Actions dynamic matrices.
"""

from __future__ import annotations

import json
import os
import re
import subprocess
import sys
from pathlib import Path
from typing import Any


ROOT = Path(__file__).resolve().parent.parent
PACKAGES_DIR = ROOT / "packages"


def parse_pkgbuild(pkgbuild_path: Path) -> dict[str, Any]:
    """Safely inspect PKGBUILD metadata via bash subshell."""
    script = r"""
set -euo pipefail
source "$1"
printf 'PKGNAME=%s\n' "${pkgname}"
printf 'PKGVER=%s\n' "${pkgver}"
printf 'PKGREL=%s\n' "${pkgrel}"
printf 'ARCH=%s\n' "${arch[*]:-x86_64}"
printf 'DEPENDS=%s\n' "${depends[*]:-}"
printf 'MAKEDEPENDS=%s\n' "${makedepends[*]:-}"
printf 'CHECKSUMS=%s\n' "${sha256sums[*]:-}${b2sums[*]:-}${sha512sums[*]:-}"
"""
    out = subprocess.check_output(
        ["bash", "-c", script, "_", str(pkgbuild_path)],
        text=True,
        cwd=pkgbuild_path.parent,
    )
    data: dict[str, str] = {}
    for line in out.splitlines():
        if "=" in line:
            k, v = line.split("=", 1)
            data[k] = v

    def strip_ver(dep: str) -> str:
        return re.split(r"[<>=:]", dep, maxsplit=1)[0]

    archs = data.get("ARCH", "x86_64").split()
    pkg_arch = "any" if "any" in archs else "x86_64"
    deps = [strip_ver(d) for d in data.get("DEPENDS", "").split() if d]
    makedeps = [strip_ver(d) for d in data.get("MAKEDEPENDS", "").split() if d]
    checksums = [c for c in data.get("CHECKSUMS", "").split() if c]
    all_skip = bool(checksums) and all(c == "SKIP" for c in checksums)

    return {
        "pkgname": data["PKGNAME"],
        "pkgver": data["PKGVER"],
        "pkgrel": data["PKGREL"],
        "arch": pkg_arch,
        "depends": deps,
        "makedepends": makedeps,
        "all_skip": all_skip,
    }


def load_release_assets(path_str: str) -> set[str]:
    if not path_str or not Path(path_str).is_file():
        return set()
    raw = json.loads(Path(path_str).read_text(encoding="utf-8"))
    assets = raw.get("assets", []) if isinstance(raw, dict) else raw
    return {a["name"] for a in assets if isinstance(a, dict) and "name" in a}


def load_nvchecker_results(path_str: str) -> dict[str, str]:
    if not path_str or not Path(path_str).is_file():
        return {}
    raw = json.loads(Path(path_str).read_text(encoding="utf-8"))
    # nvchecker v2 output format: {"version": 2, "data": {"pkg": {"version": "1.2.3"}}}
    # or simple dict {"pkg": "1.2.3"}
    if isinstance(raw, dict) and "data" in raw and isinstance(raw["data"], dict):
        result: dict[str, str] = {}
        for pkg, info in raw["data"].items():
            if isinstance(info, dict) and info.get("version"):
                result[pkg] = str(info["version"])
            elif isinstance(info, str):
                result[pkg] = info
        return result
    return {k: str(v) for k, v in raw.items() if isinstance(v, str)}


def write_github_output(outputs: dict[str, str]) -> None:
    gh_out = os.environ.get("GITHUB_OUTPUT", "")
    if not gh_out:
        return
    with open(gh_out, "a", encoding="utf-8") as fh:
        for key, value in outputs.items():
            if "\n" in value:
                fh.write(f"{key}<<EOF\n{value}\nEOF\n")
            else:
                fh.write(f"{key}={value}\n")


def append_step_summary(lines: list[str]) -> None:
    summary_path = os.environ.get("GITHUB_STEP_SUMMARY", "")
    if not summary_path:
        return
    with open(summary_path, "a", encoding="utf-8") as fh:
        fh.write("\n".join(lines) + "\n")


def main() -> int:
    pkg_filter_raw = os.environ.get("PACKAGES_FILTER", "").strip()
    pkg_filter = {
        p.strip() for p in re.split(r"[\s,]+", pkg_filter_raw) if p.strip()
    }
    force_rebuild = os.environ.get("FORCE_REBUILD", "false").lower() == "true"
    skip_upstream = os.environ.get("SKIP_UPSTREAM_CHECK", "false").lower() == "true"
    release_assets = load_release_assets(os.environ.get("RELEASE_ASSETS_JSON", ""))
    nv_versions = {} if skip_upstream else load_nvchecker_results(
        os.environ.get("NVCHECKER_RESULTS_JSON", "")
    )

    if not PACKAGES_DIR.is_dir():
        print(f"ERROR: Packages directory not found: {PACKAGES_DIR}", file=sys.stderr)
        return 1

    all_packages: dict[str, dict[str, Any]] = {}
    for entry in sorted(PACKAGES_DIR.iterdir()):
        pkgbuild = entry / "PKGBUILD"
        if entry.is_dir() and pkgbuild.is_file():
            all_packages[entry.name] = parse_pkgbuild(pkgbuild)

    if pkg_filter:
        unknown = pkg_filter - set(all_packages.keys())
        if unknown:
            print(
                f"ERROR: Unknown package(s) in filter: {', '.join(sorted(unknown))}",
                file=sys.stderr,
            )
            return 1

    selected_names = sorted(pkg_filter) if pkg_filter else sorted(all_packages.keys())

    # Map pkgname -> directory name for internal dependency detection
    pkgname_to_dir = {meta["pkgname"]: d for d, meta in all_packages.items()}

    stage1: list[dict[str, Any]] = []
    stage2: list[dict[str, Any]] = []
    summary_rows: list[str] = [
        "## Arch Repo Update Plan",
        "",
        "| Package | Current | Upstream | Action | Stage |",
        "|---|---|---|---|---|",
    ]

    for dir_name in selected_names:
        meta = all_packages[dir_name]
        pkgname = meta["pkgname"]
        cur_ver = meta["pkgver"]
        cur_rel = meta["pkgrel"]
        arch = meta["arch"]

        expected_prefix = f"{pkgname}-{cur_ver}-{cur_rel}-{arch}.pkg.tar."
        already_released = any(
            asset.startswith(expected_prefix) and not asset.endswith(".sig")
            for asset in release_assets
        )

        upstream_ver = nv_versions.get(dir_name)
        upstream_display = upstream_ver or (cur_ver if skip_upstream else "*(check failed)*")

        should_build = False
        new_ver = cur_ver
        new_rel = cur_rel
        update_sums = False
        reason = "up-to-date"

        if upstream_ver and upstream_ver != cur_ver:
            should_build = True
            new_ver = upstream_ver
            new_rel = "1"
            update_sums = not meta["all_skip"]
            reason = f"upstream-update ({cur_ver} -> {new_ver})"
        elif not already_released:
            should_build = True
            new_ver = cur_ver
            new_rel = cur_rel
            update_sums = False
            reason = "initial-build"
        elif force_rebuild:
            should_build = True
            new_ver = cur_ver
            new_rel = str(int(cur_rel) + 1)
            update_sums = False
            reason = f"force-rebuild ({cur_ver}-{cur_rel} -> {new_ver}-{new_rel})"

        internal_deps = sorted(
            {
                pkgname_to_dir[d]
                for d in (meta["depends"] + meta["makedepends"])
                if d in pkgname_to_dir and pkgname_to_dir[d] != dir_name
            }
        )

        if should_build:
            item = {
                "pkg": dir_name,
                "pkgname": pkgname,
                "pkgver": new_ver,
                "pkgrel": new_rel,
                "update_sums": "true" if update_sums else "false",
                "reason": reason,
            }
            if internal_deps:
                stage2.append(item)
                stage_label = f"stage2 (deps: {', '.join(internal_deps)})"
            else:
                stage1.append(item)
                stage_label = "stage1"
            print(f"[BUILD] {dir_name:28s} {new_ver}-{new_rel:3s} | {stage_label} | {reason}")
            summary_rows.append(
                f"| `{dir_name}` | `{cur_ver}-{cur_rel}` | `{upstream_display}` | Build (`{reason}`) | {stage_label} |"
            )
        else:
            print(f"[SKIP]  {dir_name:28s} {cur_ver}-{cur_rel:3s} | up-to-date")
            summary_rows.append(
                f"| `{dir_name}` | `{cur_ver}-{cur_rel}` | `{upstream_display}` | Skip (up-to-date) | — |"
            )

    has_stage1 = "true" if stage1 else "false"
    has_stage2 = "true" if stage2 else "false"
    has_any = "true" if (stage1 or stage2) else "false"

    print(f"\nPlan summary: stage1={len(stage1)}, stage2={len(stage2)}")

    write_github_output(
        {
            "stage1_matrix": json.dumps(stage1),
            "stage2_matrix": json.dumps(stage2),
            "has_stage1": has_stage1,
            "has_stage2": has_stage2,
            "has_any_build": has_any,
        }
    )
    append_step_summary(summary_rows)
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
