#!/usr/bin/env python3
"""Single-source-of-truth SemVer synchronizer, bumper & hygiene checker for MountCollector.

Usage:
  python3 scripts/sync_version.py              # sync target files from MountCollector.toc
  python3 scripts/sync_version.py 1.2.3        # set explicit SemVer and sync all files
  python3 scripts/sync_version.py --bump-patch # increment patch (X.Y.(Z+1)) and sync
  python3 scripts/sync_version.py --bump-minor # increment minor (X.(Y+1).0) and sync
  python3 scripts/sync_version.py --bump-major # increment major ((X+1).0.0) and sync
  python3 scripts/sync_version.py --auto-ci    # CI mode: honor manual bump above last v* tag,
                                               # else auto-increment patch from max(toc, lastTag)
  python3 scripts/sync_version.py --check      # verify TOC, .pkgmeta, error hygiene & zero drift
  python3 scripts/sync_version.py --verify-tag v1.2.3  # verify TOC version matches exact tag
"""

from __future__ import annotations

import os
import pathlib
import re
import subprocess
import sys

ROOT = pathlib.Path(__file__).resolve().parent.parent
ADDON_NAME = "MountCollector"
TOC_FILE = "MountCollector.toc"

# Target sync patterns: (relative_path, regex_pattern, replacement_template)
# replacement_template may use {ver} (e.g. 1.2.3) and {tag} (e.g. v1.2.3).
SYNC_TARGETS = []

FORBIDDEN_ERROR_MUTE_PATTERNS = [
    (
        "StaticPopupDialogs TOO_MANY_LUA_ERRORS nil-out",
        re.compile(r'StaticPopupDialogs\s*\[\s*["\']TOO_MANY_LUA_ERRORS["\']\s*\]\s*=\s*nil'),
    ),
    (
        "SetCVar scriptErrors disabled",
        re.compile(r'SetCVar\s*\(\s*["\']scriptErrors["\']\s*,\s*["\']?0["\']?\s*\)'),
    ),
    (
        "UIParent:UnregisterEvent LUA_WARNING/ADDON_ACTION_*",
        re.compile(
            r'UIParent\s*:\s*UnregisterEvent\s*\(\s*["\'](?:LUA_WARNING|ADDON_ACTION_FORBIDDEN|ADDON_ACTION_BLOCKED)["\']\s*\)'
        ),
    ),
]


def parse_semver(ver: str) -> tuple[int, int, int] | None:
    m = re.match(r"^v?(\d+)\.(\d+)\.(\d+)$", (ver or "").strip(), re.IGNORECASE)
    if not m:
        return None
    return int(m.group(1)), int(m.group(2)), int(m.group(3))


def format_semver(parts: tuple[int, int, int]) -> str:
    return f"{parts[0]}.{parts[1]}.{parts[2]}"


def read_text_preserve(path: pathlib.Path) -> tuple[str, bool, str]:
    raw = path.read_bytes()
    has_bom = raw.startswith(b"\xef\xbb\xbf")
    text = raw[3:].decode("utf-8") if has_bom else raw.decode("utf-8")
    eol = "\r\n" if "\r\n" in text else "\n"
    return text.replace("\r\n", "\n"), has_bom, eol


def write_text_preserve(path: pathlib.Path, text: str, has_bom: bool, eol: str) -> None:
    normalized = text.replace("\r\n", "\n").replace("\n", eol)
    data = normalized.encode("utf-8")
    if has_bom:
        data = b"\xef\xbb\xbf" + data
    path.write_bytes(data)


def get_latest_git_semver_tag() -> tuple[int, int, int] | None:
    try:
        out = subprocess.check_output(
            ["git", "tag", "--list", "v*", "--sort=-v:refname"],
            cwd=str(ROOT),
            text=True,
            stderr=subprocess.DEVNULL,
        )
    except Exception:
        return None
    for line in out.splitlines():
        parsed = parse_semver(line.strip())
        if parsed is not None:
            return parsed
    return None


def parse_toc(toc_path: pathlib.Path) -> tuple[tuple[int, int, int], str, str, list[str]]:
    text, _, _ = read_text_preserve(toc_path)
    ver_match = re.search(r"^(##\s*Version:\s*)(v?)(\d+\.\d+\.\d+)\s*$", text, re.MULTILINE)
    if not ver_match:
        raise ValueError(f"Could not find valid '## Version: [v]X.Y.Z' in {toc_path.name}")
    prefix = ver_match.group(2)
    ver = parse_semver(ver_match.group(3))
    assert ver is not None

    iface_match = re.search(r"^##\s*Interface:\s*(.+)$", text, re.MULTILINE)
    iface = iface_match.group(1).strip() if iface_match else ""

    files: list[str] = []
    for raw_line in text.splitlines():
        line = raw_line.strip()
        if not line or line.startswith("#"):
            continue
        files.append(line.replace("\\", "/"))
    return ver, prefix, iface, files


def check_hygiene(toc_path: pathlib.Path, iface: str, toc_files: list[str]) -> list[str]:
    errors: list[str] = []

    if not iface or not re.search(r"\b\d{6}\b", iface):
        errors.append(f"{toc_path.name}: invalid or missing '## Interface:' ({iface!r})")

    for rel in toc_files:
        if not (ROOT / rel).is_file():
            errors.append(f"{toc_path.name}: listed file not found: {rel}")

    pkgmeta = ROOT / ".pkgmeta"
    if not pkgmeta.is_file():
        errors.append("Missing .pkgmeta file")
    else:
        pm_txt = pkgmeta.read_text(encoding="utf-8-sig", errors="ignore")
        if re.search(r"^\s*manual-changelog\s*:", pm_txt, re.MULTILINE):
            errors.append(".pkgmeta must NOT contain 'manual-changelog' (BigWigsMods auto-changelog policy)")
        if not re.search(r"^\s*-\s*scripts\s*$", pm_txt, re.MULTILINE):
            errors.append(".pkgmeta should ignore 'scripts' directory")

    for lua_path in sorted(ROOT.rglob("*.lua")):
        rel = lua_path.relative_to(ROOT).as_posix()
        if rel.startswith((".git/", "Libs/", ".ref_addons/")):
            continue
        lines = lua_path.read_text(encoding="utf-8-sig", errors="ignore").splitlines()
        for lineno, line in enumerate(lines, 1):
            stripped = line.lstrip()
            if stripped.startswith("--"):
                continue
            code_part = line.split("--", 1)[0]
            for label, pat in FORBIDDEN_ERROR_MUTE_PATTERNS:
                if pat.search(code_part):
                    errors.append(f"{rel}:L{lineno}: forbidden Lua error suppression ({label})")

    return errors


def main(argv: list[str]) -> int:
    check_only = "--check" in argv
    auto_ci = "--auto-ci" in argv
    bump_major = "--bump-major" in argv
    bump_minor = "--bump-minor" in argv
    bump_patch = "--bump-patch" in argv

    verify_tag: str | None = None
    explicit_ver: str | None = None
    i = 0
    while i < len(argv):
        a = argv[i]
        if a == "--verify-tag" and i + 1 < len(argv):
            verify_tag = argv[i + 1]
            i += 2
            continue
        if not a.startswith("-"):
            explicit_ver = a
        i += 1

    toc_path = ROOT / TOC_FILE
    if not toc_path.is_file():
        print(f"ERROR: TOC file not found: {toc_path}", file=sys.stderr)
        return 2

    current_ver, toc_prefix, iface, toc_files = parse_toc(toc_path)
    last_tag_ver = get_latest_git_semver_tag()

    if verify_tag is not None:
        tag_parts = parse_semver(verify_tag)
        if tag_parts is None:
            print(f"ERROR: Tag '{verify_tag}' is not valid SemVer (vX.Y.Z).", file=sys.stderr)
            return 1
        if tag_parts != current_ver:
            print(
                f"ERROR: Tag {verify_tag} does not match {TOC_FILE} version {format_semver(current_ver)}!",
                file=sys.stderr,
            )
            return 1
        print(f"Tag verification OK: {verify_tag} matches {TOC_FILE} ({format_semver(current_ver)}).")
        return 0

    target_ver = current_ver
    reason = "sync"

    if explicit_ver is not None:
        parsed = parse_semver(explicit_ver)
        if parsed is None:
            print(f"ERROR: Invalid SemVer '{explicit_ver}'. Expected X.Y.Z.", file=sys.stderr)
            return 2
        target_ver = parsed
        reason = "explicit"
    elif bump_major:
        base = max(current_ver, last_tag_ver) if last_tag_ver else current_ver
        target_ver = (base[0] + 1, 0, 0)
        reason = f"bump-major(from {format_semver(base)})"
    elif bump_minor:
        base = max(current_ver, last_tag_ver) if last_tag_ver else current_ver
        target_ver = (base[0], base[1] + 1, 0)
        reason = f"bump-minor(from {format_semver(base)})"
    elif bump_patch:
        base = max(current_ver, last_tag_ver) if last_tag_ver else current_ver
        target_ver = (base[0], base[1], base[2] + 1)
        reason = f"bump-patch(from {format_semver(base)})"
    elif auto_ci:
        if last_tag_ver is not None and current_ver > last_tag_ver:
            target_ver = current_ver
            reason = f"manual-bump-above-tag(v{format_semver(last_tag_ver)})"
        else:
            base = max(current_ver, last_tag_ver) if last_tag_ver else current_ver
            target_ver = (base[0], base[1], base[2] + 1)
            reason = f"auto-patch(from {format_semver(base)})"

    ver_str = format_semver(target_ver)
    tag_name = f"v{ver_str}"

    if check_only:
        hygiene_errors = check_hygiene(toc_path, iface, toc_files)
        if hygiene_errors:
            for err in hygiene_errors:
                print(f"HYGIENE ERROR: {err}", file=sys.stderr)
            return 1

    updated: list[str] = []
    drifted: list[str] = []

    # 1. Update TOC if needed
    toc_text, toc_bom, toc_eol = read_text_preserve(toc_path)
    toc_after = re.sub(
        r"^(##\s*Version:\s*)v?\d+\.\d+\.\d+\s*$",
        rf"\g<1>{toc_prefix}{ver_str}",
        toc_text,
        count=1,
        flags=re.MULTILINE,
    )
    if toc_after != toc_text:
        if check_only:
            drifted.append(TOC_FILE)
        else:
            write_text_preserve(toc_path, toc_after, toc_bom, toc_eol)
            updated.append(TOC_FILE)

    # 2. Sync secondary target files
    for rel, pattern, repl_tpl in SYNC_TARGETS:
        fpath = ROOT / rel
        if not fpath.is_file():
            if check_only:
                drifted.append(f"{rel} (missing)")
            continue
        before, has_bom, eol = read_text_preserve(fpath)
        repl = repl_tpl.replace("{ver}", ver_str).replace("{tag}", tag_name)
        after, count = re.subn(pattern, repl, before, count=1, flags=re.MULTILINE)
        if count == 0:
            print(f"ERROR: Pattern not matched in {rel}: {pattern}", file=sys.stderr)
            return 1
        if after != before:
            if check_only:
                drifted.append(rel)
            else:
                write_text_preserve(fpath, after, has_bom, eol)
                updated.append(rel)

    gh_output = os.environ.get("GITHUB_OUTPUT")
    if gh_output and not check_only:
        with open(gh_output, "a", encoding="utf-8") as fh:
            fh.write(f"version={ver_str}\n")
            fh.write(f"tag={tag_name}\n")
            fh.write(f"reason={reason}\n")

    if check_only:
        if drifted:
            print(
                f"Version drift detected against {TOC_FILE} ({ver_str}): {', '.join(drifted)}",
                file=sys.stderr,
            )
            return 1
        print(f"Check OK: {ADDON_NAME} {ver_str} ({tag_name}) — TOC, .pkgmeta, Lua hygiene & versions aligned.")
        return 0

    if updated:
        print(f"{ADDON_NAME} {ver_str} ({tag_name}) [{reason}] -> updated: {', '.join(updated)}")
    else:
        print(f"{ADDON_NAME} already aligned to {ver_str} ({tag_name}) [{reason}].")
    return 0


if __name__ == "__main__":
    raise SystemExit(main(sys.argv[1:]))
