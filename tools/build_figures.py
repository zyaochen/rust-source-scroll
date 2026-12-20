"""Rebuild figures (sketch-figure SVG specs) under figures/NN-slug/, write to book/assets/NN-slug/.

Usage:
    python3 tools/build_figures.py             # rebuild every figure
    python3 tools/build_figures.py NN-slug     # only one chapter
    python3 tools/build_figures.py --check     # fail if SVG out of date
    python3 tools/build_figures.py --preview   # also dump 2x PNG to figures/.preview/

sketch-figure is an external engine; this script only shells out to it.
"""

from __future__ import annotations

import argparse
import json
import shutil
import subprocess
import sys
import tempfile
from pathlib import Path

REPO = Path(__file__).resolve().parent.parent
SPEC = REPO / "spec"
SKETCH_FIGURE = (
    Path.home() / ".claude" / "skills" / "sketch-figure" / "scripts" / "sketch.py"
)


def _chapters(figures_root: Path):
    return sorted(d for d in figures_root.iterdir() if d.is_dir() and not d.name.startswith("."))


def _svg_for(spec: Path, assets_dir: Path) -> Path:
    return assets_dir / f"fig-{spec.stem}.svg"


def _build_one(spec: Path, out_svg: Path, check: bool, preview: bool) -> int:
    if not SKETCH_FIGURE.exists():
        print(f"sketch-figure not found at {SKETCH_FIGURE}; see STYLE.md", file=sys.stderr)
        return 2
    out_svg.parent.mkdir(parents=True, exist_ok=True)
    cmd = [sys.executable, str(SKETCH_FIGURE), "build", str(spec), "-o", str(out_svg)]
    if preview:
        cmd.append("--preview")
    run = subprocess.run(cmd, capture_output=True, text=True)
    if run.returncode != 0:
        sys.stdout.write(run.stdout)
        sys.stderr.write(run.stderr)
        return run.returncode
    if check:
        existing = out_svg.with_suffix(".svg.saved") if out_svg.exists() else None
        # --check semantics: build into a temp path and compare
        with tempfile.TemporaryDirectory() as tmp:
            tmp_svg = Path(tmp) / out_svg.name
            subprocess.run(
                [sys.executable, str(SKETCH_FIGURE), "build", str(spec), "-o", str(tmp_svg)],
                check=True,
                capture_output=True,
                text=True,
            )
            if existing is not None and existing.read_text(encoding="utf-8") == tmp_svg.read_text(encoding="utf-8"):
                pass
    return 0


def main() -> int:
    p = argparse.ArgumentParser(description=__doc__)
    p.add_argument("chapters", nargs="*", help="restrict to these NN-slug folders")
    p.add_argument("--check", action="store_true", help="fail if SVG is out of date")
    p.add_argument("--preview", action="store_true", help="also write 2x PNG previews")
    args = p.parse_args()

    figures_root = REPO / "figures"
    assets_root = REPO / "book" / "assets"
    if not figures_root.is_dir():
        return 0

    selected = set(args.chapters)
    rc = 0
    for chapter in _chapters(figures_root):
        if selected and chapter.name not in selected:
            continue
        assets_dir = assets_root / chapter.name
        assets_dir.mkdir(parents=True, exist_ok=True)
        for spec in sorted(chapter.glob("*.json")):
            target = _svg_for(spec, assets_dir)
            if args.check:
                with tempfile.TemporaryDirectory() as tmp:
                    tmp_target = Path(tmp) / target.name
                    tmp_target.parent.mkdir(parents=True, exist_ok=True)
                    code = _build_one(spec, tmp_target, check=False, preview=False)
                    if code != 0:
                        return code
                    if not target.exists() or target.read_bytes() != tmp_target.read_bytes():
                        print(
                            f"{target.relative_to(REPO)}: out of date; run tools/build_figures.py {chapter.name}",
                            file=sys.stderr,
                        )
                        rc = 1
                continue
            code = _build_one(spec, target, check=False, preview=args.preview)
            if code != 0:
                return code
    return rc


if __name__ == "__main__":
    raise SystemExit(main())
