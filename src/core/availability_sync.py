"""Shared availability ingestion through runtime bindings and the scoped Soma API."""

import json
import time
import uuid
from datetime import datetime, timedelta

import httpx

from core.hub import now_iso


# The hub sheds load in 10 s windows; an immediate retry lands in the same one.
RETRY_PAUSE = 15
# Titles published per hub round; their offers must fit one bounded readback query.
BATCH = 25


class PublicationError(ValueError):
    """An uncertain or incomplete write must never publish Ready."""


def predicate(column, op, value):
    return {"column": column, "op": op, "value": value}


def query(hub, binding, filters, *, order=None, limit=200):
    body = {
        "table": binding["table"],
        "columns": sorted(set(binding["fields"].values())),
        "filter": {"and": [predicate(binding["fields"]["deletedAt"], "is_null", True), *filters]},
        "limit": limit,
    }
    if order:
        body["order"] = order
    out = []
    cursors = set()
    for _ in range(10):
        for attempt in range(3):
            try:
                page = hub.post("/v1/rows/query", body)
                break
            except httpx.HTTPStatusError as exc:
                # A read is safe to repeat; the hub answers 409/503 while it sheds load.
                if attempt == 2 or exc.response.status_code not in (409, 503):
                    raise
                time.sleep(RETRY_PAUSE)
        if not isinstance(page.get("rows"), list):
            raise PublicationError("Missing query rows")
        out.extend(page["rows"])
        cursor = page.get("next_cursor")
        if cursor is None or limit == 1:
            return out
        if cursor in cursors:
            raise PublicationError("Incomplete query")
        cursors.add(cursor)
        body["cursor"] = cursor
    raise PublicationError("Availability query exceeds bounded window")


def _insert(hub, table, rows):
    for start in range(0, len(rows), 100):
        result = hub.insert(table, rows[start : start + 100])
        if result.get("rejected") or set(result.get("inserted", [])) | set(
            result.get("existing", [])
        ) != {r["id"] for r in rows[start : start + 100]}:
            raise PublicationError("Insert not fully acknowledged")


def _push(hub, table, rows):
    for start in range(0, len(rows), 100):
        result = hub.push(table, rows[start : start + 100])
        if result.get("rejected") or not isinstance(result.get("upserted"), int):
            raise PublicationError("Push not fully acknowledged")


def _row(binding, values, stamp):
    fields = binding["fields"]
    return {**{fields[k]: v for k, v in values.items()}, fields["updatedAt"]: stamp}


def _evidence(key, table, target, stamp, detail):
    return {
        "id": f"takeout:{key}:{table}:{target}",
        "from_kind": "takeout",
        "from_ref": key,
        "to_kind": table,
        "to_ref": target,
        "rel": "evidence_of",
        "asserted_by": "script:media-center",
        "detail": json.dumps({"confidence": "high", **detail}),
        "updated_at": stamp,
    }


def publish(hub, bindings, kind, identifier, region, stamp, normalized, archive_key):
    return publish_many(
        hub, bindings, stamp, [(kind, identifier, region, normalized, archive_key)]
    )[0]


def publish_many(hub, bindings, stamp, entries):
    """Stage, verify every expected offer, retain proof, then publish. Replays never edit Ready.

    Entries are (kind, identifier, region, normalized, archive_key); every step is one hub
    call for the whole list, so a failure leaves all of them unpublished and replayable.
    """
    snapshot, provider, offer = (bindings[k] for k in ("snapshots", "providers", "offers"))
    sf = snapshot["fields"]
    work = {}
    for kind, identifier, region, normalized, archive_key in entries:
        if kind not in ("movie", "tv") or normalized["result"] not in (
            "Ready",
            "Region Missing",
            "Error",
        ):
            raise PublicationError("Invalid snapshot")
        if normalized["result"] == "Ready" and not archive_key:
            raise PublicationError("Ready requires retained source")
        sid = str(
            uuid.uuid5(
                uuid.NAMESPACE_URL,
                json.dumps(
                    [kind, identifier, region, stamp, archive_key, normalized["result"]],
                    separators=(",", ":"),
                ),
            )
        )
        work[sid] = {
            "normalized": normalized,
            "archive": archive_key,
            "values": {
                "id": sid,
                "movieID": identifier if kind == "movie" else None,
                "showID": identifier if kind == "tv" else None,
                "region": region,
                "checkedAt": stamp,
                "sourceURL": normalized["source_url"],
            },
        }
    sids = list(work)

    def read(ids):
        rows = query(hub, snapshot, [predicate(sf["id"], "in", ids)]) if ids else []
        return {r[sf["id"]]: r for r in rows}

    def same(row, w):
        return all(row.get(sf[k]) == v for k, v in w["values"].items())

    found = read(list(work))
    for sid, row in found.items():
        if same(row, work[sid]) and row.get(sf["result"]) == work[sid]["normalized"]["result"]:
            del work[sid]
    if not work:
        return sids
    staged = {s: w for s, w in work.items() if w["normalized"]["result"] == "Ready"}
    _insert(
        hub,
        snapshot["table"],
        [
            _row(
                snapshot,
                {**w["values"], "result": "Staging" if s in staged else w["normalized"]["result"]},
                stamp,
            )
            for s, w in work.items()
        ],
    )
    _insert(
        hub,
        "provenance",
        [
            _evidence(
                w["archive"],
                snapshot["table"],
                s,
                stamp,
                {"cue": "Country observation in retained TMDB response"},
            )
            for s, w in work.items()
            if s not in staged and w["archive"]
        ],
    )
    if not staged:
        return sids
    current = read(list(staged))
    if set(current) != set(staged) or any(
        current[s].get(sf["result"]) != "Staging" or not same(current[s], w)
        for s, w in staged.items()
    ):
        raise PublicationError("Snapshot changed before publication")
    providers = {
        p["id"]: _row(
            provider,
            {"id": p["id"], "name": p["name"], "logoPath": p["logo_path"], "checkedAt": stamp},
            stamp,
        )
        for w in staged.values()
        for p in w["normalized"]["providers"]
    }
    _push(hub, provider["table"], list(providers.values()))
    manifests = {
        s: [
            {"id": f"{s}:{p['provider_id']}:{p['offer_type']}", **p}
            for p in w["normalized"]["offers"]
        ]
        for s, w in staged.items()
    }
    expected = [
        _row(
            offer,
            {
                "id": p["id"],
                "availabilityID": s,
                "providerID": p["provider_id"],
                "offerType": p["offer_type"],
                "displayPriority": p["display_priority"],
            },
            stamp,
        )
        for s, manifest in manifests.items()
        for p in manifest
    ]
    if len({r["id"] for r in expected}) != len(expected):
        raise PublicationError("Duplicate expected offers")
    _insert(hub, offer["table"], expected)
    # shortcut: query() reads at most 2000 rows; a list with more offers fails here and the
    # caller republishes its entries one by one.
    actual = query(hub, offer, [predicate(offer["fields"]["availabilityID"], "in", list(staged))])
    keys = [
        offer["fields"][k]
        for k in ("id", "availabilityID", "providerID", "offerType", "displayPriority")
    ]

    def canonical(rows):
        return sorted(json.dumps({k: r.get(k) for k in keys}, sort_keys=True) for r in rows)

    if canonical(actual) != canonical(expected):
        raise PublicationError("Incomplete offer readback")
    proof = []
    for s, w in staged.items():
        proof.append(
            _evidence(
                w["archive"],
                snapshot["table"],
                s,
                stamp,
                {
                    "cue": "Complete country offer set from retained TMDB response",
                    "offer_manifest": manifests[s],
                },
            )
        )
        proof += [
            _evidence(
                w["archive"],
                provider["table"],
                p["id"],
                stamp,
                {"cue": "Provider metadata in retained TMDB response"},
            )
            for p in w["normalized"]["providers"]
        ]
        proof += [
            _evidence(
                w["archive"],
                offer["table"],
                p["id"],
                stamp,
                {"cue": "Offer in retained TMDB response"},
            )
            for p in manifests[s]
        ]
    _insert(hub, "provenance", proof)
    ready = []
    for s in staged:
        previous = current[s][sf["updatedAt"]]
        next_stamp = (
            (datetime.fromisoformat(previous.replace("Z", "+00:00")) + timedelta(milliseconds=1))
            .isoformat(timespec="milliseconds")
            .replace("+00:00", "Z")
        )
        ready.append({"id": s, sf["result"]: "Ready", sf["updatedAt"]: max(now_iso(), next_stamp)})
    _push(hub, snapshot["table"], ready)
    final = read(list(staged))
    if set(final) != set(staged) or any(r.get(sf["result"]) != "Ready" for r in final.values()):
        raise PublicationError("Ready publication not observed")
    return sids


def _retain(hub, prefix, suffix, content):
    from hashlib import sha256

    key = prefix + suffix + "/" + sha256(content).hexdigest() + ".json"
    hub.retain_file(key, content)
    return key


def _refresh_countries(hub, http, key, bindings, prefix, stamp):
    from core import availability

    response = http.get(
        availability.BASE + "/watch/providers/regions", params={"api_key": key}, timeout=15
    )
    response.raise_for_status()
    data = response.json()
    if (
        not isinstance(data, dict)
        or not isinstance(data.get("results"), list)
        or not data["results"]
    ):
        raise availability.InvalidResponse("Invalid supported countries")
    countries = {}
    for row in data["results"]:
        if not isinstance(row, dict):
            raise availability.InvalidResponse("Invalid country")
        code, name = row.get("iso_3166_1"), row.get("english_name")
        availability._validate_region(code)
        if not isinstance(name, str) or not name.strip() or code in countries:
            raise availability.InvalidResponse("Invalid country name or duplicate")
        countries[code] = name
    archive = _retain(hub, prefix, "regions/" + stamp[:10], response.content)
    region = bindings["regions"]
    _push(
        hub,
        region["table"],
        [_row(region, {"id": code, "name": name}, stamp) for code, name in countries.items()],
    )
    _insert(
        hub,
        "provenance",
        [
            _evidence(
                archive,
                region["table"],
                code,
                stamp,
                {"cue": "Supported country in retained TMDB response"},
            )
            for code in countries
        ],
    )
    return countries


def refresh(hub, http, key, config, state, *, stamp=None):
    """Daily requested-country coverage. Cache only source catalogs, never snapshot history."""
    import re
    from core import availability
    from core.pipeline import _log_failure
    from core.table_pull import pull_tables

    stamp = stamp or now_iso()
    bindings = config["availability"]
    items = config["availabilityItems"]
    prefix = config["availabilityArchivePrefix"]
    if not isinstance(prefix, str) or not re.fullmatch(r"(?:[A-Za-z0-9_-]+/)+", prefix):
        raise ValueError("Invalid archive namespace")
    required = {
        "regions": {"id", "name", "requestedAt", "updatedAt", "hubAt", "deletedAt"},
        "providers": {"id", "name", "logoPath", "checkedAt", "updatedAt", "hubAt", "deletedAt"},
        "snapshots": {
            "id",
            "movieID",
            "showID",
            "region",
            "checkedAt",
            "result",
            "sourceURL",
            "updatedAt",
            "hubAt",
            "deletedAt",
        },
        "offers": {
            "id",
            "availabilityID",
            "providerID",
            "offerType",
            "displayPriority",
            "updatedAt",
            "hubAt",
            "deletedAt",
        },
    }
    for role, fields in required.items():
        b = bindings[role]
        if (
            not fields <= set(b["fields"])
            or b["fields"]["id"] != "id"
            or any(
                not re.fullmatch(r"[A-Za-z_][A-Za-z0-9_]*", v)
                for v in [b["table"], *b["fields"].values()]
            )
        ):
            raise ValueError("Invalid availability bindings")
    if set(items) != {"movie", "tvShow"}:
        raise ValueError("Invalid availability item kinds")
    supported = _refresh_countries(hub, http, key, bindings, prefix, stamp)
    sources = [bindings["regions"], *items.values()]
    projection = {b["table"]: sorted(set(b["fields"].values())) for b in sources}
    if state.get("endpoint") != hub.url:
        state.clear()
        state.update({"endpoint": hub.url, "pull": {}, "rows": {}})
    pulled = pull_tables(hub.url, None, projection, state.get("pull", {}), post=hub.post)
    for table, change in pulled["changes"].items():
        rows = {} if change["full"] else state["rows"].get(table, {})
        for row in change["rows"] + change["tombstones"]:
            rows[row["id"]] = row
        state["rows"][table] = rows
    state["pull"] = pulled["state"]
    rb = bindings["regions"]
    rf = rb["fields"]
    requested = [
        r["id"]
        for r in state["rows"][rb["table"]].values()
        if r.get(rf["requestedAt"]) and not r.get(rf["deletedAt"])
    ]
    regions = [code for code in requested if code in supported]
    out = {
        "ready": 0,
        "region_missing": 0,
        "failed": 0,
        "skipped": 0,
        "unsupported_regions": len(requested) - len(regions),
    }
    sb = bindings["snapshots"]
    sf = sb["fields"]
    counts = {"Ready": "ready", "Region Missing": "region_missing", "Error": "failed"}
    error = {"result": "Error", "source_url": None, "providers": [], "offers": []}
    pending = []

    def flush():
        try:
            publish_many(hub, bindings, stamp, pending)
            for entry in pending:
                out[counts[entry[3]["result"]]] += 1
        except Exception as exc:
            # A replay resumes the same staged snapshots, so one pass item by item absorbs
            # a transient hub failure instead of failing the whole run.
            _log_failure("availability_publish_retried", exc, items=len(pending))
            time.sleep(RETRY_PAUSE)
            for kind, identifier, region, normalized, archive in pending:
                try:
                    publish(hub, bindings, kind, identifier, region, stamp, normalized, archive)
                    out[counts[normalized["result"]]] += 1
                except Exception as exc:
                    out["failed"] += 1
                    _log_failure("availability_publish_failed", exc, kind=kind, item=identifier)
                    try:
                        publish(hub, bindings, kind, identifier, region, stamp, error, archive)
                    except Exception:
                        pass  # An unavailable store cannot record the failed attempt; prior Ready survives.
        pending.clear()

    for role, b in items.items():
        f = b["fields"]
        kind = "movie" if role == "movie" else "tv"
        for row in state["rows"][b["table"]].values():
            # Every live show is covered so its providers reach watch_providers;
            # movies stay limited to saved titles.
            if row.get(f["deletedAt"]) or not (
                role == "tvShow"
                or row.get(f["saved"])
                or (f.get("follow") and row.get(f["follow"]))
            ):
                continue
            due = []
            for region in regions:
                previous = query(
                    hub,
                    sb,
                    [
                        predicate(sf["movieID" if role == "movie" else "showID"], "eq", row["id"]),
                        predicate(sf["region"], "eq", region),
                        predicate(sf["result"], "in", ["Ready", "Region Missing", "Error"]),
                    ],
                    order=[
                        {"column": sf["checkedAt"], "direction": "desc"},
                        {"column": "id", "direction": "desc"},
                    ],
                    limit=1,
                )
                if (
                    previous
                    and previous[0].get(sf["result"]) != "Error"
                    and (previous[0].get(sf["checkedAt"]) or "")[:10] == stamp[:10]
                ):
                    out["skipped"] += 1
                else:
                    due.append(region)
            if not due:
                continue
            data = None
            archive = None
            try:
                raw, data = availability.document(http, kind, row["id"], key)
                archive = _retain(hub, prefix, f"{kind}/{row['id']}/{stamp[:10]}", raw)
            except Exception as exc:
                # Publish an error observation; never replace a prior successful snapshot.
                _log_failure("availability_source_failed", exc, kind=kind, item=row["id"])
            for region in due:
                normalized = error
                if data is not None and archive is not None:
                    try:
                        normalized = availability.parse(data, region)
                    except Exception as exc:
                        _log_failure("availability_parse_failed", exc, kind=kind, item=row["id"])
                pending.append((kind, row["id"], region, normalized, archive))
            if len(pending) >= BATCH:
                flush()
    flush()
    return out
