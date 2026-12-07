"""Checks that a built book links only to files it contains."""

import html.parser
import pathlib
import sys
import urllib.parse

root = pathlib.Path(sys.argv[1]).resolve()
broken = []
external = []


class Links(html.parser.HTMLParser):
    def __init__(self, page):
        super().__init__()
        self.page = page

    def handle_starttag(self, tag, attributes):
        for name, value in attributes:
            if name not in ("href", "src") or not value:
                continue
            url = urllib.parse.urlsplit(value)
            if url.scheme or url.netloc:
                # Pages may link elsewhere; resources must be included.
                if tag in ("script", "link", "img") and url.scheme != "data":
                    external.append((self.page, value))
                continue
            if not url.path:
                continue
            path = urllib.parse.unquote(url.path)
            # Root-relative links, as on mdBook's 404 page, start at the book.
            base = root if path.startswith("/") else self.page.parent
            target = (base / path.lstrip("/")).resolve()
            if not target.is_relative_to(root) or not target.exists():
                broken.append((self.page, value))


# Included manuals are copied unchanged; links into them are still checked.
pages = sorted(page for page in root.rglob("*.html") if page.relative_to(root).parts[0] != "manuals")
for page in pages:
    Links(page).feed(page.read_text(errors="replace"))

for kind, entries in (("broken", broken), ("external resource", external)):
    for page, value in entries[:20]:
        print(f"{kind}: {page.relative_to(root)} -> {value}")
print(f"{len(pages)} pages, {len(broken)} broken links, {len(external)} external resources")
sys.exit(1 if broken or external else 0)
