#!/usr/bin/env python3
"""Check the relative links in the repository's Markdown, for GitHub and for the mdBook site.

For every Markdown file at the repository root and under docs/ (fixtures excluded):
  - a relative link must point at a file or folder that exists;
  - a #fragment must match a heading in the target Markdown file (GitHub's anchor rules).
For pages under docs/, which mdBook builds into the site:
  - a link must not leave docs/, since the site holds only docs/;
  - a linked Markdown page must be listed in docs/SUMMARY.md, since unlisted pages are not built.

Links inside code spans and fenced code blocks are ignored, as are absolute URLs and mailto: links.
Standard library only. Exit status 1 when any link is broken.
"""

from __future__ import annotations

import re
import sys
import unicodedata
from pathlib import Path
from urllib.parse import unquote

ROOT = Path(__file__).resolve().parent.parent
DOCS = ROOT / "docs"
SKIP_PARTS = {"fixtures"}

LINK = re.compile(r"(?<!\!)\[(?:[^\]\\]|\\.)*\]\(\s*<?([^)\s>]+)>?(?:\s+\"[^\"]*\")?\s*\)")
IMAGE = re.compile(r"!\[(?:[^\]\\]|\\.)*\]\(\s*<?([^)\s>]+)>?(?:\s+\"[^\"]*\")?\s*\)")
HEADING = re.compile(r"^(#{1,6})\s+(.*?)\s*#*\s*$")
FENCE = re.compile(r"^\s*(```|~~~)")
CODE_SPAN = re.compile(r"(`+)(.+?)\1")


def markdown_files() -> list[Path]:
    files = sorted(ROOT.glob("*.md"))
    files += sorted(p for p in DOCS.rglob("*.md") if not SKIP_PARTS & set(p.relative_to(DOCS).parts))
    return files


def strip_code(text: str) -> list[tuple[int, str]]:
    """Lines outside fenced blocks, with inline code spans blanked, numbered from 1."""
    out, fenced = [], False
    for number, line in enumerate(text.splitlines(), 1):
        if FENCE.match(line):
            fenced = not fenced
            continue
        if not fenced:
            out.append((number, CODE_SPAN.sub(lambda m: " " * len(m.group(0)), line)))
    return out


def slug(heading: str) -> str:
    """GitHub's heading anchor: lower case, markup and punctuation dropped, spaces to hyphens."""
    text = re.sub(r"\[([^\]]*)\]\([^)]*\)", r"\1", heading)  # links keep their text
    text = re.sub(r"<[^>]+>", "", text).replace("`", "").replace("*", "")
    text = text.strip().lower()
    kept = []
    for ch in text:
        if ch in " -_" or unicodedata.category(ch)[0] in "LN":
            kept.append("-" if ch == " " else ch)
    return "".join(kept)


_anchor_cache: dict[Path, set[str]] = {}


def anchors(path: Path) -> set[str]:
    if path not in _anchor_cache:
        found: set[str] = set()
        counts: dict[str, int] = {}
        for _, line in strip_code(path.read_text(encoding="utf-8")):
            match = HEADING.match(line)
            if not match:
                continue
            base = slug(match.group(2))
            n = counts.get(base, 0)
            counts[base] = n + 1
            found.add(base if n == 0 else f"{base}-{n}")
        _anchor_cache[path] = found
    return _anchor_cache[path]


def summary_pages() -> set[Path]:
    summary = DOCS / "SUMMARY.md"
    pages = {summary.resolve()}
    for _, line in strip_code(summary.read_text(encoding="utf-8")):
        for target in LINK.findall(line):
            if target:
                pages.add((DOCS / unquote(target.split("#")[0])).resolve())
    return pages


def main() -> int:
    problems: list[str] = []
    in_site = summary_pages()
    checked = 0
    for source in markdown_files():
        text = source.read_text(encoding="utf-8")
        site_page = source.resolve().is_relative_to(DOCS.resolve())
        for number, line in strip_code(text):
            for target in LINK.findall(line) + IMAGE.findall(line):
                if not target or re.match(r"^[a-z][a-z0-9+.-]*:", target, re.I):
                    continue
                checked += 1
                where = f"{source.relative_to(ROOT)}:{number}"
                path_part, _, fragment = target.partition("#")
                resolved = (source.parent / unquote(path_part)).resolve() if path_part else source.resolve()
                if not resolved.exists():
                    problems.append(f"{where}: {target}: no such file")
                    continue
                if fragment and resolved.suffix == ".md" and fragment not in anchors(resolved):
                    problems.append(f"{where}: {target}: no heading with anchor #{fragment}")
                if site_page and source.name != "SUMMARY.md":
                    if not resolved.is_relative_to(DOCS.resolve()):
                        problems.append(f"{where}: {target}: leaves docs/, so it breaks on the site")
                    elif resolved.suffix == ".md" and resolved not in in_site:
                        problems.append(f"{where}: {target}: page is not in docs/SUMMARY.md, so the site lacks it")
    for problem in problems:
        print(problem, file=sys.stderr)
    print(f"check-doc-links: {checked} links in {len(markdown_files())} files, {len(problems)} broken")
    return 1 if problems else 0


if __name__ == "__main__":
    sys.exit(main())
