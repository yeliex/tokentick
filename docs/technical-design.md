# Architecture and maintenance

This guide describes TokenTick's current data model, algorithms, and maintenance workflow. See [product requirements](requirements.md) for behavior and planned scope, the [README](../README.md) for user instructions, and [AGENTS.md](../AGENTS.md) for contribution rules.

## Project map

| Path | Responsibility |
| --- | --- |
| `TokenTick.xcodeproj` | Native macOS app and independent CLI targets, both arm64/macOS 26+ |
| `Package.swift` | Shared libraries, dependencies, and Core tests |
| `TokenTick/TokenTickApp.swift` | App lifecycle, main window, menu bar, and Settings commands |
| `TokenTick/cli.swift` | CLI parsing, commands, text output, and JSON encoding |
| `TokenTick/Core/Collection` | Log discovery, streaming, parsing, source identity, project metadata, and Codex API |
| `TokenTick/Core/Devices` | Source access, connection configuration, metadata queries, and remote polling policy |
| `TokenTick/Core/Synchronization` | Shared sync orchestration and trigger scheduling |
| `TokenTick/Core/Pricing` | Bundled catalog, models.dev parsing, and exact cost calculations |
| `TokenTick/Core/Storage` | SQLite schema, transactions, ownership, queries, pricing, and caches |
| `TokenTick/UI` | SwiftUI views, query state, formatting, and app synchronization lifecycle |
| `TokenTick/Updates` | Sparkle updater integration |
| `Tests/TokenTickCoreTests` | Core behavior and regression coverage |
| `script` | Build/run, distribution packaging, and appcast generation |
| `pages` | Static Next.js product website; see `pages/README.md` for development and build commands |

The code uses Swift 6, SQLite WAL through GRDB, and in-process libzstd decompression. Core does not depend on SwiftUI or shell out to decompress logs. Dependency versions are defined in `Package.swift` and its resolved files; use SwiftPM tooling to change them.

Collection submits parsed data through `UsageStore`; destination SQL belongs in Storage. Ownership checks, deduplication, evidence updates, and cursor commits share the caller's transaction. Splitting files must not change transaction, lock, or batch boundaries.

## Runtime and source boundaries

The default database is `~/Library/Application Support/TokenTick/usage.sqlite`. CLI `--database` and app `TOKENTICK_DATABASE` can select an isolated database.

Each built-in local operation reads `CODEX_HOME` through the current process environment, with `~/.codex` as the empty/unset fallback. The scanner holds one root for the operation. Directory watcher rebinding follows environment changes. Added sources have independent connection settings; they do not replace the built-in local root.

Source files are read-only. The Codex app-server owns authentication; TokenTick does not copy credentials. Login-session tracking inspects `auth.json` identity, modification time, and size without reading its contents. API identity still comes from a confirmed account response. Authentication changes outside that file are detected through subsequent API checks rather than guaranteed immediate notification.

## Data types

| Value | Representation |
| --- | --- |
| Tokens | Nonnegative `Int64` / SQLite `INTEGER` |
| Timestamps | UTC Unix seconds, with fractional seconds where supported |
| Price dates and `usage_date` | UTC `YYYY-MM-DD` |
| Statistics timezone | IANA timezone identifier |
| Prices | Decimal strings in USD per million tokens |
| Amounts | Integer nanoUSD; `1 USD = 10^9 nanoUSD` |
| Unknown identity, time components, rates, or amounts | `NULL`, not zero or a fabricated value |

Input includes cache-read/write tokens and output includes reasoning tokens. Preserve the source total rather than inventing missing components or adding subsets twice. Floating-point conversion is allowed for drawing charts, not cost accumulation.

## Database

[StoreSchema.swift](../TokenTick/Core/Storage/StoreSchema.swift) is authoritative for columns, nullability, indexes, and triggers. The tables below explain why the fields exist without duplicating the DDL.

### `threads`

`threads` is keyed by `(thread_id, device)`. Each source updates only its own title and project, including clearing either value. Usage joins task metadata on both columns, while event deduplication remains global. Device-specific queries use that source's mapping; combined task summaries display the latest active source's title. Project changes invalidate statistics. Removing a connection while retaining data preserves all facts, mappings, checkpoints, completion records, and the display name. Deleting data removes that device's rows without testing whether another device has the same task.

Store explicit spawn lineage and agent nickname with task metadata. Resolve a subagent's display title from its parent on the same source, and inherit project changes down the spawn chain, including reassignment to Chat or clearing a project. Read the current desktop project settings from SQLite when available, with the earlier JSON snapshot as a fallback. An owner-scoped root hint requires an unambiguous match to a saved project.

### `skydive_activity` and `skydive_tasks`

Read Skydive's hourly `activeSeconds` and project only task identifiers, timestamps and occupied event seconds from the source databases. The native reader and SSH Node query share SQLite projections for the original tables and retention views. The built-in Mac source also watches existing Skydive data directories. Directory imports are confined to the selected root. Connection tests do not collect activity.

Each pass checks the available native hours, source time zone, speed settings and task database identities, sizes and modification times, including write-ahead logs. When those inputs match the last successful scan, skip reading and transferring task history. A change requires reading the task stores together because they can share event seconds. Commit the fingerprint in `app_metadata` with the activity, scoped to the device and source revision.

Use the source time zone to interpret local hours. Deduplicate `command`, `command_result` and `reasoning` seconds across task stores. Fill gaps of at most five seconds within a source day, splitting intervals at hour boundaries. Only use this estimate for hours without recorded time. Upsert by device and hour start, retaining the first account attribution. A native sample supersedes the estimate for that hour, even when smaller. Task timings describe tasks created during the hour and do not determine its cost.

Resolve the speed from a single recognized model option. Calculate full USD per minute × seconds ÷ 60 with Decimal and round once per hour to integer nanoUSD. Preserve the known speed on later reads. Merge activity with token summaries before pagination and include the same cost in both estimates. Use the hour start for cycle membership. Query-only group keys use device and statistics day. Negative detail row keys keep activity separate from Codex request IDs. No task, turn or response is added to the Codex logs or token statistics.

### `scan_files`

`rollout_id` is the stable logical source key. The primary key is `(device, rollout_id)` so a copy on one device cannot suppress another copy's appended tail. `source_revision` invalidates checkpoints when a connection changes its source. `thread_id`, `file_name`, and `current_path` identify the task and latest location. `scanned_line` and `scanned_offset` record committed complete lines and decompressed byte position; `last_scanned_at` records the last scan.

`file_state_json` tracks file size, modification time, representation, completion, boundary hashes, and a stable fingerprint of verified same-device copy paths, sizes, and modification times. Physical source identities remain transport read guards, not persistent rollout checkpoint conditions, so a device-number or inode change alone does not trigger body reads. `parser_state_json` retains the parser version, session/model/tier context, cumulative baselines, duplicate-report matching state, and minimal last-window summaries needed to resume historical limit detection.

Each device retains its own file, line, and byte-offset checkpoints. A first-seen copy is parsed with global event deduplication; later scans read its new tail. Checkpoints are never inherited across devices, and collection does not compute full-prefix block hashes. Existing small boundary checks still detect truncation or replacement.

These JSON fields are checkpoints, not an evidence archive. Keep only state needed to resume correctly. Cursors and their usage batch commit together. Parser format changes invalidate the checkpoint and trigger a deduplicated rescan.

Background device scans use a full-manifest timestamp keyed by device and source revision. For 30 minutes after a completed full pass, they enumerate known log directories and recent UTC date directories, including adjacent dates. Selected traversals deduplicate overlapping directories and tolerate missing date directories. First collection, manual refresh, expired markers, or an oversized selected-path request use full traversal. Starting a full pass invalidates its prior marker; only an error-free pass with no pending files renews it, so interrupted historical discovery cannot silently become a partial directory check.

### `prices`

The primary key is `(model, tier, effective_at)`. The `date` column records the UTC date for display. Base component columns are `input_price`, `output_price`, `cache_read_price`, and `cache_write_price`; matching `long_*` columns and `long_context_threshold` describe long-context pricing.

`context_rule` is `uniform`, `requestInputGreaterThan`, or `unsupported`. `source_url`, `is_bundled`, `combination_rule`, and `combination_source` preserve the source and direct/derived combination basis. Raw `source_json`, cost payloads, and experimental payloads are not stored.

Normalize `default`/`standard` to `standard` and `priority`/`fast` to `fast`; preserve other explicit tier names. Fast is a separate row with its own long-context prices, not a set of `fast_*` columns.

### `usage`

Each row is one effective usage event, not an aggregate turn and not necessarily a network request.

| Field group | Purpose |
| --- | --- |
| `id`, `account_id`, `thread_id`, `turn_id`, `response_id`, `turn_key` | Record identity, observed ownership, and internal turn grouping |
| `occurred_at`, `usage_date`, `hour`, `minute` | Source time and UTC components; do not invent precision |
| `turn_started_at`, `source_created_at` | Cycle attribution and earliest-source fork ownership |
| `model`, `tier`, `reasoning_effort`, `is_long_context` | Observed settings and context classification |
| `is_context_compaction` | A confirmed compaction response, independent of reasoning effort |
| `input_tokens`, `output_tokens`, `cache_read_tokens`, `cache_write_tokens`, `reasoning_tokens`, `total_tokens` | Original usage components |
| `input_price`, `output_price`, `cache_read_price`, `cache_write_price` | Rates actually applied |
| `input_amount`, `output_amount`, `cache_read_amount`, `cache_write_amount`, `amount` | Component costs and complete total |
| `pricing_tier`, `pricing_source`, `price_date` | Applied pricing selection, separate from observed tier |
| `device`, `source`, `rollout_id`, `source_line`, `source_ordinal` | Stable device ID, structured source evidence, and location |
| `legacy_total`, `legacy_input`, `legacy_output`, `legacy_cache_read`, `legacy_cache_write`, `legacy_reasoning` | Cumulative vectors for matching older Codex reports |

Mark compaction by matching the response ID in a `compacted` event to an identified usage row owned by the same turn and thread. A log replay can add the marker to an existing row without creating any usage or changing the price. An event without a verifiable response link leaves the row unclassified.

Do not persist report bodies, alternate reports, or `evidence_json`. The schema's source constraint permits `local` and `api`. Cloud summaries are stored independently of this table.

Indexes cover occurrence time, thread/account/model time, UTC day/hour/minute, source position, turn key, and legacy matching. A partial unique index on `(turn_key, response_id)` protects identified responses; semantic deduplication still happens before insertion. Device identity is excluded from semantic deduplication. When matching events have equal components, a local copy takes ownership from a remote copy without changing account attribution. `device` is `local` for the built-in source and a configuration UUID for added sources; `source` continues to distinguish logs from API facts, not devices.

### `weekly_limit_cycles`

Store only ended main seven-day cycles. Start at the first accepted limit observation in the cycle; normally end at the reported deadline. Do not subtract seven days. Retain first, peak, and last readings for each consecutive deadline segment. Group readings by account and reset deadline before relating cycles, independently of file arrival order. Batch commits only checkpoint evidence; the synchronization completion step resolves history and aggregates. An early reset requires a forward deadline, a drop from above 1% to at most 5%, and a later confirming reading without an intervening accepted old-window reading. Later growth above the pre-reset percentage in the previous window beyond the candidate window’s last reading disproves an early reset; stale or lower readings alone do not. Reconstruct history when later evidence changes that decision. A confirmed early reset ends the previous cycle at the new cycle’s first observation. Other conflicting windows do not update cycle history. A zero-only candidate must not end the existing cycle or block subsequent candidates. Idle gaps are valid. Identity and boundaries use `id`, `account_id`, `limit_id`, `started_at`, `scheduled_reset_at`, `ended_at`, and `reset_kind` (`natural` or `early`). Match same-account reset deadlines within 60 seconds in memory and storage, retaining one persisted ID across later observations. `last_observed_at`, `last_used_percent`, `source_file`, and `source_line` retain the latest observation location and highest accepted percentage.

`total_tokens`, `request_count`, `amount`, and `known_amount` are computed during synchronization. The history page reads these values directly; it does not aggregate all usage on every selection. New facts, changed boundaries, or repricing invalidate the cycle aggregates. No separate current-window or individual-observation table is needed. Totals are queried by account and message time within the cycle interval; usage rows do not store cycle membership.

The `weekly-cycles.2` runtime migration clears only derived cycle history and forces full source discovery. Parser checkpoint version 12 replays local and remote logs using the existing resumable scanner. Facts and prices are retained. Compact deadline-segment evidence remains in each file checkpoint so restart and late files can confirm or disprove transitions. The rebuild stays pending while any saved file checkpoint is old or incomplete; successful replay is not repeated on restart.

### `statistics` and `app_metadata`

Statistics are unique by `(device, account_key, date, timezone, dimension, dimension_value)` and contain token/cost components, known/complete amounts, unpriced and unattributed counts, and record counts. Dimensions are `all`, `thread`, `project`, and `model`. Unfiltered reports sum devices; device filters aggregate matching facts with the other selected filters. Month/year queries combine days; cross-dimension and exact rolling filters query facts directly.

`app_metadata` tracks fact/cache revisions, dirty dates, timezone, price status, Fast evidence, and required maintenance checkpoints. UTC dirty dates invalidate adjacent local days as needed for timezone offsets. Project changes invalidate the full grouping cache. `weekly_cycles_revision` avoids recomputing unchanged cycle totals.

Do not add tables for every query combination, a `turn_usage` duplicate, or a statistics-rebuild staging area. Publish full cache rebuilds in one transaction; interruption rolls back. Repricing separately uses bounded resumable batches.

## Collection, deduplication, and mappings

### Shared collection and source access

Local file notifications and remote polling submit to one `CollectionScheduler`, serial per source with at most two active sources. `DeviceSyncService` runs the shared scanner, metadata collectors, and storage operations through `DeviceFileSource`. Transport reads finish before destination write transactions; a per-device process lock serializes scans across processes. Connection tests only probe access and optional account identity, outside collection scheduling and destination storage.

Built-in local reads use native file access. Selected folders reuse a private framed worker, initialized before app models. After a transport failure closes the worker, the next request starts a replacement. Both sources share the file-reading implementation. Workers resolve the chosen root and check the mount table with `getmntinfo_r_np(MNT_NOWAIT)` before opening it; `smbfs` is unsupported because active SQLite WAL databases require same-host coordination. Escaping child symlinks are rejected. Child I/O, deadlines, cancellation, and cleanup are bounded; raw stderr is not displayed.

SSH uses system OpenSSH and SFTP for enumeration and byte-range reads. One bundled JavaScript query uses Codex's Node.js runtime and `node:sqlite` for fixed, paginated, read-only metadata projections. Runtime discovery uses the SFTP login directory's Codex cache; Windows invocation respects OpenSSH DefaultShell. Missing runtime capabilities are reported without copying databases. Log parsing, Fast-evidence interpretation, pricing, and deduplication run in Swift on the Mac. Source queries use short read transactions, not exclusive locks or checkpoints.

SSH root probes distinguish a missing or non-directory root from other access failures. Before opening the account RPC session, the metadata query returns ordered executable paths or reports a missing CLI. The remote launcher stops a CLI that produces no output within 25 seconds so its failure can reach TokenTick before the 30-second initialization deadline. An SSH timeout or exit status 255 stops fallback.

Connection tests return account failures separately from directory access. Synchronization records remote account failures as scan issues and continues collecting logs without marking the pass complete. These failures do not delete collected history or change the remote login.

SSH inherits the app process environment; TokenTick does not launch a local shell to load startup files. Device-specific askpass values are applied afterward. SSH `ProxyCommand` settings should use absolute executable paths rather than depend on shell-initialized PATH entries. Honor the user's SSH configuration, including authentication, forwarding, RemoteCommand, and multiplexing. Only explicit URL user/port values override it. Cancellation closes owned subprocesses, not user-managed multiplexed masters. An unspecified root is resolved by Node from `process.env.CODEX_HOME`, then `os.homedir()` plus `.codex`; explicit roots bypass discovery. Windows drive and UNC paths are interpreted as remote paths.

### Device configuration and lifecycle

`devices.json` stores stable IDs, names, original addresses, optional directory bookmarks, enabled state, creation times, source revisions, retained-history names, and dismissed discovery IDs. Parsed connection fields are reconstructed on load. Writes are locked, atomic, and restricted to the current user. Passwords remain in the original URL; native askpass reads them by configuration directory and device ID without command-line or environment disclosure. Display addresses hide passwords.

The device editor uses one item-driven sheet state carrying the existing device, so presentation and edit identity cannot diverge into the add flow.

Usage and statistics store device IDs, not connection configuration. Built-in usage uses `local`. A source revision invalidates checkpoints after endpoint changes without deleting facts. Removing a connection with retention stops and awaits that device, preserving all collected data and only its ID/name in configuration. Deleting history pauses scheduling, cancels and awaits all local and remote collection, deletes the device's data transactionally, and invalidates remaining source checkpoints for deduplicated replay. Restore scheduling on success, cancellation, or failure.

Use `session_meta.creator_account_id` for task attribution, then the resolved account in the parser checkpoint or a unique known account in the task's collected usage. Resolve the source's Codex login once per scan for otherwise unattributed usage, limit observations and new Skydive hours. A full sync shares the first live local limits response with the scanner after checking the login stamp. The scanner checks the stamp again before using the ID and need not wait for email verification or storage. Standalone local scans and remote devices query their own source on demand. A missing account, failure, or timeout leaves attribution unknown and collection continues. A later scan can query again if it encounters new records without attribution.

The app, CLI, added folders, and SSH sources share this attribution rule. SSH starts Codex on the remote device through the existing Node runtime. The selected root is passed as `CODEX_HOME`. On Windows, check the Codex Store package’s `app/resources/codex.exe` before `codex.exe` and `codex.cmd` on PATH. Connection tests check identity independently. When a scan skips identity lookup, Settings can continue showing the last email observed for the device. Remote progress exposes the scanner’s completed and total file counts.

### Bounded collection and polling

Remote passes yield after 32 changed files or 64 MiB of parsed input, checked at 512-line commits. A compressed object finishes before yielding to avoid repeatedly transferring its prefix. Task catalogs use 512-row pages and yield after 32 pages; each page and its device/source-revision continuation commit together. Fast trace collection yields after 32 pages per source database. Pending metadata resumes regardless of the hourly refresh interval. Optional metadata failures preserve collected usage.

| Result or trigger | Next action |
| --- | --- |
| Changed logs | Check after 2 minutes |
| Unchanged checks | Back off to 5, 15, then 30 minutes |
| Pending history or metadata | Continue after 30 seconds |
| Read or connection failure | Retry after 5, 15, 30, then 60 minutes, with jitter |
| Catalog refresh | Hourly, after changed logs, or on manual refresh |
| Sleep | Cancel active and queued device work |
| Wake or network recovery | Coalesce checks; do not replay missed intervals |

Due sources are ordered by next-check time, then configuration order. Remote timers and network monitoring exist only while an enabled device exists. Full-manifest discovery and incremental directory selection follow the `scan_files` contract above.

Only error-free collection with no pending logs or metadata records a device/source-revision completion timestamp. Settings uses this timestamp for Last sync. Database rebuilds clear these markers. Each completed pass refreshes the displayed timestamps independently of dashboard queries. Fact revisions trigger dashboard updates for pricing and project changes; unchanged polls only update device status. Connection tests do not alter collection results, freshness timestamps, or backoff. Accessible empty sources are successful empty scans.

### File identity and streaming

Recognize both `rollout-<time>-<thread_id>.jsonl` and `rollout-<time>-<thread_id>_<rollout_id>.jsonl`. A revert may create a new rollout for the same task. Archive paths, inodes, and modification times are physical state, not permanent usage identities. If a legacy filename cannot yield a verified UUID, use its normalized source identity without guessing an arbitrary UUID fragment.

Plain JSONL is read incrementally; a partial trailing line waits for the next scan. Completed plain and Zstandard files are skipped when size, modification time, representation, parser version, and verified-copy metadata are unchanged. Plain-file continuation validates the committed prefix and tail hashes even when the physical identity has changed. Replacement preserving both size and modification time is outside this metadata-based change detection. Zstandard files are streamed from the beginning when reading is needed; their decompressed offsets cannot be used as compressed byte seek positions. Interruption, representation changes, detected replacement, or truncation cause reconciliation and deduplicated rescanning.

When plain and compressed siblings coexist in one directory, prefer the plain representation, as Codex does. Do not decompress the sibling for a full comparison. Conflicting candidates in different locations require identity/content checks rather than arbitrary selection. Source disappearance or a revert does not remove previously observed consumption.

### Ownership and matching

1. Resolve turn ownership using `turn_key` and source creation time. Keep the earliest source task and exclude inherited fork copies. If the original arrives later, replace ownership and records transactionally. Missing turn IDs remain task-local rather than enabling speculative cross-task matching.
2. Match within the turn by real response ID or the full legacy cumulative vector, not just total tokens. Old/new dual reports count once; distinct responses with identical counts remain distinct.
3. Validate matched token components, known models, and observed tiers. A conflict rolls back without advancing the cursor. Prefer the identified response as the source position and enrich structured metadata without retaining report copies.

### Model, tier, and project evidence

Bind `thread_settings_applied` settings at the next task/turn start. A persistent setting change cannot rewrite an active or historical turn. Keep explicit-null and missing-field semantics distinct. When pre-context usage has no model, use the following model-bearing context in the same turn and rollout to price it, including after an incremental scan resumes.

Read service-tier evidence from Codex trace records. A matching response ID gives `response.completed` priority over request evidence, which takes priority over the rollout's turn settings. A trace without a response ID can fill a missing tier only for a single-usage turn. Conflicts of equal strength provide no tier. Match device, task and turn as well as the response ID when present. A settings submission ID is not a turn ID. Incremental trace cursors track database/WAL changes; SHM-only changes must not trigger a self-sustaining scan loop. Late evidence reprices affected usage.

### Collection boundaries

`DeviceFileSource` provides manifests and bounded range reads for local, selected-directory, and SSH sources. `DeviceRolloutFile` adapts these ranges to `RolloutFileReading`, whose offsets refer to source bytes. `LocalRolloutFile` provides a direct file handle for local byte streams. `RolloutLineReader` alone handles line filtering, incomplete trailing lines, size limits, and streaming decompression; its cursor counts decompressed bytes. Manifest bounds and source identity checks remain in the source adapters.

`RolloutScan` owns parser state, pending usage/weekly observations, and committed line/offset advancement. The scanner checks cancellation at the same boundaries and submits every 512 lines plus the final batch. Collection prepares checkpoint hashes with bounded source reads immediately before each destination transaction. `UsageStore.commitScan` receives that prepared checkpoint and atomically writes usage, weekly-cycle state, and the cursor; it does not read source bytes. Failed reads or transactions cannot advance a durable checkpoint.

Synchronous Foundation file reads and per-line parsing use autorelease pools inside the asynchronous scan, so temporary objects do not accumulate across files. Progress callbacks are throttled to 200 ms with a final notification. Local and selected-directory catalogs reuse one database connection and desktop-project snapshot per collection pass; each page still uses its own short read transaction. SSH catalog pages transfer the desktop snapshot only once per pass. SFTP reads request up to 128 KiB per packet and accept shorter server responses. Framed subprocess I/O drains available bytes immediately, then waits for pipe readiness off the cooperative executor with bounded cancellation checks, rather than sleeping after every packet.

Task mappings read the newest Codex state database and desktop project catalog. Explicit desktop projectless IDs resolve to `Chat`, and explicit desktop project assignments take precedence over the state database's `threads.project_id`. If the selected assignment cannot resolve a project name, including when a non-null `threads.project_id` has no matching project, the project remains unknown. Without an assignment, use historical projectless output-directory hints, then match the workspace root hint or cwd against the most specific unambiguous saved project root. Do not infer projects from arbitrary cwd basenames. Preserve remote Windows/UNC paths as remote paths rather than resolving them on the local filesystem.

## Pricing

The parser reads `openai.models` from models.dev v2. Text input, output, and cache prices establish the base rates. Apply the text components' context overrides, then their service-tier multipliers. The global API estimate uses the default 30-minute cache-write rate when the source lists both durations. A row supports one long-context threshold. Multiple thresholds and unrecognized text override conditions are unsupported.

Refresh successfully at most once per UTC day for the same catalog version. The first v2 refresh can run on a day that already has a successful v1 refresh. Compare actual rates and context rules when saving snapshots. Save announced rates with their published effective timestamps, and reconcile updates to future entries on a successful fetch. Effective snapshots remain fixed. Where upstream dates lack a zone, use the documented Pacific time for GPT-6.2 Ultrafast. Undated v2 rates start at first observation. Failures preserve existing prices.

Select the latest snapshot effective at the usage timestamp. Retain the earlier-use estimate from legacy daily snapshots and the bundled fallback when no applicable stored rate exists. A dated bundled rate can supersede an older stored estimate when no synchronized schedule exists for that model and tier. A later v2 observation alone does not establish a historical rate. Unknown tier uses standard pricing; a confirmed tier uses its own rates.

```text
ordinary_input = input_tokens − cache_read_tokens − cache_write_tokens
component_nanoUSD = bankers_round(tokens × USD_per_million × 1000)
complete_amount = sum(the four rounded components), only when all are known
```

Use `Decimal` and checked `Int64` operations. Reasoning is already included in output. Long-context rates apply to the entire request when its input is strictly greater than the threshold, not only the excess or a turn's cumulative input. Invalid totals or cache counts cannot be priced as normal usage. Zero components cost zero; unknown/nonzero unpriced components remain null while calculable components remain available.

Store the resolved billing mode on each usage row (`billing_mode` is `plan` or `api`). Repricing reads this field directly. The API estimate uses the effective API tier and context rates, including scheduled rate changes. The plan estimate normally uses short-context rates. For GPT-6.1 Sol before its [subscription waiver announcement](https://x.com/thsottiaux/status/2109430894604026039) at 2026-10-11 23:48 UTC, estimate using the applicable context tier. `UsagePricing.subscriptionMultipliers` lists model and tier pairs where the [published included-usage multiplier](https://learn.chatgpt.com/docs/pricing?codex-pricing-plans=individual#speed-multipliers) differs from API pricing. An override multiplies each effective Standard component rate, including cached input. Unlisted pairs use the effective API tier with the plan's context rule. The estimate uses the general included-usage multipliers because rows record billing mode without the workspace or offer needed to identify special promotions.

A known `token_count.rate_limits.plan_type` marks the current turn in the scan checkpoint and updates earlier usage in the same transaction, including for zero-token events. Auth traces can identify ChatGPT when the rollout omits a plan. Conflicting traces fall back to API unless the rollout confirms a plan. Unknown requests default to API independently of the account's current subscription.

New prices and bundled data mark missing historical amounts for backfill. Shared synchronization preserves populated amounts and components. For a subscription rule change, bump the pricing algorithm version and select the affected historical plan rows for synchronization to refresh while preserving populated API amounts. Replay preserves applied pricing when it only enriches non-pricing metadata. The explicit `reprice` command recalculates historical costs using the same effective-time lookup. `sync-prices` updates the catalog; shared synchronization updates usage and caches.

## API and limits

### Account limits and cloud summaries

Use a short-lived Codex app-server stdio session. An explicit CLI path is exclusive. On local and remote Macs, search Codex.app before ChatGPT.app. For each app, check `/Applications` then `~/Applications`, trying `Contents/Resources/codex` then `Contents/Resources/codex-cli/bin/codex`. Follow with the process PATH, `/opt/homebrew/bin`, and `/usr/local/bin`. Keep the first executable path for each resolved target. Try the next candidate only if launch or initialization fails. Cancellation stops discovery. Once initialized, keep the same session for all requests.

`cloud_usage` stores one normalized usage record per account and UTC date. The responses have no per-request log positions or conversation IDs. Overview, cycle, and CLI queries read these records directly, outside the local statistics cache. Overview and Plan Usage list distinct account IDs from local usage and completed cycles, including cloud records only when enabled.

For desktop activity attributed to the cloud, local rows on the same UTC date for the same or unknown account leave that amount in the Cloud view only. Re-evaluate overlap at read time. Add the same eligible cloud amount to the local subscription and API estimates. Model attribution allocates cost without changing the reported token components. For GPT-6.2 Sol and Astra from 2026-11-25, estimate USD 0.04 per reported credit. Account-wide speed data cannot identify the speed for a specific client and does not change this estimate.

Only start cloud sync after opt-in and a live account confirmation. A cached limit snapshot cannot trigger it. Check once per account after launch or opt-in, then at 06:00 and 14:00 UTC. Compare attempt times in whole minutes, skipping scheduled checks less than eight hours apart. Keep attempts in memory, including failures. Do not replay missed checks.

Use a separate Codex app-server session to request `getAuthStatus` with `refreshToken: false`. Verify the token's account and keep the token in memory. Send `User-Agent: TokenTick/<app version>` on both direct GET requests to `chatgpt.com`. Read `daily-workspace-usage-counts` first. Only request `daily-token-usage-breakdown` for a range with relevant web or mobile usage or desktop credits that may include Cloud tasks. Any failure, including HTTP 401, ends the attempt without refreshing credentials, retrying, or advancing the saved date.

Fetch up to 30 UTC dates per attempt. Start with the last 30 dates including today, then resume two days before the last successfully requested end date. Stop at today or the 30-date limit, whichever comes first. Commit the requested end date and timestamp with the records, independently of `api.json`. Empty days and omitted clients leave existing records intact. Explicit zero usage clears that client's previous usage. Desktop credits without model attribution clear the previous desktop estimate. An unchanged single-model record can retain its attribution when the model is missing. Changed counts or credits never inherit a previous amount. Cloud writes invalidate only queries that read cloud data.

### Historical cycles

Accept only the main `codex` bucket with a duration of 10,080 minutes. Exclude inherited/fork replay, expired observations, and implausible future boundaries. Merge reset timestamps within 60 seconds of a fixed anchor, not an indefinitely drifting chain of adjacent timestamps.

Order windows by first observation even when source files arrive out of order. A new window after the previous observation but before its planned deadline ends the old cycle early; otherwise the scheduled deadline ends it naturally. If an idle deadline overlaps a different window for the same account, use the latter window's first observation once it has positive usage and the entire idle group remains at zero. Persist completed windows with observed positive usage.

Minimal last-window summaries reside in parser checkpoints and commit with usage and ended cycles. Restore those before processing new files. These recovery summaries do not establish a current login or replace a live API snapshot.

Cycle usage is grouped by the earliest known start of each turn, falling back to occurrence time, within the cycle's half-open interval and matching account scope. This is an attribution rule, not per-response splitting at a reset boundary.

Plan usage also displays the shared current main seven-day snapshot above history. Current-cycle reads match the resolved account and reset deadline within 60 seconds and query local facts with history's turn attribution and cost rules. The same resolver can expose a pending all-zero early reset to the live UI when collected logs and the API-confirmed deadline for the current login agree. This display range expires at the old cycle's scheduled end or when observations invalidate it. The previous cycle remains pending until normal completion rules apply. API confirmation and the provisional range exist only in memory. Missing boundaries leave local totals unknown. Percentage and expected reset come from `ApplicationModel.currentLimits`; the shared range and task cancellation prevent late totals from appearing under a different boundary.

Completed-cycle details reuse the cycle row from the history list. With cloud usage enabled, read only the cloud aggregate using the selected row's account and full-precision boundaries.

### Live account and forecasts

Read `account/rateLimits/read` once per refresh. Reuse a confirmed email in memory while the account ID and auth-file metadata match. Otherwise, call `account/read` for the email. If the routed workspace differs, keep the limits and omit the email. Only a legacy profile with an email but no routed workspace ID needs a second limits read and matching auth-file metadata to confirm the email. Check login evidence again before publishing the snapshot and after acquiring the database write lock.

`CurrentLimitSession` uses a generation to reject results started before a login-environment change, even if the user switches back to the same account. Live snapshots remain in memory; a sanitized display snapshot is also atomically saved in `api.json` by `LocalDisplayCache`. Startup restores it only when the Codex root and auth-file metadata still match. Restoration preserves observation time and neither enables log ownership inference nor seeds forecasts. API transport failures retain the displayed snapshot; confirmed missing identity clears it and removes the cache. Preserve same-session stale cards while silently refreshing on main-window activation after 15 minutes; do not reuse stale predictions.

Logs can update only API-confirmed windows with matching duration/reset (60-second tolerance), increasing observation time, and nondecreasing percentage. They must be at most five minutes old and from the current session, excluding inherited replay. Unknown/new boundaries require API confirmation. Retained additional windows are not new forecast observations.

`LimitForecastHistory` groups by account and window identity, retaining at most six hours and 360 samples per series. Reject future/nonincreasing timestamps. A gap over 15 minutes, a decrease in percentage, or a changed duration/reset restarts sampling. Forecasts bootstrap from `last_percent / (last_time − inferred_start)` when elapsed time is positive. Starting with the second sample, blend the cycle average with recent consumption using `weight = min(1, sampled_seconds / 600)`. Compute the recent contribution as `percent_delta / max(600, sampled_seconds)` to damp short intervals and percentage rounding; at ten minutes the recent rate has full weight, without a sample-count gate. Both rates require the latest point to be no older than 15 minutes and use its observation time rather than advancing the rate denominator with the display clock. Cached display snapshots do not seed this initial estimate.

```text
cycle_rate = last_percent / (last_time − inferred_start)
weight = min(1, sampled_seconds / 600)
rate = cycle_rate × (1 − weight) + (last_percent − first_percent) / max(600, sampled_seconds)
exhausts_at = last_time + (100 − last_percent) / rate
remaining_at_reset = max(0, 100 − last_percent − rate × (reset_time − last_time))
forecast_progress_difference = last_percent − 100 × (last_time − inferred_start) / duration
display_progress_difference = window.used_percent − 100 × (now − inferred_start) / duration
```

Zero rate does not predict exhaustion; 100% is exhausted. Invalid/reset-expired windows do not predict. The forecast retains an observation-time comparison. The UI independently uses `CurrentLimitWindow.expectedUsedPercent(now:)` for both the green time marker and the **Ahead** (positive) / **Allowance** (nonpositive) label, without requiring forecast samples. `LimitProgressBar` always maps used percentage to left-to-right fill and marker positions; the remaining/used preference affects percentage text only. Its accessibility label always describes used percentage. Neither tokens nor costs participate in these formulas.

## Queries and synchronization

CLI date bounds are inclusive local calendar dates converted to half-open UTC intervals. Overview Today is `[local midnight, now)`; 7/30/90-day and one-year ranges are `[now − days × 86400, now)`, with 365 days per year. Calendar midnight respects DST. Records without precise timestamps are excluded from exact rolling ranges but retained in Lifetime.

Use the same range for summaries, charts, groups, and drill-down. Overview reads its sections in one database snapshot. Trend grouping is daily, Monday-based weekly for one year, or monthly for Lifetime.

Overview and the Task table resolve spawn ancestry per device in SQLite and rank root conversations before applying a limit or offset. Aggregate each contributing thread once, using current per-device thread statistics for unfiltered calendar queries and usage facts for exact ranges or intersecting filters. Build the selected trees from those contributions, including ancestors whose own records did not match. Unresolved threads remain standalone. CLI thread groups retain individual task IDs.

Overview counts distinct non-null thread IDs across filtered contributions before pagination, excluding threads with a recorded parent on their device. The recent list's timestamp requirement applies only to ranking.

In Recent conversations, the device ID comes from the same source as the displayed thread metadata. A branch uses its most recent contribution, and its own usage row uses its most recent direct contribution. Overview resolves non-local IDs to configured or retained names at display time.

Branch drill-down carries the contributing device and thread pairs, the original filters and a record ID upper bound from the read snapshot. This keeps appended requests from shifting open pages. The same scope drives the model breakdown and request list. Window-owned disclosure state is separate for Overview and Usage details. Search expansion does not overwrite manual disclosure choices.

The usage-mode ring groups requests by the context tier from the selected price calculation. When a context waiver applies, a subscription Fast request over the API threshold belongs to Fast in the allowance estimate and to Fast + long context in the API comparison.

Apply intersections, literal search, stable sorting, and pagination in SQL. Count groups after aggregation with the same snapshot/filters as the page. Never sum a limited page to produce a global total. Filter choices depend on date/timezone/account scope but ignore selected project/model/search to avoid locking users out of alternatives.

`UsageSynchronizer` fetches API limits and scans logs concurrently. Validated API limits are published before waiting for the database write lock; only synchronization status and completed weekly-cycle maintenance use the existing write coordination. After both sources finish, synchronization refreshes prices, reprices if necessary, and refreshes statistics according to scope. `remote` selects API and prices. Source errors remain independent; cancellation propagates to background work.

| Trigger | Schedule |
| --- | --- |
| Filesystem changes | Coalesce for 2 seconds, with at least 1 minute between local scans while the app is active and 5 minutes while inactive; activation changes recalculate the delay from the previous scan start |
| Menu opens | Advance one pending local scan, keeping the existing selection and waiting for any in-flight synchronization or cancellation quiet period |
| Full local discovery | Startup, manual refresh, source-data invalidation after device deletion, or an explicit FSEvents rescan/root-change/lost-event notification; no periodic full scan |
| Watcher failure | Report the error and stop automatic local collection; no automatic retry or polling fallback |
| Ordinary API refresh | Check 5 minutes after the last API start while this Mac has recorded Codex work in the last 5 minutes, otherwise check 30 minutes after the last start |
| Accepted main-limit logs | May defer API until 5 minutes after the observation, at most 30 minutes after the previous API start and no later than a confirmed main five-hour or seven-day reset |
| Main reset deadline or login change | Combine a due limit check with ordinary synchronization when both are due. At a known reset, schedule one follow-up five minutes after the first attempt in case it fails or returns the expired window. Cancel the follow-up when the API confirms a new window or the login changes |
| Successful price refresh | Once per UTC day |
| Cancellation | At least 60 seconds of quiet time |
| Wake | Keep the existing watcher and process queued changes and due checks without replaying missed timers or forcing a full scan |

Only one synchronization runs at a time; additional work is coalesced. Current-schema WAL readers query committed facts without waiting for a complete scan. Cache rebuilds and schema recreation retain cross-process write coordination.

The built-in local source establishes its FSEvents stream before startup discovery. It retains changed log directories until the next collection pass, including historical directories; file events select the parent directory and directory events select that subtree. Metadata-only events collect task/account/Fast metadata without enumerating rollout directories. SQLite shared-memory events remain excluded to avoid read-triggered scans. Changes arriving during collection remain queued for the next pass. Failed or cancelled selections are retained for the next event or manual refresh rather than automatically retried. A configured-root change starts a new watcher and full discovery; manual refresh and CLI collection remain full scans. Added remote/folder devices retain their separate polling policy.

For ordinary limit refresh, use the existing FSEvents stream to count writes and creation events on `rollout-*.jsonl` files under `sessions/`. Renames alone, directory events, rescans, and changes to archived files, databases, or metadata do not indicate recent work for this schedule.

Unchanged rollout files retain their scan checkpoints without writes; moving a file updates its source path. Synchronization refreshes statistics only when their revision is stale, rebuilding affected dates through the existing invalidation markers. Explicit statistics rebuilds still replace the full cache. Synchronization waits for the write lock, while UI queries fall back to committed facts if another writer holds it.

## UI and localization

`TokenTickApp` owns the Settings sidebar selection. The app menu replaces the standard About command, selects About, and calls `openSettings()` to present the same Settings scene.

General settings stores `appTheme` in UserDefaults through `@AppStorage`. `AppTheme` applies the selected appearance through `NSApp.appearance` at launch and when the picker changes; nil restores system appearance across windows and the menu-bar panel. Debug-only `TOKENTICK_APPEARANCE` overrides remain process-local.

Window-owned detail state preserves filters, grouping, pagination, and selected cycles across navigation. Request/statistics sheets hold their opening snapshot. Cancel old asynchronous work and check generation before assigning results. Unchanged background results must not replace content or clear hover/scroll state.

The menu-bar label uses cached template images, not a nested periodic `TimelineView`; repeated label invalidation can cause host layout churn. The menu chart maps tokens and costs independently for rendering, but tooltips retain original units. Missing amounts break the cost line. Menu averages divide by actual elapsed days; overview averages use the covered chart buckets, including empty buckets.

Overview and the menu read the same report snapshot for a matching period, account, and timezone. One in-flight query or cached report serves both views when it covers the requested sections. The menu requests totals and a 30-day trend. Overview also needs model breakdowns and recent conversations, which are read in the same transaction as its totals and trend. An active Overview or open menu advances the shared cutoff at most once a minute. Closing the menu stops its report requests. The menu keeps available totals and charts visible while refreshing and shows an error alongside them if the refresh fails. An existing cycle total remains labeled with its own start date while the matching account's new cycle loads.

The menu and Overview use the same inferred start and account for current-cycle usage. Missing cycle evidence selects the rolling seven-day query.

Use English internal identifiers and localize display titles separately. App strings live in `TokenTick/Resources/Localizable.xcstrings`; Core strings live in `TokenTick/Core/Resources` and load through `Bundle.module`. English is the fallback, Simplified Chinese follows macOS preferences, and cumulative history is labeled Lifetime. Chinese translations and multilingual test fixtures are intentional data.

See [Codex disk-space analysis](requirements.md#codex-disk-space-analysis) for the product behavior and the [README](../README.md) for a screenshot.

TokenTick database/WAL/SHM sizes remain in About only, read without checkpointing. The Storage page does not query or display them.

`Core/DiskSpace/CodexStorageScanner.swift` runs `/usr/bin/du -k -P -d 1` over the root's immediate entries, including hidden entries. Arguments are passed directly to `Process`, not through a shell. System KiB totals are converted to bytes for display. This provides an approximate snapshot without reading file contents, decompressing records, following symbolic links, or maintaining a separate hard-link accounting algorithm. Only root-entry totals and one level of subdirectory totals are retained; individual descendant files are located through Finder. The root directory's own metadata is excluded.

Storage scanning includes the configured projectless directory in the system scan; an absent directory contributes zero. If it is nested inside Codex home, its bytes are deducted from its containing category to prevent double counting. Generated images and visualizations share one category. Worktree and projectless child directories are retained for drill-down; conversations show their two root directories. Remaining root entries form Other data, ordered last.

Root names `sessions` and `archived_sessions` map to conversations; `worktrees` to worktrees; `log`, `logs`, and `logs_*.sqlite` sidecars to logs; `plugins`, `skills`, and `skills.disabled` to plugins/skills; `generated_images` and `visualizations` to generated content. The configured projectless directory has its own category. Everything else, including hidden files and backups, maps to other data. Categories and entries sort by allocated bytes descending, with stable name tie-breakers; Other data always sorts last. A nonzero process exit or diagnostic output marks the snapshot as incomplete; available totals remain visible. Only the first 20 diagnostic lines are retained. Missing or unreadable roots contribute zero. Scan diagnostics are not displayed; available system totals remain visible and unavailable sizes display as zero. Cancellation terminates the child process and discards its incomplete output.

`CodexStorageModel` owns a utility-priority detached scan, cancellation propagation, the latest snapshot, and page expansion/scroll state. Application startup only restores the cached snapshot; it does not scan. The first entry into the Storage page per app launch, or requesting Refresh, starts a scan independently of the database and usage synchronization. One scan runs at a time. The scanner consumes complete UTF-8 lines from the output pipe and publishes live snapshots at most every 200 ms as output arrives. Before a parent total arrives, completed child totals provide a lower bound; the parent total replaces that sum rather than adding to it. Live categories use declaration order and entries use path order to avoid size-driven reordering during scanning. The previous completed snapshot remains visible until the first progress update and is restored on failure or cancellation. Progress snapshots are never cached; only a completed scan replaces the saved snapshot. Canceled scans never publish partial success. The latest snapshot is atomically saved to `storage.json` beside the TokenTick database. Startup restores it when the Codex and configured projectless roots match, then waits for entry into the Storage page before scanning; UI state stays in memory. Older storage snapshots without newly added categories or a projectless root remain displayable until the background scan replaces them; missing categories are not filled with zero estimates. Missing or malformed cache files are ignored and cache write failures do not block live results. Overview displays the same snapshot below model usage (also available with no usage records); the main-sidebar Storage page exposes directory drill-down, copyable paths, and Finder reveal. Last-scan time and Refresh appear at the top right; the refresh button becomes a spinner and the timestamp is replaced by a localized scanning label during scanning.

## Diagnostics

The app starts ActivityLog beside its selected database. A serial utility queue appends JSON lines to `Logs/YYYY-MM-DD.jsonl` with UTC timestamps and local calendar rotation. Keep today and six preceding days, reserving space within each 1 MiB file for a truncation marker. Writes are best effort and independent of database locks. Detached workers inherit an anonymous batch ID for each run. Request events represent completed attempts, including failures and cancellations. Count HTTP report attempts separately from skipped reports and app-server RPCs.

Cloud errors use fixed authentication, report, decoding and storage stages. Capture status codes without response content. Account fallback failures are warnings and allow collection to continue. Device failures use fixed categories without SSH output or addresses. Repeated offline retries and ordinary timing events stay local. The CLI emits RPC diagnostics on standard error and preserves machine-readable standard output.

`TokenTickTelemetry` isolates Sentry Cocoa from Core and the CLI. The app initializes it at launch with the TokenTick project DSN. Release names use `<bundle ID>@<CFBundleShortVersionString>+<CFBundleVersion>` and distribution uses the build number. Debug builds use `development`; Release builds use `production`. The SDK supplies a persistent anonymous installation ID for both errors and automatic foreground sessions. Background-only menu-bar time does not imply a new active session.

Handled database, synchronization, and main usage-query failures report operation, error type, numeric code, and a credential-redacted error description. Partial synchronization failures emit individual events with a fixed reason and operation (executable discovery, app-server initialization, limits, validation/storage, log scanning, prices, repricing, or statistics). Known Codex errors distinguish missing executables, timeouts, process exits, invalid/oversized responses, invalid statistics, and the actual RPC code. Account changes and missing identity are warnings. Partial log scans report per-reason counts (parsing, file reads, enumeration, identity, conflicting copies, catalogs, and Fast evidence); empty source directories do not emit errors. Price diagnostics preserve HTTP status and fixed validation reasons. Repricing reports invalid-usage and amount-overflow counts without usage records. RPC failures retain the server error message; request failures include the method and elapsed milliseconds, and decoding errors include a fixed failure category. Log-scan events retain one representative file name, line number, and error per reason. Error details preserve paths and diagnostic text, redact common credential assignments, authorization values, API-key prefixes and URL passwords, and are capped at 2,048 characters. Redaction is pattern-based rather than a guarantee against arbitrary secrets in free text; full responses, stderr and arbitrary userInfo are not attached. Details and timings do not affect fingerprints. Fingerprints separate operations and error reasons instead of merging every synchronization issue. Cancellation is excluded. The final event filter removes requests, extras, breadcrumbs, user details except the anonymous ID, device names, and native exception reasons; crash types and stack traces remain available. App-hang tracking is disabled because the menu-bar process can remain inactive or asleep. No tracing, profiling, or replay is enabled.

App boundaries also report history/filter/detail queries, storage enumeration and partial scans, disposable cache I/O/decoding, file-watcher degradation, login-item registration, CLI installation, and Sparkle update failures. Storage and cache diagnostics use Core callbacks; Core never imports Sentry. Cache misses, account/root mismatches, missing optional directories, task cancellation, no available update, update cancellation and deferred update authorization are expected outcomes. Optional account-profile failures are warnings. Watcher warnings fire on transition into a degraded state. All handled events share a thread-safe in-memory limiter: one event per fingerprint per five minutes, at most 256 tracked fingerprints; native crashes and sessions bypass it. Counts are tags rather than fingerprint components. Raw caches, stderr and full remote responses are not attached.

In Sentry, filter to `environment:production`. Use Issues for errors and Release Health / Session Health for active users and version adoption. For the sessions API, request `field=count_unique(user)` and `groupBy=release` over the desired date range; omit grouping for the overall distinct count. A user active on two versions appears in both version groups, so do not sum those groups as distinct users. Error-event user counts alone exclude error-free installations.

Source SQLite open failures include the actual database path, extended SQLite code, and existence, directory, readability and writability checks for the database, WAL, SHM and parent directory at failure time. These checks are diagnostic snapshots, not proof of the cause; connections remain read-only with their existing busy timeouts. If macOS cannot open the thread catalog in WAL mode and both sidecars are absent, the catalog reader may use a read-only in-memory copy of the main database. It checks that the file stayed unchanged and that neither sidecar appeared during the copy. The copy is discarded when the catalog reader closes. Handled errors retain up to four causes with domain, code, credential-redacted description and failure reason (each text field is bounded to 2,048 characters). Network error URLs omit credentials, query strings and fragments. Arbitrary error userInfo and response bodies are excluded; cause details do not change issue grouping.

Native crash symbolication requires uploading matching release dSYMs to the Sentry project. No Sentry auth token is embedded in the app; the public ingestion DSN is sufficient for event and session delivery. The release workflow retains the matching app dSYM as a 90-day Actions artifact and uploads it through `sentry-cli debug-files upload --wait` when the repository secret `SENTRY_AUTH_TOKEN` is configured. Use a dedicated CI token with debug-file upload permission. Missing credentials produce an explicit workflow warning; source bundles are not uploaded. Upload failures fail the release job before publication.

## Development

Use Xcode with a macOS 26 or newer SDK. App and CLI are Xcode targets, not SwiftPM executable products.

```sh
# Build, stop only this checkout's Debug process, launch, and verify startup.
./script/build_and_run.sh --verify

# Build the CLI without launching the app.
xcodebuild -project TokenTick.xcodeproj -scheme TokenTickCLI \
  -configuration Debug -destination 'platform=macOS' build

# Test shared logic, or select a relevant suite.
./script/test.sh
./script/test.sh TokenTickCoreTests/UsagePricingTests
```

Set `TOKENTICK_TEST_NODE` to a local Node executable with `node:sqlite` to enable metadata query contract tests; otherwise those tests are skipped. With Docker running, `script/test_remote_ssh.sh` exercises SSH collection, incremental reads, compressed logs, project changes, and connection-test isolation using temporary keys and a loopback-only container. Its synthetic runtime layout does not establish compatibility with every real Codex installation or login shell.

For an app build without launching or stopping processes, use the same `xcodebuild` command with `-scheme TokenTick` and `PRODUCT_BUNDLE_IDENTIFIER=com.yeliex.tokentick.debug` to isolate Debug preferences. The run script also supports `--debug`, `--logs`, `--telemetry`, and `--preview-limits`.

All local builds, tests, and Release packaging use Xcode's default DerivedData. Leave build locations unset. Read `BUILT_PRODUCTS_DIR` from `xcodebuild -showBuildSettings` to locate products. The test script runs the package workspace's `TokenTick-Package` scheme so both test targets use Xcode's build and test directories.

For CLI validation, use `--database` with a database in a temporary directory outside the repository.

Debug app entry defaults to `~/Library/Application Support/TokenTick-Debug/usage.sqlite` before model initialization when `TOKENTICK_DATABASE` is absent, including script, Finder, and UI-automation launches. For explicitly isolated app validation, pass `TOKENTICK_DATABASE` in its launch environment and use `TOKENTICK_AUTOSYNC=0` to disable startup autosync during inspection. Debug builds additionally support `TOKENTICK_APPEARANCE=light|dark` for process-local appearance checks; Release does not. Do not assume a shell export is inherited by an app launched through LaunchServices.

### Schema policy

TokenTick is pre-release. Maintain one current schema definition, with GRDB configured to erase a changed development schema and rescan original logs. Do not add compatibility migrations, old preference aliases, or old report-format defaults. Checkpoint version checks still protect interrupted scans and must not be confused with a product migration chain.

Use isolated databases for rebuild verification. Source logs remain read-only.

### Verification

Choose tests based on changed behavior: scanner/identity tests for ingestion, pricing tests for money, current-session/forecast tests for limits, and query/statistics tests for aggregation. Compile both targets when shared contracts or executable text changes. Exercise relevant native UI flows after UI changes, including English/Chinese display when identifiers change.

For documentation or script changes, check relative links, shell syntax, and distribution README extraction. Keep one-off validation scripts, measured evidence, diagnostic logs, and audit databases in the conversation directory or a temporary directory outside the repository. Public docs describe durable contracts, not past test counts or a transcript of implementation steps.

## Packaging and release

```sh
# Local Developer ID-signed distribution; does not install or publish.
./script/package_release.sh

# Notarize with credentials previously stored by notarytool.
TOKENTICK_NOTARY_PROFILE="<keychain-profile>" ./script/package_release.sh

# Explicit marketing version and increasing build number.
./script/package_release.sh 0.1.1 3

# Generate an appcast next to the App-only archive printed by the packaging script.
# The output directory must not already exist.
./script/generate_appcast.sh "$UPDATE_ARCHIVE" "$RELEASE_NOTES" "$(dirname "$UPDATE_ARCHIVE")/appcast"
```

The app and CLI use distinct target and scheme names (`TokenTick` and `TokenTickCLI`) so both can coexist on case-insensitive filesystems. Both read `CFBundleShortVersionString` from the shared `MARKETING_VERSION` build setting. Xcode embeds the CLI’s Info.plist in its executable. Packaging checks both CLI copies against the app version.

The app target depends on `TokenTickCLI` and embeds its signed executable at `Contents/Helpers/tokentick`. An adjacent resource-bundle symlink lets the embedded CLI use the app’s shared Core resources; standalone distribution still requires its adjacent Core resource bundle. Settings creates `/usr/local/bin` if needed, installs an absolute symbolic link at `/usr/local/bin/tokentick`, and refuses to replace existing filesystem entries. Moving the app after installation requires removing the old link and installing it again.

Packaging builds arm64 Release app/CLI, signs and verifies them, and generates a full distribution plus `TokenTick-<version>.zip` containing only the app, with SHA-256 files. The full distribution includes the CLI's Core resource bundle, dependency licenses, signature details, and `BUILD.txt` recording revision, dirty state, toolchain, and architecture.

The packaging script extracts **`## Installation`** from the root README through the next level-two heading. Keep that section self-contained, preserve the extraction contract, and update the script if the heading changes.

Debug builds do not create a Sparkle updater and omit update controls from the app menu and About settings. Release builds retain automatic and manual update checks.

Sparkle handles app updates using the feed configured in `TokenTick/Resources/Info.plist`, with hourly checks enabled by default. The app-linked CLI updates with Sparkle; independently copied CLI installations are updated manually. A feed URL in source is not proof that a release has been published.

Each distribution gets a fresh directory under Xcode's Release products. Build logs in the project's DerivedData logs include Xcode timing summaries and use distinct App/CLI filenames on case-insensitive filesystems.

Pushing a `vMAJOR.MINOR.PATCH` tag triggers `.github/workflows/release.yml` on `macos-26`, creates notes and a signed appcast, and publishes the latest GitHub Release. The marketing version comes from the tag; `CFBundleVersion` comes from `GITHUB_RUN_NUMBER`. Keep build numbers increasing when changing the workflow.

Release checkout includes full history and tags. `script/generate_release_notes.sh` lists commit subjects and links since the preceding reachable version tag (all history for the first release), followed by a full changelog link. GitHub Release and Sparkle use the same generated Markdown, including commits made without pull requests.

Actions uses `SPARKLE_PRIVATE_KEY`, matching `SUPublicEDKey` in Info.plist. The appcast script receives CI signing material through `TOKENTICK_SPARKLE_PRIVATE_KEY` and passes it over standard input; local signing uses the `tokentick` keychain account. Do not print, commit, or routinely regenerate the private key.

Release builds use Developer ID Application signing; Debug builds use Apple Development signing. Sign nested components inside-out with hardened runtime and secure timestamps. Keep the bundle identifier and signing team stable across updates, and preserve Sparkle's separate Ed25519 update key.

Set `TOKENTICK_NOTARY_PROFILE` to notarize local packages; otherwise they remain unnotarized, as recorded in `BUILD.txt`. CI requires successful notarization and Gatekeeper validation before publishing. Required repository secrets are declared in [the release workflow](../.github/workflows/release.yml). Creating a local package does not authorize tagging or publishing a release.

## Reset reminders

`LimitResetDetector` compares fresh API snapshots for the same known account, plan, main bucket, and five-hour/seven-day window. It keeps a fixed 60-second reset-boundary tolerance, ignores backward boundaries and nonincreasing observation times, and requires prior positive usage. A forward boundary after the old deadline confirms a natural rollover; an early rollover also requires usage to fall from above 1% to at most 5%. An API response that still shows the same expired boundary retains the baseline while waiting for a new window. Account/login/plan changes and missing windows discard baselines. Detection is in memory and never seeded from display caches, so restarting does not replay an old celebration. Login-generation checks reject late API results, and the delivery controller invalidates queued effects on login changes or reminder enable/disable changes.

`ResetReminderController` uses UserNotifications authorization and normal active-level delivery, including foreground banners. It never requests time-sensitive or critical delivery. The reminder preference does not imply system permission; Settings exposes permission denial and retries. `ResetCelebrationController` owns a temporary nonactivating, click-through AppKit panel on the system primary display with SwiftUI Canvas particles. The panel closes after three seconds; Reduce Motion suppresses effects.
