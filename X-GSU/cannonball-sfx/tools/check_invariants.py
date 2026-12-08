#!/usr/bin/env python3
"""Deterministic invariant checker for snes-sfx-demo/X-GSU/cannonball-sfx/.

Enforces mechanical project contracts so reviewers and CI catch violations automatically:
  1. Allowed shared X-GSU .include whitelist (blocks sibling gsu_iso/gsu_mesh/gsu_vector/oam_manager).
  2. RW_forced at NMI/IRQ callback entry whenever SFX_AUTO_READOUT_FIRST = YES.
  3. Clean-room git policy (zero tracked or staged files under gen/ or *.pcm/*.msu/*.sfc).

Usage:
  python3 snes-sfx-demo/X-GSU/cannonball-sfx/tools/check_invariants.py [--project <dir>] [--staged]
"""

from __future__ import annotations

import argparse
import re
import subprocess
import sys
from pathlib import Path

ALLOWED_SHARED_INCLUDES = frozenset(
    {
        "../common/function.i",
        "../common/control.i",
        "../common/stack.i",
        "../common/util.i",
        "../gsu_maths/gsu_recip.i",
        "../gsu_maths/gsu_trig.i",
        "../snes_ui/ui_font_tiles.i",
    }
)

ASM_SUFFIXES = frozenset({".s", ".sgs", ".i", ".inc", ".s700", ".i700"})
SKIP_DIRS = frozenset({".build", ".build_libsfx", "gen", "__pycache__", ".git"})

INCLUDE_RE = re.compile(r'^\s*\.include\s+"([^"]+)"', re.IGNORECASE)
VBL_SET_RE = re.compile(r'^\s*VBL_set\s+([A-Za-z_][A-Za-z0-9_]*)', re.IGNORECASE)
IRQ_SET_RE = re.compile(r'^\s*IRQ_set\s+[^,;]+,\s*([A-Za-z_][A-Za-z0-9_]*)', re.IGNORECASE)
LOWORD_LDX_RE = re.compile(r'^\s*ldx\s+#\.loword\(\s*([A-Za-z_][A-Za-z0-9_]*)\s*\)', re.IGNORECASE)
SFX_IRQ_STX_RE = re.compile(r'^\s*stx\s+(?:z:)?SFX_irq_jml\s*\+\s*1\b', re.IGNORECASE)
LABEL_DEF_RE = re.compile(r'^\s*([A-Za-z_][A-Za-z0-9_]*)\s*:')
RW_FORCED_RE = re.compile(r'^\s*RW_forced\b', re.IGNORECASE)
AUTO_READOUT_FIRST_RE = re.compile(r'^\s*SFX_AUTO_READOUT_FIRST\s*=\s*YES\b', re.IGNORECASE)


def strip_comment(line: str) -> str:
    in_str = False
    for idx, ch in enumerate(line):
        if ch == '"':
            in_str = not in_str
        elif ch == ";" and not in_str:
            return line[:idx]
    return line


def iter_asm_files(project_dir: Path) -> list[Path]:
    files: list[Path] = []
    for path in sorted(project_dir.rglob("*")):
        if not path.is_file():
            continue
        if path.suffix.lower() not in ASM_SUFFIXES:
            continue
        rel_parts = path.relative_to(project_dir).parts
        if any(part in SKIP_DIRS for part in rel_parts):
            continue
        files.append(path)
    return files


def check_includes(project_dir: Path, asm_files: list[Path]) -> list[str]:
    errors: list[str] = []
    allowed_resolved = {(project_dir / rel_inc).resolve() for rel_inc in ALLOWED_SHARED_INCLUDES}
    for path in asm_files:
        rel = path.relative_to(project_dir)
        for lineno, raw in enumerate(path.read_text(encoding="utf-8", errors="replace").splitlines(), 1):
            code = strip_comment(raw)
            m = INCLUDE_RE.match(code)
            if not m:
                continue
            inc = m.group(1).strip()
            # Resolve relative to the including file; internal cannonball-sfx includes are always allowed.
            if ".." in Path(inc).parts:
                resolved = (path.parent / inc).resolve()
                try:
                    resolved.relative_to(project_dir)
                    continue  # Internal to cannonball-sfx
                except ValueError:
                    pass
                if resolved not in allowed_resolved:
                    errors.append(
                        f"[include-allowlist] {rel}:{lineno}: prohibited shared include '{inc}' "
                        f"(allowed: {', '.join(sorted(ALLOWED_SHARED_INCLUDES))})"
                    )
    return errors


def check_interrupt_rw_forced(project_dir: Path, asm_files: list[Path]) -> list[str]:
    cfg_path = project_dir / "libSFX.cfg"
    if not cfg_path.exists():
        return []
    cfg_text = cfg_path.read_text(encoding="utf-8", errors="replace")
    if not any(AUTO_READOUT_FIRST_RE.match(strip_comment(l)) for l in cfg_text.splitlines()):
        return []

    callbacks: dict[str, list[str]] = {}
    label_defs: dict[str, tuple[Path, int, list[str]]] = {}

    for path in asm_files:
        rel = path.relative_to(project_dir)
        lines = path.read_text(encoding="utf-8", errors="replace").splitlines()
        pending_loword_sym: str | None = None
        for idx, raw in enumerate(lines):
            code = strip_comment(raw).strip()
            if not code:
                continue
            if m := VBL_SET_RE.match(code):
                callbacks.setdefault(m.group(1), []).append(f"{rel}:{idx + 1}")
            if m := IRQ_SET_RE.match(code):
                callbacks.setdefault(m.group(1), []).append(f"{rel}:{idx + 1}")
            if m := LOWORD_LDX_RE.match(code):
                pending_loword_sym = m.group(1)
            elif SFX_IRQ_STX_RE.match(code) and pending_loword_sym:
                callbacks.setdefault(pending_loword_sym, []).append(f"{rel}:{idx + 1}")
                pending_loword_sym = None
            elif not code.startswith("."):
                pending_loword_sym = None

            if m := LABEL_DEF_RE.match(code):
                label_defs[m.group(1)] = (path, idx, lines)

    errors: list[str] = []
    for sym, sites in sorted(callbacks.items()):
        if sym not in label_defs:
            continue
        def_path, def_idx, lines = label_defs[sym]
        rel = def_path.relative_to(project_dir)
        first_instr = None
        first_lineno = def_idx + 1
        # Check inline instruction on same line after label, else next non-empty non-directive line
        after_colon = strip_comment(lines[def_idx]).split(":", 1)[1].strip()
        if after_colon and not after_colon.startswith("."):
            first_instr = after_colon
        else:
            for j in range(def_idx + 1, len(lines)):
                cand = strip_comment(lines[j]).strip()
                if not cand:
                    continue
                if cand.startswith(".") or LABEL_DEF_RE.match(cand):
                    continue
                first_instr = cand
                first_lineno = j + 1
                break
        if not first_instr or not RW_FORCED_RE.match(first_instr):
            errors.append(
                f"[irq-rw-forced] {rel}:{first_lineno}: interrupt callback '{sym}' "
                f"(registered at {', '.join(sites)}) must begin with 'RW_forced a8i16' "
                f"when SFX_AUTO_READOUT_FIRST = YES (found: {first_instr!r})"
            )
    return errors


def check_clean_room_git(project_dir: Path, staged_only: bool) -> list[str]:
    try:
        top = subprocess.check_output(
            ["git", "-C", str(project_dir), "rev-parse", "--show-toplevel"],
            stderr=subprocess.DEVNULL,
            text=True,
        ).strip()
    except Exception:
        return []

    repo_root = Path(top).resolve()
    try:
        proj_rel = project_dir.resolve().relative_to(repo_root)
    except ValueError:
        return []

    cmd = (
        ["git", "-C", str(repo_root), "diff", "--cached", "--name-only", "--diff-filter=ACMR", "--", str(proj_rel)]
        if staged_only
        else ["git", "-C", str(repo_root), "ls-files", "--", str(proj_rel)]
    )
    out = subprocess.check_output(cmd, text=True)
    forbidden_suffixes = (".pcm", ".msu", ".sfc")
    errors: list[str] = []
    for rel_str in out.splitlines():
        rel_str = rel_str.strip()
        if not rel_str:
            continue
        p = Path(rel_str)
        try:
            sub = p.relative_to(proj_rel)
        except ValueError:
            sub = p
        if sub.parts and sub.parts[0] == "gen":
            errors.append(f"[clean-room] forbidden tracked/staged generated asset: {rel_str}")
        elif p.suffix.lower() in forbidden_suffixes:
            errors.append(f"[clean-room] forbidden tracked/staged binary ({p.suffix}): {rel_str}")
    return errors


def main(argv: list[str]) -> int:
    default_project = Path(__file__).resolve().parent.parent
    parser = argparse.ArgumentParser(description="Validate cannonball-sfx mechanical invariants.")
    parser.add_argument(
        "--project",
        type=Path,
        default=default_project,
        help="Path to cannonball-sfx directory (default: parent of tools/).",
    )
    parser.add_argument(
        "--staged",
        action="store_true",
        help="Check git clean-room rule on staged files in addition to tracked files.",
    )
    args = parser.parse_args(argv)

    project_dir = args.project.resolve()
    if not (project_dir / "libSFX.cfg").exists():
        print(f"Error: {project_dir} does not look like cannonball-sfx (missing libSFX.cfg)", file=sys.stderr)
        return 2

    asm_files = iter_asm_files(project_dir)
    errors: list[str] = []
    errors.extend(check_includes(project_dir, asm_files))
    errors.extend(check_interrupt_rw_forced(project_dir, asm_files))
    errors.extend(check_clean_room_git(project_dir, staged_only=False))
    if args.staged:
        errors.extend(check_clean_room_git(project_dir, staged_only=True))

    if errors:
        print(f"[check_invariants] FAIL ({len(errors)} violation(s)) in {project_dir}:", file=sys.stderr)
        for err in errors:
            print(f"  - {err}", file=sys.stderr)
        return 1

    print(f"[check_invariants] PASS ({len(asm_files)} asm files audited in {project_dir.name})")
    return 0


if __name__ == "__main__":
    raise SystemExit(main(sys.argv[1:]))
