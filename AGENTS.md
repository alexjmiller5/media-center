# AGENTS.md

Media Center: a daily poller that ingests TV episodes (TMDB), YouTube
uploads (YouTube Data API) and articles (RSS, link scraping, public Bluesky
and Chrome consumer feature updates) into a Soma hub, plus a restricted media
capture service. An optional poller stage reads registered public podcast RSS
sources and stores dated release metadata separately from curated Podcast
Library records. The stage is enabled by complete projected source and release
reads plus the release-write grant. Follow changes use the source's revision and
UTC start boundary. The Python service runs on Modal. There are no native
clients; Iris and other Soma clients read the media tables.

## Architecture rule (the one that matters)

**Business logic lives in `src/core/` as plain Python with NO Modal imports.**
Only `app.py` imports `modal` - it is the deployment shim (image, secrets,
state Volume, cron schedule). This keeps the logic portable: the same `core` package runs
in tests or on any future platform.

- The poller has no HTTP endpoints; its only trigger is the daily
  cron (`app.py`'s `daily` function), plus `just run` for an on-demand run.
- Cron: Modal is the PREFERRED home for schedules - but the Starter plan
  allows **5 deployed crons across ALL apps**, so track the budget. Overflow
  goes to GHA cron or CF Cron Triggers (see the `infra` skill).

## Stack

uv · pydantic-settings (env config) · httpx · structlog · pytest · ruff.
Config comes from env vars only: Modal Secret in the cloud, `op run` locally.
`.env.tpl` is the canonical secrets manifest (op:// refs, committed).
Instantiate `Settings()` inside functions, never at import time.

### Env vars

| Var | Purpose |
|---|---|
| `SOMA_HUB_URL` | Base URL of the soma hub API |
| `SOMA_HUB_TOKEN` | The poller's own Soma token. The base profile is documented in `docs/poller-profile.json`; availability deployments use an operator-configured successor with runtime bindings. Base grants include: column reads of exactly the cached columns, `feed_since` patches on `tv_shows`/`feeds`, whole-table writes of the three item tables and `youtube_channels`, and `provenance:create` for the item tables. It cannot read `provenance` |
| `TMDB_API_KEY` | TMDB v3 API key (show/season lookups) - account-level key, shared with the derivations project since TMDB issues only one v3 key per account |
| `YOUTUBE_API_KEY` | YouTube Data API v3 key (uploads playlist, video details) |
| `POLLER_HEALTHCHECK_URL` | Optional per-check secret for the Media Center project's 09:30 UTC poller. Store it in Media Center ENV. |

## Module map

| Module | Purpose |
|---|---|
| `core/config.py` | `Settings` - the env vars above |
| `core/hub.py` | `CachedHub` (every read from the poller's cached copy, kept current with `table_pull`; known edge IDs; write passthrough that marks the table for re-read), `HubClient` (`post`/`insert`/`push`/revision-checked `patch`), `load_state`/`save_state` (gzip JSON in the Volume), `imported_from` (canonical edge ID), `legacy_edge_id`, `now_iso` |
| `core/table_pull.py` | Soma's incremental table-pull helper, vendored verbatim - update by re-copying from the soma repo, never edit |
| `core/tmdb.py` | TMDB show/season lookups -> `tv_episodes` rows |
| `core/availability.py` | Strict country-specific TMDB Subscription/Rent/Buy response parser; malformed results fail instead of becoming empty availability |
| `core/availability_sync.py` | Runtime-bound country catalog and refresh of saved movies and every live show, retained source originals, complete offer readback and sealed Ready publication |
| `core/youtube.py` | Uploads-playlist paging, video durations, channel resolution -> `youtube_videos` rows |
| `core/feeds.py` | RSS, link scraping, Bluesky and Chrome dispatch -> `articles` rows |
| `core/bluesky.py` | Public author-feed pagination, DID-based post IDs and original content |
| `core/chrome.py` | Chrome What's New archive consumer feature cards, provider IDs and original instructions |
| `core/watcher.py` | `Entry` + `parse_feed` (feedparser wrapper), shared by `feeds.py` |
| `core/pipeline.py` | `sync_feed_boundaries`, `sync_tv`, `sync_youtube`, `sync_feeds`, `run_daily` - wires the above into one ingestion pass |

## Rules the poller follows

- **Reads never walk whole tables.** `CachedHub` holds the six tables the poller
  reads (`READS` columns plus `id`, `hub_at`, `deleted_at`, tombstones kept) in
  the Modal Volume `media-center-state` (`/state/hub-cache.json.gz`). Each run
  starts with one `/v1/cursor` round for all of them; afterwards only a table
  the run wrote (insert, push or patch) is read again, incrementally, before
  its next use. `run_daily` saves the state after every kind. Known provenance
  edge IDs persist beside the rows and grow from insert acknowledgments
  (`inserted` and `existing`); a kind with none saved reads only its
  `<source table>:` ID range of `provenance` once. That read needs broad
  `tables:read`; the poller's own credential is refused, so its repair counts
  as failed and links only items it created in that run until an edge set is
  saved (one run with a broad-read credential, or a restored Volume file). A
  missing, unreadable or other-endpoint state file means one full read of the
  tables, never an error. A new read column goes into `READS`, which re-reads
  that table in full once, and into `docs/poller-profile.json` under a new
  profile ID (`test_poller_profile_reads_exactly_the_cached_columns`). Optional
  still backfill checks the enrolled token for `tables:read:tv_episodes:still_url`
  and `tables:write:tv_episodes` before expanding the cached projection. A
  changed projection causes one full episode pull; older profiles retain their
  existing projection.
- **Catalog every tracked source regardless of follow or user status.**
  `follow` only gates the reader's feed. Known items are never reinitialized;
  ingestion preserves user status, watched/read dates, notes and tags.
- TV always checks every show's seasons, including ended shows, so partial
  backfills are retried without a separate completion flag. For known live
  episodes whose pulled `show_id` matches, it refreshes changed `air_date`,
  `title` and positive `runtime_min` values. Null/empty facts and zero/negative
  runtimes never clear existing values. With the optional episode-still grant,
  TMDB stills refresh in the same sparse pass; missing or invalid still paths
  do not clear existing images. These sparse patches contain only
  changed source facts plus `id`/`updated_at`, never parent, season/episode,
  user fields or `deleted_at`. Refreshes do not count as new episodes.
- YouTube thumbnail URLs use the highest resolution advertised in the uploads
  API response (maxres, standard, high, medium, default). Only responses without
  a thumbnail fall back to the canonical hqdefault URL.
- YouTube walks all pages until `backfilled = 1`; deltas then continue through
  mixed pages until a nonempty page contains only ids already in the hub, or
  the playlist ends. Before delta writes, it clears `backfilled`; it restores
  the flag only after every video ID is acknowledged as inserted or existing.
  Rejections or interrupted writes leave a full walk due. Flag writes contain only
  `{id, backfilled, updated_at}`. Rejected clear/completion flags increment
  both `rejected` and `failed`; a rejected clear prevents video writes.
- An initial YouTube uploads-playlist 404 counts as an empty successful sync
  only when the channel API confirms that channel owns the playlist and has
  zero public videos. The channel is still polled daily; saved videos are
  preserved. Missing later pages and other failures remain errors.
- **The poller writes source facts; never a derived column.** Anything the
  hub or a downstream consumer computes (e.g. `tv_shows.tmdb_status`,
  `tv_shows.watch_provider_ids`) is out of scope - this service only pushes the
  columns it owns (episode/video/article rows) and never touches those.
- **New items and provenance edges require `/v1/rows/insert`.** The hub
  atomically inserts absent IDs and preserves existing rows, including
  tombstones, even when another writer commits after our snapshot. Snapshot
  ID lookups include tombstones to avoid redundant requests. Primary rows
  are deduplicated by ID. Each chunk's `inserted` IDs alone determine
  new-item counts and creation detail; `existing` IDs also become known,
  without being counted as new. Rejections are counted before the next write.
  After a source failure, stored item IDs (including tombstones) are re-read
  before continuing to another source. If that read fails, this kind stops
  with its acknowledged counts intact; provenance repair and other kinds
  can still run. Unacknowledged writes found by recovery are not counted as
  confirmed creations; missing edges use `created_row = 0`. Rejected IDs
  remain eligible unless a subsequent read finds them stored.
- The insert response must partition submitted IDs into `inserted`,
  `existing` and `rejected`; malformed/incomplete acknowledgments fail the
  source and trigger recovery. Unsupported hubs fail with no fallback to
  `push`. Release the compatible hub before deploying this poller.
- Sparse TV refreshes and channel flags still use `push`. Stale/equal
  timestamp pushes can be accepted no-ops; a flag response alone does not
  prove a flag changed. Refresh ownership is checked at the read, without
  a compare-and-set condition: a concurrently moved or tombstoned episode
  can still receive source-fact changes. Its user fields, parent and deletion
  marker remain unchanged. Insert-only writes do not make the separate
  item-parent read and provenance insertion a single transaction.
- Every new item gets `status = "Not Started"`. After each kind's ingestion,
  shared provenance reconciliation reads live stored items and their parent
  columns (`feed_id`, `show_id`, `channel_id`) and inserts missing
  `imported_from` edges. It does not infer ownership from the current source
  response. Missing/null parents are left alone; manual rows are not assigned
  a source. Edge IDs are Soma's canonical
  `<from_kind>:<from_ref>:<to_kind>:<to_ref>`, the only shape
  `provenance:create:<to_kind>` admits. Stored edges in the poller's older
  `<from_kind>:<from_ref>:<to_ref>` shape count as existing; an item with an
  edge in either shape gets no other. Existing edge IDs, including tombstones,
  are never rewritten.
- Provenance repairs run independently of upstream listings and retry after
  rejection, HTTP failure or process interruption. `rejected` includes edge
  rejections, counted per chunk; reconciliation failure increments `failed`.
  Repair never changes item state or increments new-item counts. Edge detail
  uses `created_row = 1` only for item IDs acknowledged in `inserted` in the
  current run; older-item repairs use `created_row = 0`. No durable queue is needed.
- RSS/Atom responses must be recognized by feedparser. Valid empty feeds
  and recoverable parser warnings are allowed; unrecognized documents fail
  with a safe error. Link scraping keeps canonical URL order and the first
  nonempty title across duplicate anchors; all-empty titles remain empty.
- A `feeds` row with `fetch = "chrome"` requires the exact source ID
  `https://www.google.com/chrome/whats-new/archive/`. It ingests consumer
  feature cards from that archive. Stable article IDs retain the provider's
  feature-dialog URL fragment; do not strip it through ordinary URL
  canonicalization. `articles.content` is JSON text `{feature_id, text}`
  preserving the original feature instructions. `published_at` is null;
  the adapter does not invent publication timestamps. Only new IDs are
  submitted, and the pipeline's insert-only write preserves any existing
  row, including user state and tombstones.
- A `feeds` row with `fetch = "x"` is skipped. Any X adapter is a separate
  concern, not part of this poller.
- A `feeds` row with `fetch = "bluesky"` uses a canonical
  `https://bsky.app/profile/<DID>` ID. Every run walks the public author feed
  in full, without credentials, regardless of follow state. Only original
  top-level posts, quotes and media-only posts are ingested; replies,
  reposts and other authors are skipped. Native AT URIs deduplicate posts;
  article URLs contain the DID, never a mutable handle.
- Bluesky `articles.content` is optional JSON text: `{uri, record, embed?}`.
  The record retains full text, facets and original embed data; `embed`
  preserves the post-view payload when supplied. Ordinary feed rows omit
  content. Titles use a bounded first-line preview or a record-key fallback.
  Invalid pages, records, URIs, dates or cursors fail the source before any
  of its articles are written; repeated cursors fail rather than loop.
- Feed logs use hashed source IDs, error classes/HTTP statuses and counts;
  remote messages, content and rejection payloads are never logged.
- The cron sends a success heartbeat after committing its final Volume state
  and completing the expected ingestion stages. Missing summaries, failed
  operations, rejected writes, and requested streaming countries no longer
  in the provider's catalog withhold it. A completed poll with no new items,
  a same-day streaming observation, or an explicit Region Missing observation
  can still be healthy. Availability participates only when selected by runtime
  bindings. `just run poller` leaves the check alone. The poller sends no
  notifications to app users.
- Podcasts have no polling or
  subscriptions here. Source identities and feed choices remain data;
  blog feeds, changelogs and technical release feeds are not interchangeable.
- Datetimes sent to the hub are millisecond ISO-8601 (`to_hub_datetime`),
  and rejected entries (from `insert` or `push`) are counted and logged.
  Multiple validation violations for one ID count as multiple rejections;
  rejected IDs are never marked as ingested by that acknowledgment.

## Commands

Standard verb set (see global AGENTS.md) - the justfile is the interface,
not a script catalog; one-offs go in `scripts/` and run directly.

| Command | Purpose |
|---|---|
| `just test` | pytest |
| `just check` / `just fmt` | ruff / ruff fix |
| `just run` | one ingestion on Modal |
| `just logs` / `just sync-secrets` / `just deploy` | Poller logs / push `.env.tpl` into Modal / fallback poller deploy |

`run` and `logs` call bare `modal` so the installed authentication wrapper
is used; `uv run modal` bypasses it.

## TDD

Write the test in `tests/` first, then the `src/core/` code. `app.py` shim
functions stay thin enough to not need tests.

## soma tables

This service reads `tv_shows`, `youtube_channels` and `feeds` (the
follow/tracking lists) and writes `tv_episodes`, `youtube_videos`,
`articles` and `provenance`, plus the one flag it owns on a follow list:
`youtube_channels.backfilled` - pushed as a partial row (`{id, backfilled,
updated_at}`), since the hub checks required columns against the merged row.
It also starts `feed_since` on a followed source that has none (the feed
boundary a follow action normally sets) with one revision-checked
`POST /v1/rows/patch` per source; a 409 means another writer edited the source
since the read, and the next run re-reads it. It never touches a set boundary,
an unfollowed source or an item's `saved`; new items get `saved` from its
catalog default.
All new items and provenance edges use `POST /v1/rows/insert`, with the same
`{table, columns, rows}` request envelope as push and an
`{inserted: [ids], existing: [ids], rejected: [...]}` response. Existing IDs
must remain entirely unchanged, including deleted rows. This route requires
the same table write scope (for edges, `provenance:create:<item table>` beside
`tables:write:<item table>`, onto live items only); unsupported-route errors
never fall back to upsert.
Bluesky ingestion requires `bluesky` options on `feeds.fetch` and
`feeds.kind`, plus optional JSON `articles.content` owned by the poller.
Chrome ingestion requires `chrome` on `feeds.fetch` and the same optional
JSON `articles.content` field.
Provision these catalog properties through the installed Soma interface
before activating a source.
All reads use `POST /v1/cursor` and batched `POST /v1/rows/pull` through the
same scoped token. Provenance reconciliation reads live item parent
relationships from the cached copy and `provenance` IDs only as the
`<source table>:` ID range when no known edges are saved, which only a
broad-read credential can do.
`tests/contracts/poller_grants.test.ts` runs the poller against Soma's real
authorization with exactly the profile's grants.
Table schemas and conventions are documented in
the `soma-map` skill - read it before adding a column or a new source table.

## Shared availability contract

The same daily job reads optional availability configuration from its own Soma
profile (`config.namespace = "media-center-poller"`). `bindings.availability`
contains four `RecordBinding` objects (`regions`, `providers`, `snapshots`, `offers`);
`availabilityItems` binds `movie` and `tvShow` source catalogs (`id`, `saved`, optional
`follow` plus timestamps/deletion). `availabilityArchivePrefix` is the granted
retained-file namespace. These are service-side state, never user schemas in code.
The region binding supplies `id`, `name`, `requestedAt` and engine timestamps;
provider bindings supply `id`, `name`, `logoPath`, `checkedAt` and timestamps;
snapshot bindings supply `id`, `movieID`, `showID`, `region`, `checkedAt`, `result`,
`sourceURL` and timestamps; offer bindings supply `id`, `availabilityID`, `providerID`,
`offerType`, `displayPriority` and timestamps. Native read bindings may omit unused
provider logo/time and snapshot/offer update timestamps.

The operator grants only required projected source reads, writes/reads of these
four metadata tables, `provenance:create` for each metadata table and file
read/write for the configured prefix. The poller retains and independently reads
back the exact upstream bytes before writing evidence. New snapshots stage under
an idempotent UUID derived from media, country, observation time, result and source
key. Offer identity is snapshot ID + provider ID + offer type. A snapshot's
`evidence_of` edge carries a logical `offer_manifest` array (`id`, `provider_id`,
`offer_type`, `display_priority`); catalog publication checks require unique IDs
and exact equality to the stored live offer set. Provider/offer/country edges use
the same retained original. Ready publication uses a strictly newer update stamp
and requires readback; uncertainty never retries a Ready update blindly.
Country-list refresh patches source-owned fields only, preserving request times.
Only requested, currently supported countries, saved movies and every live show
are refreshed. Titles are published 25 at a time: each step (stage, offers, readback,
evidence, Ready) is one hub call for the whole group, and a group that fails any step
is republished title by title after a pause. Snapshots/offers remain on the hub; the volume cache holds
only incremental source catalogs, not growing availability history. A same-UTC-day
success or missing-region result is reused; failed attempts can retry on the next
run. The absence of optional configuration leaves the base ingestion unchanged.
No new cron or inbound endpoint is provisioned.

## Credential provisioning

`op-project-bootstrap` calls `scripts/provision.py --batch modal-token` to
mint one dedicated CI token pair. Open its stderr URL in the configured
remote browser session and approve the displayed code. Both verified fields
are saved together in the project vault through JSON stdin; no plaintext
credential cache is written. Individual Modal field minting is refused.

## Restricted capture receipt engine

`core.capture_service.CaptureService` owns pure media-only acceptance, immutable
request identities, delegated subjects and durable receipt transitions. It is
independent from the daily poller cache and has no general task writer or native
session launcher. Gateway configuration supplies independently minted token
hashes, explicit receipt namespaces, media categories and field allowlists.
Revocation/current permissions are checked before reads and queued processing.
Only a resolver's identity plus revision proof produces Saved. Interrupted
primary writes reconcile complete requested values and explicit live tombstone
metadata without mutation replay. The Modal capture endpoint authenticates
against the gateway token digest before handing the bound caller to the one
serialized receipt worker. The worker and operator share the capture receipt
volume. Capture jobs verify live scoped Soma authority before interpreting
requests or reading back interrupted writes. CI projects the Media Center ENV
into separate poller, capture-worker, and capture-gateway Modal secrets. The
gateway gets only the gateway configuration, and the capture worker gets no
poller credential. The existing Soma adapter remains the client entry point.

`core.capture_write.save_media` uses the existing HubClient with exact projected
identity reads, insert-only new rows and revision-guarded sparse patches. Existing
status and unknown consumption dates survive unrelated saves. Missing readback,
metadata, revision proof or ambiguous replies stay non-success; tombstones and
forbidden fields never mutate. No mutation retry or row-push fallback exists.
