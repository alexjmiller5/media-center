"""soma hub client - the one place media-center reads and writes rows.

`CachedHub` serves every read from the poller's own copy of the tables it
reads, kept current by soma's table-pull helper, and passes writes through:
atomic creation of missing rows (`/v1/rows/insert`), owned-column updates
(`/v1/rows/push`) and revision-guarded single-row edits (`/v1/rows/patch`).
Provenance edges use the same insert-only contract as new items.
"""

import gzip
import json
import os
import time
from datetime import UTC, datetime
from pathlib import Path

import httpx

from core.table_pull import pull_tables

VERSION = "0.2"
ASSERTED_BY = "script:media-center"
STATE_VERSION = 1
# Idempotent reads retried when D1 sheds load (hub 503 + Retry-After); writes never replay.
READ_ROUTES = {"/v1/rows/query", "/v1/rows/pull"}
OVERLOAD_RETRIES = 5
SLICE_PAGE = 5000  # the hub's per-request row ceiling for batched pulls
# Every column a poller read uses, per table (the helper adds id, hub_at, deleted_at).
READS = {
    "tv_shows": ["follow", "feed_since", "updated_at"],
    "youtube_channels": ["uploads_playlist_id", "backfilled", "follow", "feed_since", "updated_at"],
    "feeds": ["fetch", "scrape_pattern", "follow", "feed_since", "updated_at"],
    "tv_episodes": ["show_id", "air_date", "title", "runtime_min"],
    "youtube_videos": ["channel_id"],
    "articles": ["feed_id"],
}


PODCAST_READS = {
    "podcast_sources": ["rss_url"],
    "podcast_releases": ["source_id", "title", "url", "published_at"],
}


def now_iso() -> str:
    now = datetime.now(UTC)
    return now.strftime("%Y-%m-%dT%H:%M:%S.") + f"{now.microsecond // 1000:03d}Z"


class HubClient:
    def __init__(self, url: str, token: str, http: httpx.Client | None = None):
        self.url = url.rstrip("/")
        self._http = http or httpx.Client(timeout=120)
        self._headers = {
            "Authorization": f"Bearer {token}",
            "User-Agent": f"media-center/{VERSION}",
            "Content-Type": "application/json",
        }

    def post(self, route: str, body: dict) -> dict:
        for attempt in range(OVERLOAD_RETRIES + 1):
            resp = self._http.post(f"{self.url}{route}", json=body, headers=self._headers)
            if resp.status_code != 503 or route not in READ_ROUTES or attempt == OVERLOAD_RETRIES:
                break
            time.sleep(min(int(resp.headers.get("retry-after", "10")), 60))
        resp.raise_for_status()
        return resp.json()

    def verify_capture_scope(self, *, profile, scopes, policy):
        from core.capture_authority import verify_capture_session

        response = self._http.get(
            f"{self.url}/v1/session", headers=self._headers, follow_redirects=False, timeout=10
        )
        response.raise_for_status()
        verify_capture_session(response.json(), profile=profile, scopes=scopes, policy=policy)

    def read_row(self, table: str, identity: str, columns: list[str]) -> dict | None:
        """Bounded exact identity read, including explicit tombstone evidence."""
        selected = sorted({"id", "deleted_at", *columns})
        result = self.post(
            "/v1/rows/pull",
            {
                "table": table,
                "columns": selected,
                "where": {"id": identity},
                "limit": 2,
            },
        )
        rows = result.get("rows")
        if not isinstance(rows, list) or len(rows) > 1:
            raise ValueError("Invalid identity read")
        if not rows:
            return None
        row = rows[0]
        if (
            not isinstance(row, dict)
            or row.get("id") != identity
            or not set(selected).issubset(row)
        ):
            raise ValueError("Incomplete identity read")
        return row

    def poller_scopes(self) -> set[str]:
        try:
            response = self._http.get(f"{self.url}/v1/session", headers=self._headers)
            response.raise_for_status()
            session = response.json()
        except (httpx.HTTPError, ValueError):
            return set()
        scopes = session.get("scopes") if isinstance(session, dict) else None
        return (
            {scope for scope in scopes if isinstance(scope, str)}
            if isinstance(scopes, list)
            else set()
        )

    def episode_stills_enabled(self, scopes: set[str] | None = None) -> bool:
        """Old consumer grants can keep running without the optional still column."""
        active = self.poller_scopes() if scopes is None else scopes
        return {"tables:read:tv_episodes:still_url", "tables:write:tv_episodes"} <= active

    def podcast_ingestion_enabled(self, scopes: set[str] | None = None) -> bool:
        active = self.poller_scopes() if scopes is None else scopes
        required = {
            f"tables:read:{table}:{column}"
            for table, fields in PODCAST_READS.items()
            for column in ("id", "hub_at", "deleted_at", *fields)
        }
        return required | {"tables:write:podcast_releases"} <= active

    def availability_config(self) -> dict | None:
        response = self._http.get(f"{self.url}/v1/consumer/config", headers=self._headers)
        if response.status_code == 404:
            return None
        response.raise_for_status()
        data = response.json()
        config = data.get("config", {})
        if config.get("namespace") != "media-center-poller":
            raise ValueError("Unexpected poller configuration namespace")
        return config["bindings"]

    def retain_file(self, key: str, content: bytes) -> None:
        from urllib.parse import quote

        if key.startswith("/") or any(part in ("", ".", "..") for part in key.split("/")):
            raise ValueError("Invalid retained file key")
        url = f"{self.url}/v1/files/{quote(key, safe='/')}"
        response = self._http.put(url, content=content, headers=self._headers)
        response.raise_for_status()
        readback = self._http.get(url, headers=self._headers)
        readback.raise_for_status()
        if readback.content != content:
            raise ValueError("Retained original readback differs")

    def push(self, table: str, rows: list[dict]) -> dict:
        if not rows:
            return {"upserted": 0, "rejected": []}
        columns = sorted({k for r in rows for k in r})
        return self.post("/v1/rows/push", {"table": table, "columns": columns, "rows": rows})

    def patch(self, table: str, id: str, values: dict, expected_revision: dict) -> dict:
        """Edit one live row only if it still has the revision we read; 409 otherwise."""
        return self.post(
            "/v1/rows/patch",
            {"table": table, "id": id, "values": values, "expected_revision": expected_revision},
        )

    def insert(self, table: str, rows: list[dict]) -> dict:
        """Create absent IDs, preserving existing rows including tombstones. No fallback."""
        if not rows:
            return {"inserted": [], "existing": [], "rejected": []}
        columns = sorted({k for r in rows for k in r})
        result = self.post("/v1/rows/insert", {"table": table, "columns": columns, "rows": rows})
        # A missing/ambiguous acknowledgment is uncertain, never proof of creation.
        try:
            if any(
                not isinstance(result[key], list) for key in ("inserted", "existing", "rejected")
            ):
                raise ValueError
            inserted, existing = set(result["inserted"]), set(result["existing"])
            rejected = {row["id"] for row in result["rejected"]}
            if (
                inserted & existing
                or inserted & rejected
                or existing & rejected
                or inserted | existing | rejected != {row["id"] for row in rows}
            ):
                raise ValueError
        except (KeyError, TypeError, ValueError):
            raise ValueError("Invalid insert acknowledgment") from None
        return result


class CachedHub:
    """The poller's reads, served from its own copy of the hub tables it reads.

    soma's table-pull helper keeps the copy current: one `/v1/cursor` request
    when nothing moved, otherwise only rows that arrived since the held cursor.
    A table the poller writes to is read again before its next use, so recovery
    and provenance repair see every committed write. `state` is the JSON the
    caller saves between runs; losing it costs one full read.
    """

    def __init__(
        self,
        hub: HubClient,
        state: dict | None = None,
        *,
        episode_stills: bool = False,
        podcasts: bool = False,
    ):
        self._hub = hub
        self.episode_stills = episode_stills
        self.podcasts = podcasts
        self._reads = READS
        if episode_stills:
            self._reads = {**READS, "tv_episodes": [*READS["tv_episodes"], "still_url"]}
        if podcasts:
            self._reads = {**self._reads, **PODCAST_READS}
        if (state or {}).get("v") != STATE_VERSION or state.get("endpoint") != hub.url:
            state = {}
        self._pull = state.get("pull") or {"v": 1, "endpoint": hub.url, "tables": {}}
        self._rows = state.get("rows") or {}  # table -> {id: row}, tombstones included
        self._edges = {kind: set(ids) for kind, ids in (state.get("edges") or {}).items()}
        self._fresh = set()
        self.reads = {"requests": 0, "rows": 0}

    @property
    def state(self) -> dict:
        edges = {kind: sorted(ids) for kind, ids in self._edges.items()}
        return {
            "v": STATE_VERSION,
            "endpoint": self._hub.url,
            "pull": self._pull,
            "rows": self._rows,
            "edges": edges,
        }

    def _post(self, route: str, body: dict) -> dict:
        self.reads["requests"] += 1
        return self._hub.post(route, body)

    def refresh(self, tables=READS) -> None:
        """Bring stale tables up to date in one cursor round; errors leave the copy as it was."""
        stale = [t for t in tables if t not in self._fresh]
        if not stale:
            return
        out = pull_tables(
            self._hub.url, None, {t: self._reads[t] for t in stale}, self._pull, post=self._post
        )
        for table, change in out["changes"].items():
            rows = {} if change["full"] else self._rows.get(table, {})
            for row in change["rows"] + change["tombstones"]:
                rows[row["id"]] = row
            self._rows[table] = rows
            self.reads["rows"] += len(change["rows"]) + len(change["tombstones"])
        self._pull = {**out["state"], "tables": {**self._pull["tables"], **out["state"]["tables"]}}
        self._fresh.update(stale)

    def pull(self, table: str, columns: list[str], *, include_deleted: bool = False) -> list[dict]:
        if unknown := set(columns) - {"id", "hub_at", "deleted_at", *self._reads[table]}:
            raise ValueError(f"the {table} copy holds no {sorted(unknown)}")
        self.refresh([table])
        return [
            {c: row.get(c) for c in columns}
            for row in self._rows[table].values()
            if include_deleted or not row.get("deleted_at")
        ]

    def edge_ids(self, from_kind: str) -> set[str]:
        """Stored provenance IDs (tombstones included) that this kind's edges can collide with.

        Read once per kind, then kept current from insert acknowledgments. The
        read needs broad `tables:read`: soma has no narrow provenance read.
        """
        if from_kind not in self._edges:
            self._edges[from_kind] = self._edge_range(f"{from_kind}:")
        return self._edges[from_kind]

    def _edge_range(self, prefix: str) -> set[str]:
        # Edge IDs start with their source kind, so the slice is one primary-key range.
        ids, after = set(), prefix
        while True:
            pull = {"table": "provenance", "columns": ["id"], "since": "", "limit": SLICE_PAGE}
            page = self._post("/v1/rows/pull", {"batch": [{**pull, "after": after}]})["batch"][0]
            inside = [row["id"] for row in page["rows"] if row["id"].startswith(prefix)]
            ids.update(inside)
            self.reads["rows"] += len(page["rows"])
            if len(inside) < len(page["rows"]) or not page["next_cursor"]:
                return ids
            if page["next_cursor"] <= after:
                raise ValueError("provenance walk did not advance")
            after = page["next_cursor"]

    def insert(self, table: str, rows: list[dict]) -> dict:
        self._fresh.discard(table)
        if table == "youtube_videos":
            # A new video changes its channel row through soma's youtube_video_ids reverse link.
            self._fresh.discard("youtube_channels")
        result = self._hub.insert(table, rows)
        if table == "provenance":
            stored = set(result["inserted"]) | set(result["existing"])
            for row in rows:
                if row["id"] in stored and (known := self._edges.get(row["from_kind"])) is not None:
                    known.add(row["id"])
        return result

    def push(self, table: str, rows: list[dict]) -> dict:
        self._fresh.discard(table)
        return self._hub.push(table, rows)

    def patch(self, table: str, id: str, values: dict, expected_revision: dict) -> dict:
        self._fresh.discard(table)
        return self._hub.patch(table, id, values, expected_revision)


def load_state(path: Path) -> dict:
    """The previous run's cache; a missing or unreadable file means one full read."""
    try:
        return json.loads(gzip.decompress(path.read_bytes()))
    except (OSError, EOFError, ValueError):
        return {}


def save_state(path: Path, state: dict) -> None:
    tmp = path.with_name(path.name + ".tmp")
    tmp.write_bytes(gzip.compress(json.dumps(state, separators=(",", ":")).encode()))
    os.replace(tmp, path)


def imported_from(
    from_kind: str, from_ref: str, to_kind: str, to_ref: str, *, created_row: bool = True
) -> dict:
    """Record the stored source relationship, distinguishing creation from repair.

    The id is soma's canonical `<from_kind>:<from_ref>:<to_kind>:<to_ref>`, which
    `provenance:create:<to_kind>` requires. Older edges omit `to_kind` (`legacy_edge_id`).
    """
    return {
        "id": f"{from_kind}:{from_ref}:{to_kind}:{to_ref}",
        "from_kind": from_kind,
        "from_ref": from_ref,
        "to_kind": to_kind,
        "to_ref": to_ref,
        "rel": "imported_from",
        "field": None,
        "detail": json.dumps({"created_row": int(created_row)}),
        "asserted_by": ASSERTED_BY,
        "updated_at": now_iso(),
    }


def legacy_edge_id(edge: dict) -> str:
    """The poller's older `<from_kind>:<from_ref>:<to_ref>` edge id; stored ones count as existing."""
    return f"{edge['from_kind']}:{edge['from_ref']}:{edge['to_ref']}"
