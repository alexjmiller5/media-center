# AGENTS.md

Media Center: native iPhone and Mac clients plus a daily poller that ingests TV episodes (TMDB), YouTube
uploads (YouTube Data API) and articles (RSS, link scraping, public Bluesky
and Chrome consumer feature updates) into a Soma hub. An optional poller stage
reads registered public podcast RSS sources and stores dated release metadata
separately from curated Podcast Library records. The stage is enabled by complete
projected source and release reads plus the release-write grant. Follow changes use the source’s
revision and UTC start boundary. The release binding grants read-only browsing
and playback links without a listening-state mutation.
The Python service runs on Modal as a single cron job.
`packages/MediaKit` contains native client models, feed rules, scoped HTTP
transport, canonical enrollment policy, bounded content cache and draft state.
Device enrollment uses browser approval and a device-local Keychain credential.
`apps/ios` and `apps/macos` are XcodeGen platform shells; `apps/Shared`
contains SwiftUI navigation, enrollment, feed/library/history, direct capture,
source follows and explicit consumption controls. Synthetic launch data is
Debug-only and uses an isolated test directory. `--synthetic-startup --test-id <uuid>`
seeds a nonsecret cached article and unsent draft, then runs real startup with an
in-memory scoped enrollment transport held until the debug Allow/Deny buttons.
It never opens Keychain or a network endpoint and refuses a missing/invalid UUID.
Ordinary `--synthetic` remains the connected browsing fixture. The startup fixture
provides one held refresh/release, stable `startup.fixture.*` readiness controls,
and a bounded nonsecret `StartupReceipt.json` in its isolated test directory.
Receipts use system uptime, query/visible counts and fixed lifecycle names;
view-ready events describe SwiftUI callbacks, never GPU first-paint timing.
The fixture's mark/count pairs exercise changed-window and quiet cursor reads.
Debug controls occupy a top safe-area inset with vertically stacked buttons,
so they reserve space above content and leave the iPhone tab bar unobstructed. Release clients obtain role
bindings, catalog metadata and status choices through their scoped Soma
consumer connection. They never hold poller or operator credentials.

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

Native clients use Swift 6, SwiftUI, Foundation, Security/Keychain and
JavaScriptCore, with no external Swift dependencies. Application Support
holds bounded content pages, validated nonsecret connection snapshots and
independent unsent drafts. Browser approval enrolls one revocable device
credential; replacement devices enroll again. Consumer field edits use
revision-checked sparse patches. Capture submission uses the Soma
adapter and displays Saved only after its resolved saved receipt.
Catalog-permitted notes, tags and consumption dates are edited through explicit
revision-checked patches. Status-only and bulk finish actions preserve an existing
consumption date, including null for unknown. The review offers keeping that date,
explicitly choosing Unknown, or recording a chosen date; no completion action
invents today without a date choice. Feed filters persist in device-local defaults, scoped
to the validated connection. Opening media and dismissing a review never changes
consumption state. The Drafts screen recovers locally preserved captures with
stable request IDs and offers read-only receipt/current-value checks; it never
replays them automatically. Full TV-show details are read independently from
episode cards. Source feed starts use explicit conditional catalog edits and
never change item consumption state. Catalog date-only values are Gregorian;
calendar comparisons retain the device time zone. A revoked credential or changed enrollment profile on any
read, edit or capture path clears visible content and cached pages while
preserving unsent drafts for later validated recovery.
Refresh checks the current consumer profile and reads Soma's scoped arrival
mark/count pairs in parallel. First browse pages store a bounded checkpoint
with the page, scoped to the credential and exact query. A quiet mark
reuses the matching page. A moved mark reads a single projected, inclusive
arrival page and merges changes, including edits and tombstones. An existing
pagination cursor retains its original sort boundary. A forward release cutoff
fetches only the newly eligible interval. Changed filters, backward time bounds,
pagination overflow, unsupported projections, unavailable checkpoints
and incomplete arrival replies use the bounded server query. A full reread
at least daily covers hard purges outside the arrival boundary. Other complete
reads use a short-lived in-memory memo. Mutations invalidate the current round.
Success, error and cached fallback publication require the current refresh
round and per-key request ticket. The content cache stores bounded query
windows and no credentials.
Refreshing the same view keeps visible cards until its first replacement page arrives.
Filter application immediately narrows the existing cards, reuses complete source lists
and replans only for query changes. Search, provider and offer filters run locally.
The feed pager fetches up to four independent heads concurrently and retains global
ordering. Next-episode lookups also run in batches of up to four per refresh,
applying the results in feed order. Failed refreshes show the incomplete state.
Mac lists support native keyboard selection. Explicit Save/Unsave on selected
items applies independent revision-checked patches and reports each rejected
item; it never changes consumption or source follows. Unconfigured media types
remain visibly unavailable in filters.
Streaming uses optional runtime `availability` bindings for regions, providers,
snapshots and offers. The `media-center-streaming` device profile exposes only
projected reads and the country's `requestedAt` patch. Explicit country selection
requests daily coverage; ordinary reads and filter changes never submit that patch.
Country/provider/offer preferences persist locally without changing watch state.
The client reads the newest complete successful snapshot for the exact title and
country, retaining it with an uncertain indicator after a later error/missing-region
observation. Staging never enters filters. Missing observations remain unknown;
empty successful offer sets mean no returned subscription/rent/buy offers. Detail
views show observation time, 24-hour staleness, the TMDB watch link and JustWatch
attribution. Existing connections without availability bindings keep working.
There is no analytics SDK or mobile notification permission.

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
| `core/availability_sync.py` | Runtime-bound country catalog and saved/followed-title refresh, retained source originals, complete offer readback and sealed Ready publication |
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
  `tv_shows.watch_providers`) is out of scope - this service only pushes the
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
| `just gen` | XcodeGen for `apps/ios` and `apps/macos` |
| `just test` | pytest + MediaKit `swift test`; `just test ios` / `just test macos` run that app's synthetic XCUITests |
| `just check` / `just fmt` | ruff, signing/workflow script tests, unsigned iPhone Simulator and Mac builds / ruff fix |
| `just run [ios\|macos\|poller] [args]` | Debug app on a simulator or the Mac (`--synthetic --test-id <uuid>` for isolated fixtures), or one ingestion on Modal |
| `just install <ipa>` / `just ota <ipa>` | Install a verified Ad Hoc IPA on `IOS_DEVICE_ID` (optionally via `IOS_INSTALL_HOST`) / add it to the machine's shared tailnet install page (`https://<tailnet name>/install/`) |
| `just logs` / `just sync-secrets` / `just deploy` | Poller logs / push `.env.tpl` into Modal / fallback poller deploy |

`run poller` and `logs` call bare `modal` so the installed authentication wrapper
is used; `uv run modal` bypasses it. Derived data defaults to
`~/Library/Developer/Xcode/DerivedData/MediaCenter` (`IOS_DERIVED_DATA`).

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
Only requested, currently supported countries and saved movies or saved/followed
shows are refreshed. Snapshots/offers remain on the hub; the volume cache holds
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

## YouTube offline job (mac mini)

`jobs/youtube-offline/` is a separate uv project and sub-flake
(`github:alexjmiller5/media-center?dir=jobs/youtube-offline`): package plus
`darwinModules.default` (`services.media-center.youtube-offline`), installed on
the mac mini as a kept-alive launchd user agent. It follows the mini-job
template's outbound long-poll architecture: it consumes a Soma
`durable-pull-v1` subscription on `youtube_videos.offline_requested`, treats
events as wake-ups, reconciles from the rows (also at startup), and ACKs a batch
only after its pass succeeds. For each requested row that is not `ready` it
downloads with nixpkgs yt-dlp/ffmpeg (H.264 mp4 at <= 720p first, so AVFoundation
can play it anywhere), uploads content-addressed immutable parts
(`youtube/<id>/<sha256>`, at most `part_bytes` = 90 MiB each, under Cloudflare's
100 MB request body limit) and patches `offline_status`/`offline_file`/
`offline_bytes`/`offline_error` against the row's current revision. Retries
5 min/30 min/2 h/12 h then give up; budgets persist in the state dir before
each attempt and reset when the request toggles. A storage cap refuses new
downloads with `storage_full`; retained files cannot be deleted through the hub,
so every `ready` row counts. Its credential is its own (grants in the job
README), read from the mini's login Keychain via `credentialCommand`; the
operator copy is `Media Center YouTube Offline Soma Token` in the project
vault. Tests use an in-process fake hub and a fake yt-dlp (`just test` in the
job directory; CI `youtube-offline.yml`). The job writes no other column and
never touches the poller's tables.

Native playback: `packages/MediaKit/Sources/MediaKit/OfflineVideo.swift` parses
`offline_file` (only content-addressed `youtube/<id>/<sha256>` parts of that
video), and `OfflineVideoCache` (behind `OfflineVideoStore`) downloads each part
through `HubClient.downloadFile` (`files:read:youtube/`), verifies size and
SHA-256, and joins them into `Application Support/MediaCenter/Offline`.
`apps/Shared/OfflineVideoView.swift` shows Download / Play offline on a YouTube
detail when the connection binds the `offlineFile` role to a `json` column. The
`media-center` enrollment profile must carry `tables:read`/`catalog:read` for
`youtube_videos.offline_file`, `files:read:youtube/` and the `offlineFile`
binding before release clients see it; until then the controls stay hidden.
Debug synthetic data publishes one offline part; the UI test
`testOfflineCopyDownloadsThenPlaysWithoutWriting` covers the flow.

## Native delivery

- iPhone: manual `build-ios.yml` (workflow_dispatch, public age recipient input).
  It downloads the app's `IOS_APP_ADHOC` profile by repository variable
  `IOS_PROVISIONING_PROFILE_ID` through the App Store Connect API, checks the
  `IOS_DEVICE_ID` ENV field against it, signs in a temporary keychain
  (`scripts/sign-ios.py`), verifies the run-stamped build and uploads only the
  age-encrypted IPA for one day. Install with `just install` or `just ota`.
- Mac: `release-macos.yml` runs only for stable `vX.Y.Z` tags. It downloads the
  app-owned `MAC_APP_DIRECT` profile (`MACOS_PROVISIONING_PROFILE_ID`), archives
  a universal Release with `Signing/MediaCenter.entitlements` (application
  identifier for the Data Protection Keychain; Debug/test builds stay ad hoc and
  omit it), exports with Developer ID and verifies both architectures
  (`scripts/verify-macos-signing.py`). The Keychain gate
  (`scripts/test-macos-keychain.sh`) then signs `scripts/keychain-probe`, which
  links the production `KeychainCredentialStore`, with the app's Info.plist,
  profile and entitlements and requires a Data Protection Keychain
  create/read/update/delete. The `submit` job uploads to the notary once
  (`--no-wait`) and keeps the ZIP plus a provenance receipt as an artifact; the
  `release` job only waits, staples, verifies (strict codesign, Gatekeeper) and
  publishes the zip plus `SHA256SUMS`. After a notary timeout, rerun only the
  failed `release` job; never rebuild or resubmit. The optional `cask` job runs
  when `HOMEBREW_TAP_REPOSITORY` is set and pushes via checkout credentials,
  never a token URL. The signing job restores the runner's keychain search list
  in an `always()` step. Native CI compiles the probe on every native change.
- Signing CI reads the documented shared Apple Signing vault exception (P12s,
  ASC key, tap token) through the project CI service account; the apps never
  receive these credentials. CI never creates certificates or profiles.
- `flake.nix` exports `packages.<darwin>.media-center` (the published zip,
  unmodified), `darwinModules.default` (the primary install:
  `programs.media-center.enable` puts the app in `/Applications/Nix Apps` and
  refuses a duplicate `media-center` cask) and `homeModules.default`.
  `nix/package.nix` pins the latest release's version and hash; `nix flake
  check` runs `nix/checks.nix` (module evaluation and byte-for-byte bundle
  preservation, symlinks and executables included).
- Ordinary changes never bump `MARKETING_VERSION` or push a release tag.

## Native domain library

`packages/MediaKit` is a dependency-free Swift package for iOS 17+ and macOS 14+.
It uses compound media identity, runtime record/source bindings and runtime
consumption-state mappings. Filter preferences never mutate catalog records.
Run `swift test --package-path packages/MediaKit --jobs 2` with a private
`--scratch-path` outside cloud-synced folders. Tests contain only synthetic data.
Cross-service capture and poller-grant checks and their explicit dependency paths
are documented in `tests/contracts/README.md`; they run entirely against temporary
synthetic state.

Native policy and codecs are generated from a pinned Soma revision with
`bun scripts/build-enrollment-policy.ts <soma-checkout>`. Add `--check` to
verify reproducibility; do not edit files under `Generated/` or the policy JS.
The JSC adapter calls canonical policy without importing replica or SQL code.
Enrollment accepts up to 512 distinct grants with exact profile receipt, scope
grammar and dependency checks; the count ceiling grants no additional authority.
Content cache is bounded to 50 pages/50 MiB, partitioned by endpoint, profile
revision and credential fingerprint. Drafts live separately, keyed by endpoint
and enrollment profile so they survive revision changes and re-enrollment; they
are never automatically submitted or erased on disconnect. A confirmed edit or
saved capture removes its draft; conflicting, uncertain or refused ones stay. Write receipts and readback
control success; uncertain or conflicting patches cannot be silently replayed.
Enrollment uses the `media-center` service profile and configuration namespace.
Installation-specific table/field/status mappings and duration units come from
that profile. Canonical policy rejects broad grants, and native binding checks
reject grants to unrelated fields. A field role this client does not read is
skipped (forward compatibility): its column may carry read grants, never patch
grants, and the roles it reads keep their exact scope and type checks. An unknown
media kind still fails validation. The optional `seriesStatus` role (text or
select, TMDB production values) feeds `TVProgress.seriesLabel`, the TV show
card/detail label; `.youtubeVideo` `imageURL` thumbnails draw 16:9, other
artwork square. Status mappings must equal the catalog's
status options exactly. Book and podcast-episode bindings are Library-only,
require projected table and catalog reads, and do not require a saved role.
Enrollment refuses patches on Library-only tables except for the five
mapped consumption date, note, saved, status and tags grants on an unaliased
Podcast table in the existing `media-center`, `media-center-streaming` and
`media-center-streaming-stills` profiles. Podcast actions remain read-only
in those clients. Successor profiles require projected reads for both
Library-only kinds. Library kind changes replan its paged queries. Opening a
Library-only link leaves consumption untouched.
The connection-scoped Frequently Watched preset overlays only the Feed source
filter. Clearing it restores the manual source selection without changing follows
or offline downloads.
Reconnect checks the stored exact scope set and profile revision. One device credential is active per installation: a new
enrollment revokes earlier ones, and a credential that can no longer connect is
revoked (or dropped once the service answers 401). A failed read during a session
switches to cached pages; the next successful read on the validated session ends
the outage, while snapshot browsing revalidates through "Try again". Cancelled
reads never count as outages. Cancelled or expired candidates remain in Keychain only
for revocation retries until the hub confirms revocation; they cannot connect. A
never-approved candidate (revocation answers 401) is kept silently for late-approval
cleanup; only unconfirmed revocations are reported, with their reason (`cleanupDetail`).
Revocation requests run in their own task, so SwiftUI cancelling the polling task on a
state change cannot abandon them; a cancelled poll is retried and a cancelled launch
restore (the Mac window closed) keeps its credential, neither is a refusal, and
attaching a new connection likewise runs outside that task. A refused enrollment or
reconnect records `failure` (failing step plus reason, never a credential), logs it
through os_log (subsystem `MediaKit`, category `enrollment`) and shows it under the
error. Source bindings carry no consumption state, so the service may omit `statuses`.
Launch hydrates matching nonsecret connection snapshots and previously viewed cached
pages before cleanup/session network requests, read-only with no draft recovery.
Validated promotion preserves the same library and visible connection while refreshing;
refused validation clears matching content pages and snapshots while retaining drafts.
The initial root shows loading until secure restore decides between library and enrollment.
Model integration tests compile the actual shared app model through a source symlink
in the MediaKit test target; no model copy or native app build is needed.

Ordinary check workflows run on main pushes and pull requests, with superseded runs canceled. Long UI and accessibility suites run only through manual workflow dispatch.

## Install page icons

The shared OTA install publisher embeds one composed phone-and-download SVG
master and its opaque 180/192/512-pixel home-screen renders. Icon links use
the configured install base URL; verify routes and install links with
`python3 -B scripts/ota_install_test.py`. The publisher stays self-contained.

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
