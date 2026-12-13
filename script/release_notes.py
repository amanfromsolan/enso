#!/usr/bin/env python3
"""Converts RELEASE_NOTES/<version>.md into the XHTML fragment Sparkle
embeds in the appcast (and Enso's What's New sheet parses back).

The markdown is a deliberately strict subset — the gate that guarantees
the in-app parser only ever sees well-formed XHTML:

    ## Section          e.g. New / Improved / Fixed
    - one change, written as a user-facing sentence
    a free-standing line becomes a paragraph (intro or footer prose)

Bullets and paragraphs support [label](https://...) links and `inline code`.
The app reads these as <a> and <code>. release.sh validates the notes
before building so malformed notes stop the release.

Usage: release_notes.py <notes.md>   (fragment on stdout, errors on stderr)
"""
import html
import pathlib
import re
import sys

INLINE = re.compile(r"`(?P<code>[^`]+)`|\[(?P<label>[^\]`]+)\]\((?P<url>[^)\s`]+)\)")


def render_inline(text: str, n: int, errors: list[str]) -> str | None:
    """Recognize code and links in one pass so command arguments stay literal."""
    out: list[str] = []
    pos = 0
    for m in INLINE.finditer(text):
        plain = text[pos : m.start()]
        if not valid_plain(plain, n, errors):
            return None
        out.append(html.escape(plain))
        if (code := m["code"]) is not None:
            if not code.strip():
                errors.append(f"line {n}: empty inline code")
                return None
            out.append(f"<code>{html.escape(code)}</code>")
        else:
            if not valid_plain(m["label"], n, errors):
                return None
            url = m["url"]
            if not url.startswith(("https://", "http://", "mailto:")):
                errors.append(f"line {n}: link needs an absolute http(s)/mailto url: {url[:60]}")
                return None
            out.append(f'<a href="{html.escape(url)}">{html.escape(m["label"])}</a>')
        pos = m.end()

    rest = text[pos:]
    if not valid_plain(rest, n, errors):
        return None
    out.append(html.escape(rest))
    return "".join(out)


def valid_plain(text: str, n: int, errors: list[str]) -> bool:
    for marker, error in (("`", "malformed inline code"), ("](", "malformed link"), ("**", "bold is unsupported")):
        if marker in text:
            errors.append(f"line {n}: {error}: {text[:60]}")
            return False
    return True


def main() -> int:
    if len(sys.argv) != 2:
        print("usage: release_notes.py <notes.md>", file=sys.stderr)
        return 2

    src = pathlib.Path(sys.argv[1])
    if not src.is_file():
        print(f"error: {src} does not exist", file=sys.stderr)
        return 1

    out: list[str] = []
    errors: list[str] = []
    section_seen = False
    list_open = False
    item_count = 0

    for n, raw in enumerate(src.read_text(encoding="utf-8").splitlines(), 1):
        line = raw.strip()
        if not line:
            continue

        if line.startswith("## "):
            title = line[3:].strip()
            if not title:
                errors.append(f"line {n}: empty section title")
                continue
            if not valid_plain(title, n, errors):
                continue
            if list_open:
                out.append("</ul>")
                list_open = False
            out.append(f"<h2>{html.escape(title)}</h2>")
            section_seen = True
        elif line.startswith("- "):
            item = line[2:].strip()
            if not section_seen:
                errors.append(f"line {n}: bullet before any '## Section' heading")
                continue
            if not item:
                errors.append(f"line {n}: empty bullet")
                continue
            rendered = render_inline(item, n, errors)
            if rendered is None:
                continue
            if not list_open:
                out.append("<ul>")
                list_open = True
            out.append(f"<li>{rendered}</li>")
            item_count += 1
        else:
            # Free-standing prose: an intro or footer paragraph. It closes
            # any open list; a later bullet under the same section simply
            # opens a fresh one.
            rendered = render_inline(line, n, errors)
            if rendered is None:
                continue
            if list_open:
                out.append("</ul>")
                list_open = False
            out.append(f"<p>{rendered}</p>")
            item_count += 1

    if list_open:
        out.append("</ul>")
    if item_count == 0:
        errors.append("no items: notes need at least one '## Section' with one '- item'")

    if errors:
        for e in errors:
            print(f"error: {e}", file=sys.stderr)
        return 1

    print("\n".join(out))
    return 0


if __name__ == "__main__":
    sys.exit(main())
