"""Provider identity adapters for the restricted media capture service."""

from urllib.parse import urlsplit

from core.feeds import canonical_url

_PODCAST_HOSTS = {"open.spotify.com", "www.thisamericanlife.org", "thisamericanlife.org"}


def podcast_identity(hub, table, source):
    """Reuse a legacy row, including tombstones, before creating a URL identity."""
    try:
        parsed = urlsplit(source.strip())
        valid = (
            parsed.scheme == "https"
            and parsed.hostname in _PODCAST_HOSTS
            and parsed.username is None
            and parsed.password is None
            and parsed.port is None
            and bool(parsed.path.strip("/"))
        )
    except ValueError:
        return None
    if not valid:
        return None
    url = canonical_url(source)
    query = {"table": table, "columns": ["id", "url", "deleted_at"], "limit": 200}
    seen_cursors = set()
    matches = set()
    for _ in range(50):
        page = hub.post("/v1/rows/pull", query)
        rows = page.get("rows")
        if not isinstance(rows, list) or len(rows) > query["limit"]:
            raise ValueError("Invalid podcast identity page")
        for row in rows:
            if (
                not isinstance(row, dict)
                or not isinstance(row.get("id"), str)
                or not row["id"]
                or "url" not in row
                or "deleted_at" not in row
            ):
                raise ValueError("Incomplete podcast identity row")
            if isinstance(row["url"], str) and canonical_url(row["url"]) == url:
                matches.add(row["id"])
        if len(matches) > 1:
            return None
        cursor = page.get("next_cursor")
        if cursor is None:
            return next(iter(matches), url), url
        if not isinstance(cursor, str) or not cursor or cursor in seen_cursors:
            raise ValueError("Invalid podcast identity cursor")
        seen_cursors.add(cursor)
        query = {**query, "after": cursor}
    raise ValueError("Podcast identity lookup exceeded its page bound")
