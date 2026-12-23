"""Daily ingestion: TMDB episodes, YouTube videos, feed articles -> soma.

Plain Python, no Modal imports. Each source is independent: a failure is
logged and counted, the run continues after recovery. New items and provenance
use atomic insert-if-absent writes; the cached snapshot only avoids redundant
requests.
"""

from datetime import UTC
from hashlib import sha256

import httpx
import structlog

from core import feeds as feeds_mod
from core import tmdb, youtube
from core.hub import CachedHub, imported_from, legacy_edge_id, now_iso

from core.watcher import parse_podcast

log = structlog.get_logger()
CHUNK = 200


def _log_failure(event: str, exc: Exception, **context) -> None:
    """Log only safe diagnostics; exception messages and tracebacks can contain keys."""
    if isinstance(exc, httpx.HTTPStatusError):
        context["http_status"] = exc.response.status_code
    log.error(event, error=type(exc).__name__, **context)


def _count_rejected(table, rejected, out) -> set[str]:
    out["rejected"] += len(rejected)
    if rejected:
        log.warning("rows_rejected", table=table, n=len(rejected))
    return {row["id"] for row in rejected}


def _push(hub, table, rows, out) -> set[str]:
    return _count_rejected(table, hub.push(table, rows)["rejected"], out)


def _insert(hub, table, rows, out) -> dict:
    result = hub.insert(table, rows)
    _count_rejected(table, result["rejected"], out)
    return result


def _ingest(hub, table, rows, known, new_ids, out, counter) -> tuple[int, int]:
    before, rejected_before = out[counter], out["rejected"]
    rows = list({row["id"]: row for row in rows}.values())
    for i in range(0, len(rows), CHUNK):
        chunk = rows[i : i + CHUNK]
        result = _insert(hub, table, chunk, out)
        added = set(result["inserted"])
        # Acknowledge each chunk before a later request can fail.
        known.update(added)
        known.update(result["existing"])
        new_ids.update(added)
        out[counter] += len(added)
    return out[counter] - before, out["rejected"] - rejected_before


def _recover_known(hub, table, known, out) -> bool:
    """A failed write may have committed. Stop this kind if its state cannot be read."""
    try:
        known.update(row["id"] for row in hub.pull(table, ["id"], include_deleted=True))
        return True
    except Exception as exc:
        out["failed"] += 1
        _log_failure("recovery_failed", exc, kind=table)
        return False


def _sync_provenance(hub, source_table, item_table, parent, new_ids, out) -> None:
    """Repair from persisted relationships, even after an interrupted ingestion run."""
    try:
        edges = [
            imported_from(
                source_table, row[parent], item_table, row["id"], created_row=row["id"] in new_ids
            )
            for row in hub.pull(item_table, ["id", parent])
            if row.get(parent)
        ]
        try:
            known = hub.edge_ids(source_table)
        except Exception as exc:
            # A narrow credential cannot read provenance. Without saved edge IDs, only
            # items this run created are certain to have no edge in either id shape.
            out["failed"] += 1
            _log_failure("edge_ids_unavailable", exc, kind=item_table)
            known, edges = set(), [edge for edge in edges if edge["to_ref"] in new_ids]
        missing = [e for e in edges if e["id"] not in known and legacy_edge_id(e) not in known]
        for i in range(0, len(missing), CHUNK):
            # Account per chunk so a later HTTP failure cannot hide earlier rejections.
            _insert(hub, "provenance", missing[i : i + CHUNK], out)
    except Exception as exc:
        out["failed"] += 1
        _log_failure("provenance_failed", exc, kind=item_table)


def sync_tv(hub: CachedHub, http: httpx.Client, key: str) -> dict:
    shows = hub.pull("tv_shows", ["id"])
    episode_facts = ["air_date", "title", "runtime_min"]
    if hub.episode_stills:
        episode_facts.append("still_url")
    stored = {
        e["id"]: e
        for e in hub.pull(
            "tv_episodes",
            ["id", "show_id", "deleted_at", *episode_facts],
            include_deleted=True,
        )
    }
    known = set(stored)
    new_ids = set()
    out = {"shows": len(shows), "episodes": 0, "failed": 0, "rejected": 0}
    for s in shows:
        try:
            show = tmdb.show(s["id"], key, http)
            rows = []
            updates = []
            for n in tmdb.season_numbers(show):
                episodes = tmdb.season_episodes(s["id"], n, key, http)
                for row in tmdb.episode_rows(s["id"], episodes, include_stills=hub.episode_stills):
                    if row["id"] not in known:
                        rows.append(row)
                    elif old := stored.get(row["id"]):
                        if old.get("deleted_at") or old.get("show_id") != s["id"]:
                            continue
                        facts = {
                            col: row[col]
                            for col in episode_facts
                            if row[col] not in (None, "")
                            and row[col] != old.get(col)
                            and (col != "runtime_min" or row[col] > 0)
                        }
                        if facts:
                            updates.append(
                                {"id": row["id"], **facts, "updated_at": row["updated_at"]}
                            )
            added, _ = _ingest(hub, "tv_episodes", rows, known, new_ids, out, "episodes")
            updates = list({row["id"]: row for row in updates}.values())
            for i in range(0, len(updates), CHUNK):
                _push(hub, "tv_episodes", updates[i : i + CHUNK], out)
            log.info("tv_synced", show=s["id"], new=added)
        except Exception as exc:
            out["failed"] += 1
            _log_failure("tv_failed", exc, show=s["id"])
            if not _recover_known(hub, "tv_episodes", known, out):
                break
    _sync_provenance(hub, "tv_shows", "tv_episodes", "show_id", new_ids, out)
    return out


def sync_youtube(hub: CachedHub, http: httpx.Client, key: str) -> dict:
    channels = hub.pull(
        "youtube_channels", ["id", "uploads_playlist_id", "backfilled", "updated_at", "hub_at"]
    )
    known = {v["id"] for v in hub.pull("youtube_videos", ["id"], include_deleted=True)}
    new_ids = set()
    out = {"channels": len(channels), "videos": 0, "failed": 0, "rejected": 0}
    for c in channels:
        revision = {"updated_at": c.get("updated_at"), "hub_at": c.get("hub_at")}

        def mark(value):
            # A patch, not a push: narrow grants cannot push to a table with a derived column.
            nonlocal revision
            revision = hub.patch("youtube_channels", c["id"], {"backfilled": value}, revision)[
                "revision"
            ]

        try:
            vids = youtube.uploads(
                # A follow can create the row without it; UC... channels upload to UU...
                c["uploads_playlist_id"] or "UU" + c["id"][2:],
                key,
                http,
                known_ids=known if c.get("backfilled") else None,
                channel_id=c["id"],
            )
            vids = [v for v in vids if v["id"] not in known]
            durs = youtube.durations([v["id"] for v in vids], key, http) if vids else {}
            rows = youtube.video_rows(c["id"], vids, durs)
            if rows and c.get("backfilled"):
                # Persist retry intent before any chunk can be partially accepted.
                mark(0)
            added, rejected = _ingest(hub, "youtube_videos", rows, known, new_ids, out, "videos")
            if added:
                # Soma's youtube_video_ids reverse link moved the channel's hub_at: re-read it.
                revision = next(
                    {"updated_at": r["updated_at"], "hub_at": r["hub_at"]}
                    for r in hub.pull("youtube_channels", ["id", "updated_at", "hub_at"])
                    if r["id"] == c["id"]
                )
            if not rejected and (rows or not c.get("backfilled")):
                # Only a fully accepted walk may enable the known-page boundary.
                mark(1)
            log.info(
                "youtube_synced",
                channel=c["id"],
                new=added,
                backfill=not c.get("backfilled"),
            )
        except Exception as exc:
            out["failed"] += 1
            _log_failure("youtube_failed", exc, channel=c["id"])
            if not _recover_known(hub, "youtube_videos", known, out):
                break
    _sync_provenance(hub, "youtube_channels", "youtube_videos", "channel_id", new_ids, out)
    return out


def sync_feeds(hub: CachedHub, http: httpx.Client) -> dict:
    rows = [f for f in hub.pull("feeds", ["id", "fetch", "scrape_pattern"]) if f["fetch"] != "x"]
    known = {a["id"] for a in hub.pull("articles", ["id"], include_deleted=True)}
    new_ids = set()
    out = {"feeds": len(rows), "articles": 0, "failed": 0, "rejected": 0}
    for f in rows:
        # Feed URLs can carry credentials in any component; log only an opaque id.
        source_id = sha256(f["id"].encode()).hexdigest()
        try:
            items = [
                r
                for r in feeds_mod.article_rows(f["id"], feeds_mod.entries(f, http))
                if r["id"] not in known
            ]
            added, _ = _ingest(hub, "articles", items, known, new_ids, out, "articles")
            log.info("feed_synced", feed=source_id, new=added)
        except Exception as exc:
            out["failed"] += 1
            _log_failure("feed_failed", exc, feed=source_id)
            if not _recover_known(hub, "articles", known, out):
                break
    _sync_provenance(hub, "feeds", "articles", "feed_id", new_ids, out)
    return out


def sync_podcasts(hub: CachedHub, http: httpx.Client) -> dict:
    sources = hub.pull("podcast_sources", ["id", "rss_url"])
    facts = ["title", "url", "published_at"]
    stored = {
        row["id"]: row
        for row in hub.pull(
            "podcast_releases", ["id", "source_id", "deleted_at", *facts], include_deleted=True
        )
    }
    out = {"sources": len(sources), "releases": 0, "failed": 0, "rejected": 0}
    for source in sources:
        source_id = source["id"]
        try:
            url = httpx.URL(source["rss_url"])
            if url.scheme != "https" or not url.host or url.userinfo:
                raise ValueError("Invalid podcast source URL")
            response = http.get(url, timeout=30)
            response.raise_for_status()
            rows = {}
            for entry in parse_podcast(response.content):
                release_id = sha256(f"{source_id}\0{entry.guid}".encode()).hexdigest()
                rows.setdefault(
                    release_id,
                    {
                        "id": release_id,
                        "source_id": source_id,
                        "title": entry.title,
                        "url": entry.url,
                        "published_at": entry.published.astimezone(UTC)
                        .isoformat(timespec="milliseconds")
                        .replace("+00:00", "Z"),
                    },
                )
            stored_dates = [
                row["published_at"] for row in stored.values() if row["source_id"] == source_id
            ]
            boundary = min(stored_dates, default=None)
            ordered = sorted(
                rows.values(), key=lambda row: (row["published_at"], row["id"]), reverse=True
            )
            stamp = now_iso()
            inserts, updates = [], []
            for index, row in enumerate(ordered):
                if old := stored.get(row["id"]):
                    if not old["deleted_at"] and any(old[field] != row[field] for field in facts):
                        updates.append(
                            {
                                "id": row["id"],
                                **{col: row[col] for col in facts},
                                "updated_at": stamp,
                            }
                        )
                elif (index < 10 and len(stored_dates) < 10) or (
                    boundary and row["published_at"] >= boundary
                ):
                    inserts.append(
                        {**row, "status": "Not Started", "saved": 0, "updated_at": stamp}
                    )
            known = set(stored)
            _ingest(hub, "podcast_releases", inserts, known, set(), out, "releases")
            for i in range(0, len(updates), CHUNK):
                _push(hub, "podcast_releases", updates[i : i + CHUNK], out)
        except Exception as exc:
            out["failed"] += 1
            _log_failure("podcast_failed", exc, source=source_id)
    return out


SOURCE_TABLES = ("tv_shows", "youtube_channels", "feeds")


def sync_feed_boundaries(hub: CachedHub) -> dict:
    """Start the feed boundary of a followed source that has none.

    Follow actions set `feed_since` themselves; this covers sources created
    already followed (or followed by another writer) so their new releases
    reach the feed. A set boundary or an unfollowed source is never touched.
    """
    # ponytail: boundary = first daily run that sees the follow (up to a day late);
    # read follow history if same-day precision ever matters.
    now = now_iso()
    out = {"started": 0, "conflicts": 0, "failed": 0}
    for table in SOURCE_TABLES:
        try:
            for row in hub.pull(table, ["id", "follow", "feed_since", "updated_at", "hub_at"]):
                if not row.get("follow") or row.get("feed_since"):
                    continue
                revision = {"updated_at": row["updated_at"], "hub_at": row.get("hub_at")}
                try:
                    hub.patch(table, row["id"], {"feed_since": now}, revision)
                    out["started"] += 1
                except httpx.HTTPStatusError as exc:
                    if exc.response.status_code != 409:
                        raise
                    out["conflicts"] += 1  # edited since our read; the next run re-reads it
        except Exception as exc:
            out["failed"] += 1
            _log_failure("feed_boundary_failed", exc, kind=table)
    return out


def _safe(kind: str, fn, *args) -> dict:
    """One kind's failure (e.g. a hub 5xx on its first pull) never aborts the run."""
    try:
        return fn(*args)
    except Exception as exc:
        _log_failure("kind_failed", exc, kind=kind)
        return {"failed": 1, "error": type(exc).__name__}


def run_daily(hub: CachedHub, http: httpx.Client, settings, save=None) -> dict:
    """One ingestion pass; `save(hub.state)` keeps the cache after each kind."""
    # One cursor round covers every read; later reads only re-pull tables the run wrote.
    _safe("reads", hub.refresh)
    out = {}
    for kind, fn, *args in (
        ("boundaries", sync_feed_boundaries, hub),
        ("tv", sync_tv, hub, http, settings.tmdb_api_key),
        ("youtube", sync_youtube, hub, http, settings.youtube_api_key),
        ("feeds", sync_feeds, hub, http),
    ):
        out[kind] = _safe(kind, fn, *args)
        if save:
            save(hub.state)
    if getattr(hub, "podcasts", False):
        out["podcasts"] = _safe("podcasts", sync_podcasts, hub, http)
        if save:
            save(hub.state)
    out["reads"] = hub.reads
    log.info("hub_reads", **hub.reads)
    return out


def incomplete_stages(result: dict, *, availability_expected: bool) -> list[str]:
    """Every expected stage must report completion and no unhandled outcomes."""
    checks = {
        "boundaries": ("failed",),
        "tv": ("failed", "rejected"),
        "youtube": ("failed", "rejected"),
        "feeds": ("failed", "rejected"),
    }
    if "podcasts" in result:
        checks["podcasts"] = ("failed", "rejected")
    if availability_expected or "availability" in result:
        checks["availability"] = ("failed", "unsupported_regions")
    return [
        stage
        for stage, counters in checks.items()
        if not isinstance(summary := result.get(stage), dict)
        or any(summary.get(counter) != 0 for counter in counters)
    ]
