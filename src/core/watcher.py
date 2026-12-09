"""RSS/Atom feed parsing.

Plain Python, no Modal imports - feedparser does the format handling
(RSS 2.0, Atom, GitHub releases.atom all come out the same shape).
"""

from calendar import timegm
from dataclasses import dataclass
from datetime import UTC, datetime
from urllib.parse import urlsplit

import feedparser


@dataclass
class Entry:
    guid: str
    title: str
    url: str
    published: datetime | None
    content: dict | None = None
    row_id: str | None = None  # Adapter-verified identity when URL normalization would lose it.


def parse_feed(content: str | bytes) -> list[Entry]:
    """Parse RSS/Atom text into Entries, feed order preserved (newest first)."""
    parsed = feedparser.parse(content)
    if not parsed.version:
        raise ValueError("Response is not a recognized RSS/Atom feed")
    entries = []
    for e in parsed.entries:
        struct = e.get("published_parsed") or e.get("updated_parsed")
        published = datetime.fromtimestamp(timegm(struct), tz=UTC) if struct else None
        link = e.get("link", "")
        entries.append(
            Entry(guid=e.get("id") or link, title=e.get("title", ""), url=link, published=published)
        )
    return entries


def parse_podcast(content: bytes) -> list[Entry]:
    """Return dated RSS entries with a publisher GUID and a playable enclosure."""
    parsed = feedparser.parse(content)
    if not parsed.version or parsed.bozo:
        raise ValueError("Malformed podcast feed")
    entries = []
    for entry in parsed.entries:
        guid = entry.get("id", "").strip()
        title = entry.get("title", "").strip()
        published = entry.get("published_parsed")
        if not guid or not title or not published:
            continue
        for enclosure in entry.get("enclosures", []):
            url = enclosure.get("href", "")
            try:
                address = urlsplit(url)
                playable = address.scheme == "https" and address.hostname and not address.username
            except ValueError:
                playable = False
            if playable and enclosure.get("type", "").lower().startswith("audio/"):
                entries.append(
                    Entry(guid, title, url, datetime.fromtimestamp(timegm(published), UTC))
                )
                break
    return entries
