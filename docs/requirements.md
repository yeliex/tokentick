# Product requirements

This document defines TokenTick's product scope and behavior for users and maintainers. The [README](../README.md) covers installation and CLI examples; [architecture and maintenance](technical-design.md) explains the implementation.

## Scope

TokenTick helps Codex users understand local token consumption, estimated API-equivalent costs, and subscription-limit usage. It targets macOS 26 or later on Apple Silicon, with a native SwiftUI app and an independent CLI sharing Swift Core and SQLite.

The current app has three main pages: Overview, Usage details, and Plan usage, plus a menu-bar panel and a separate Settings window. Codex disk-space analysis is agreed future work, described below; it is not a current feature.

The scope excludes other model providers, Intel support, a cross-platform CLI, a cloud synchronization service, and an independent background daemon. Amounts are estimates based on public model prices, not subscription charges.

Outside Plan Usage, show an API amount only when it differs from the primary estimate for the same usage. Keep the comparison as secondary text and trend lines on the primary estimate. Explain the estimates in a tooltip beside the cost heading in Overview and Plan Usage. The model usage chart offers API pricing when the shares differ. Usage details can show both columns. A known ChatGPT plan in the same device, thread and turn or matching ChatGPT authentication selects the included-plan estimate. Apply published model-specific subscription speed overrides to dated Standard prices. Where there is no override, use the dated API service tier. Apply subscription context rules at the request time, including the dated GPT-6.1 Sol waiver. API and unknown usage use the API estimate for both amounts. API value applies the request's API service tier, context tier and cache prices. The observed allowance percentage comes from Codex.

## Remote devices

The app supports multiple user-configured SSH connections and selected Codex folders. They share local parsing, pricing, historical-cycle recovery, and deduplication. Remote configuration and collection are app-only. Collection progress shows completed and total files. Current-account limits use the built-in local login. Storage analysis remains local-only.

- Settings presents one card per device, with a name, address, connection test, sync, pause, edit, and removal actions. One plain-text address field accepts an SSH URL or the path filled by Use Local Folder. The add/edit sheet can test the current address before saving. Saved displays hide the password. Connection addresses always come from the user.
- Save the original URL, including an optional password, in the connection configuration. Use existing system SSH settings. When a password is supplied, try password and keyboard-interactive authentication before key authentication; other methods remain available as fallbacks. An explicit SSH path wins; otherwise use the remote `CODEX_HOME`, then the remote user's `.codex`. Use selected folders exactly as chosen, without searching for a nested `.codex`. Accessible empty directories are successful empty results. Selected SMB mounts cannot supply the required SQLite access and report an actionable error.
- The built-in source is `local`; every added source has a stable device ID, even a folder on this Mac. Editing preserves the ID and history. Changing the endpoint invalidates reading progress; renaming or changing only the password preserves it. Device identity describes the collected source, not a proven execution location.
- Deduplicate usage globally, excluding device identity. Prefer local copies, then the earliest configured device, with stable IDs breaking ties. Keep titles and projects separately for each task and device, including reassignment and clearing. Attribute usage to the log’s `creator_account_id` or the previously resolved task account. When neither is available, check the source’s Codex login at most once per scan. Keep the account unknown if the lookup fails or returns no account.
- Overview shows the account filter only when usage has multiple known accounts and filters across all devices; the menu-bar usage follows that selection. Unknown-account usage remains separate. Usage details retain device filters carried into drill-down and export, including configured devices without usage and removed devices with retained usage, regardless of the selected date or account. Removed devices without usage are omitted, and a stale selection returns to All devices. Only reveal logs in Finder for accessible local or configured-folder sources.
- Connection tests are one-time access and identity checks, independent of collection, saved facts, synchronization status, and polling schedules. Background collection reads incrementally, backs off when unchanged or unavailable, and resumes interrupted history import. Show partial coverage and errors without discarding collected data.
- Removing a connection offers to retain all collected data or delete that device's data. Retention preserves facts, task mappings, checkpoints, completion records, and the display name; both choices remove connection details and stored credentials. Remaining sources can collect shared events again after deletion. Pausing retains data. Rebuilding the database preserves connection configuration.

## Usage records and attribution

The built-in local source performs full log discovery at app startup and on manual refresh. During normal operation, filesystem notifications select changed directories, including historical ones, with at least one minute between automatic scans while the app is active and five minutes while inactive. Opening the menu advances one pending local scan. No periodic full scan runs. Explicit filesystem notifications requiring a rescan trigger full discovery. An unavailable source or failed watcher reports an error without automatic watcher retries or polling fallback. Preserve the watcher across sleep and keep changes received during collection for the next pass.

- Retain each valid usage event with its available response ID, turn ID, source ordinal, timestamp, UTC date/hour/minute, model, token components, applied prices, and source location.
- Preserve real source identifiers. Missing historical IDs remain null; do not generate a response ID from a turn or ordinal.
- Across tasks containing the same turn, retain only the source task created earliest. A fork's new turns count normally. Discovering the original later changes ownership transactionally without adding duplicate consumption.
- Count old and new reports of the same consumption once. Equal token counts alone do not make two distinct responses duplicates.
- Include unknown-account usage in global totals. Local and remote collection use the same task-account rule. Remote sources use their own login, never the built-in local login. Keep the resolved account when resuming an existing task. Historical limit cycles use the same task account: copies from the same account merge, while different accounts remain separate.
- Keep unknown models in token totals and expose incomplete pricing. Missing values and zero are different.
- Use the latest task title and project mapping. Project renames or reassignment update historical grouping without changing tokens or timestamps. Projects with the same resolved name share a group.
- Resolve projects from Codex's saved projects and explicit task assignments. An arbitrary working-directory basename is not a project. Explicit projectless tasks use the `Chat` group; missing information alone is not proof of projectless status.
- Overview counts distinct main conversations with their own requests in the selected scope. Subagent requests contribute to the request count but do not increase the conversation count. Combined uses local records for both counts. Cloud omits both.
- Group explicitly spawned subagents under the parent conversation. Keep each agent's usage attributed to its own task and inherit the parent's project. Show the recorded nickname and a Subagent label in the tree. Forks remain separate conversations.

### Skydive activity

- Use the same rules for local and remote collection, including Windows over SSH. Prefer recorded active seconds for each hour. Estimate uncovered hours from task events, and replace estimates when recorded time becomes available. Never add a cloud balance difference as missing activity.
- Attribute new hours to the source device's confirmed Codex login. Keep earlier hours under their original account when the login changes.
- In Local and Combined Overview, show Skydive time after the request and conversation counts when available. Show the duration in place of the token total for Skydive-only usage. Cloud omits the duration.
- In Recent conversations and the task list, show one **Skydive** entry per device per day in the selected statistics time zone. Use the existing device field and filters. Expose hourly time, its source, related task times and cost in details. Include Skydive in model usage and cost shares. It contributes no tokens, requests, conversations or token share.
- Use full USD prices per active minute, prorated by the second. Default costs $2 and Fastest costs $20. Leave unknown speeds unpriced. Add the time charge once to both subscription and API totals, including weekly costs. Leave the individual API price empty.

## Collection and privacy

Local activity, archived logs, reverted rollouts, forked histories, remote histories already saved locally, and compressed logs are collection inputs.

Each operation reads the process's current `CODEX_HOME`, defaulting to `~/.codex` if empty or unset, and fixes that root for the operation. There is no app directory picker or `--codex-home` option.

Prefer the device's bundled Codex CLI over standalone installations, with Codex.app ahead of ChatGPT.app on macOS. Use an explicit `--codex-bin` exclusively. Automatic discovery may try another installation only when startup or initialization fails. Never switch installations on cancellation or after initialization, including when a login, network, or API request fails.

Collection is read-only against Codex files. Moving, compressing, reverting, or removing a source file does not refund previously recorded consumption. TokenTick stores statistical fields and required attribution, not conversation bodies, tool output, or credentials.

The scanner streams bounded data and commits batches. It must recover safely from append, partial lines, interruption, truncation, replacement, archive moves, and compression changes. A cursor advances only with its committed records. Rescans, restarts, and concurrent app/CLI activity must not duplicate usage or corrupt the database.

Identify logs by rollout ID. Completed logs with unchanged size, modification time, representation, and parser version skip body reads; changing only the filesystem device number or inode does not invalidate collection progress. Plain-file continuation checks the committed content boundaries. Compressed logs retain size and modification-time checks and are read again when their representation or metadata changes. Replacing content while preserving both size and modification time is outside this change-detection contract.

The app synchronizes while running using filesystem notifications, startup/wake checks, and periodic reconciliation. Synchronization can be cancelled and retried; quitting stops collection. An unavailable source must not discard successful work from other sources.

## App diagnostics

Keep a bounded, app-local history of synchronization triggers, request outcomes, collection retries and slow storage operations. Distinguish direct cloud requests from local and SSH app-server calls. Use anonymous batch identifiers and fixed labels without account or device identifiers, paths, credentials, payloads or free-form error messages. Keep successful activity on the Mac.

The macOS app reports crashes, sanitized operational errors, and foreground sessions to Sentry. Count active installations using the SDK-generated anonymous installation ID, including installations without errors; group session users by the installed release and build. This measures reporting installations, not unique people or all downloads. Clearing the SDK cache may reset the identity. Development and production environments remain separate; previews and tests do not initialize reporting. The CLI does not report telemetry.

Report operational failures across queries, synchronization, storage, caches, settings and updates with fixed stages/reasons, error types and numeric codes. Preserve actual HTTP/RPC status and aggregate invalid-data counts without usage records. Rate-limit identical handled errors and exclude expected cancellation, cache misses, empty source folders and normal updater outcomes. Include actionable error descriptions, RPC error messages, and relevant file locations after credential redaction, bounded to 2,048 characters. Include RPC method and elapsed time, and retain one representative error per scan reason. Do not attach Codex identity, conversation contents, usage records, credentials, arbitrary error userInfo, or full API response bodies. Automatic network and UI breadcrumbs, tracing, profiling, replay, and app-hang tracking are not required for this scope.

Handled errors include a bounded chain of underlying causes so wrapped update and network failures remain actionable. Source database open failures include the actual file location and access conditions without reading database contents for diagnostics.

## Costs and prices

Prices come from the OpenAI portion of models.dev v2, with a bundled JSON catalog for offline and historical coverage. A successful refresh is needed at most once per day; unchanged prices do not create another snapshot.

The bundled catalog retains existing fallback rates and fills missing OpenAI Responses text rates from models.dev v2. Stored price history takes precedence when pricing historical usage.

Prices are recorded by model, service tier, and effective time. Apply each text rate override before the service-tier multiplier. Save announced rates ahead of time, and apply them only to requests at or after the published boundary, including when offline. Unsupported context rules leave affected amounts unknown.

Use response tier evidence before request tier evidence when they match a response ID. Turn settings provide a fallback. A turn-level trace without a response ID may fill a missing observation for a single usage record. If no tier evidence exists, price using the standard tier while preserving the unknown observation. A confirmed tier uses prices for that tier.

The bundled price for `codex-auto-review` is zero at every speed. Keep its token usage in statistics. Regular code review and requests recorded under a different model use their own model rates.

Input includes cached tokens; output includes reasoning. Avoid double charging either subset. Determine long-context pricing from an individual request's input, not cumulative turn input. Preserve missing rates and costs as null while exposing calculable components. Calculations use decimal arithmetic and integer nanoUSD, never floating-point accumulation.

Automatic pricing fills missing historical amounts while preserving known amounts and components. Corrections from stronger response evidence recalculate the matching usage. Explicit repricing is resumable; rebuilding the statistics cache is transactional.

## Cloud usage

Cloud usage is off by default in Settings → General. When disabled, stop cloud authentication and requests, hide the source controls and breakdown, and show local data only. Keep saved records and the preferred source for the next time the user enables the feature. Local collection and limit refresh continue independently.

Overview offers Combined, Local, and Cloud. Merge matching model names in Combined. Calculate model token shares against the total shown in Overview. Cloud tokens without model attribution leave a gap in the chart and add no model row. The menu bar shows the selected source once, at the right edge of the Today title row. Plan Usage shows the combined cycle totals, followed by Codex Local and a Cloud row when the cycle has cloud usage to report. Show the known API estimate for Codex Local. The API estimate in the combined totals adds the local API estimate and the same cloud amount used in the subscription estimate. Changing the overview selection does not filter Plan Usage.

Store cloud use in SQLite as one record per existing Codex account ID and UTC date. Sum identified web and mobile usage and use model attribution for cloud activity reported under a desktop client. Include desktop-derived activity in Combined only when local logs cannot overlap with that day and account. Keep the reported token totals and components. Add only available estimates to displayed costs. The app and CLI query the same stored records.

Assign each UTC date to noon UTC+8 on the same calendar date for cycle attribution. After launch or enablement, check once when Codex confirms the account. Check again at 14:00 and 22:00 Beijing time if at least eight hours have passed since that account's last attempt. Skip missed checks and failed attempts without retries. Opening the menu, switching sources, and refreshing an already confirmed account's limits do not trigger cloud requests. The Debug preview can import captured responses from its isolated data directory.

## Subscription limits

### Current account

Current-limit cards belong to the confirmed Codex login. Cache the latest API display snapshot in `api.json`, scoped to the Codex root and authentication-file metadata. Restore matching cached cards at startup, retaining their original observation time, then refresh in the background. Do not cache authentication contents or raw API responses. Cached data does not confirm a live login session or seed forecasts. Run startup API requests and local log collection concurrently. Publish validated API results without waiting for log collection, database write locks, or pricing. Failure to obtain limits must not block local collection.

Show the plan and limits from the limits response even if the profile is unavailable or belongs to another workspace. Hide an unverified email. When the email disappears or becomes available, preserve forecast samples and the baseline for reset reminders.

Fresh logs may advance API-confirmed windows within the same login session. Window changes, resets, or missing identity require API confirmation. Clear old snapshots and forecasts on login changes and reject late results from the previous session. A recent historical log cannot establish the currently signed-in account.

Automatic limit refresh uses a five-minute interval when this Mac has recorded Codex work in the preceding five minutes and a 30-minute interval otherwise. A known five-hour or seven-day reset can bring the next check forward. If the check fails or still shows the expired window, check once more five minutes later, then resume the normal interval. Fresh, accepted main-limit logs may defer a regular refresh within the reset and 30-minute limits. An unexpected early reset during idle time may wait until the next check. Sleep pauses automatic work. On wake, process an overdue refresh once. A new API snapshot is required to confirm a reset.

Show the main `codex` bucket prominently and other buckets as secondary cards. Windows with the same limit ID share a card, with separate percentages and periods. Use the API's plan name, credit balance, available reset count, and returned expiry details when present; do not infer missing balances, plan multipliers, or expiry dates. Reset credits are information, not an action to redeem them.

The default percentage text shows remaining allowance, configurable to used percentage. This preference changes only the text; the progress bar always fills from left to right with used percentage, and all markers use the same used-percentage coordinates. Weekly tick divisions use 4, 5, or 7 equal parts (default 5), plus 50% and 80% used markers. Five-hour windows omit those equal divisions. The time marker reflects elapsed natural time; the setting does not skip weekends or change the window duration.

The Overview current-limits module has a dedicated upper-right refresh button that requests API data without scanning local logs or refreshing remote devices and prices. It is unavailable during synchronization, device-data deletion, or database initialization, and becomes a small loading indicator while requesting the API without replacing cached cards. A failed refresh retains the last known snapshot; a confirmed missing account clears it. Cache files are disposable, atomically replaced on successful refresh, and stored beside the TokenTick database. Invalid or missing files fall back to live fetching.

Within the same login session, an expired observation may remain visible as the latest known snapshot while the app silently refreshes on window activation or menu opening. If synchronization is in progress, wait for it to finish and refresh only if the snapshot is still stale. Stale observations cannot support forecasts.

### Forecasts

Compare observed usage with elapsed natural time in the current window. Label usage above that pace **Ahead** and usage at or below it **Allowance**, showing the absolute percentage-point difference. This comparison uses the current time and does not require forecast samples.

Estimate exhaustion and remaining allowance at reset from recent percentage observations of the same account and window. After the first fresh, API-confirmed observation, use the current window’s used percentage divided by elapsed time at that observation as an initial average rate. Starting with the second observation, blend in the recent consumption rate on every update. Its weight grows with the observed time span, reaching full weight at ten minutes; there is no minimum sample-count gate. Do not infer allowance from tokens or money, or combine observations across resets. Forecasts are estimates and require fresh observations and valid boundaries. An initial estimate requires positive elapsed time; zero consumption does not predict exhaustion. Missing estimates do not need an explanatory placeholder in the main card; details can explain their state.

### Historical windows

Persist only completed seven-day windows of the main `codex` bucket, identified by a duration of 10,080 minutes, not by `primary` or `secondary` naming. Five-hour and additional-model windows are excluded from history.

Use the first accepted limit observation of a cycle as its start and the reported reset deadline as its end. Never derive the start by subtracting seven days. Recognize a confirmed early reset separately: the deadline moves forward, usage falls from above 1% to at most 5%, and a subsequent reading supports the new window. End the old cycle at the first observation of the confirmed new window; otherwise keep the reported deadline. Reject an early reset if subsequent readings of the previous window show usage growing above its pre-reset percentage before its deadline and beyond the last reading of the candidate window. Reevaluate earlier decisions when new evidence arrives. Ignore conflicting limit windows without discarding messages or usage. A zero-only candidate must not end the existing cycle or block subsequent candidates. Idle gaps between cycles are valid. Same-account deadlines within 60 seconds represent one cycle, including across scans and restarts. Upgrades rebuild affected historical cycles through normal resumable local and remote collection, preserving usage facts and prices.

Store the highest observed percentage within the accepted cycle, not a claimed final billed percentage. Collection only checkpoints evidence; resolve cycle boundaries and refresh aggregates after each synchronization pass, using all collected sources. Persist local record counts, tokens, complete costs, and known cost components for each ended cycle during synchronization. Attribute usage using the turn start, falling back to its occurrence time when unavailable. Update aggregates after new logs, boundary corrections, or repricing. Resume historical detection from minimal scan checkpoints without persisting full current snapshots or individual observations.

## App experience

### Overview

The six periods are Today, 7 days, 30 days, 90 days, 1 year, and Lifetime. Today starts at local calendar midnight; the other finite ranges roll back from now, with one year defined as 365 days. Lifetime includes all saved usage. All usage sections share the selected interval; the current-account limits remain independent.

Show total tokens and known estimated costs together with input, output, reasoning, cache-read, and cache-write components. Use a combined token-bar/cost-line trend, with distinct units and hover values. Group one year by Monday-based weeks, Lifetime by months, and the other periods by days. Include zero-use buckets in averages; missing costs must not become zero.

Three concentric rings break usage down by model, usage mode, and recorded reasoning effort. Usage mode combines one service tier (Standard, Fast, Ultrafast, or Flex) with context length. The rings share the token/cost selector and period, and link hover states with their lists. Keep unknown categories last. Reasoning effort comes from the log's setting, not reasoning-token counts.

Group confirmed compaction requests as Context compaction in the reasoning effort ring and list. Keep their recorded effort available in request details and count their usage as usual under their model and usage mode. Mark compaction in the regular request list and details.

Recent conversations shows up to ten root conversations ordered by the most recent consumption anywhere in each tree within the selected interval. Expand a branch to see its own usage first and up to three immediate subagents in recent activity order. Clicking a title opens request records directly over Overview for that row and the exact selected interval. Closing the sheet keeps the user on Overview and leaves Usage details unchanged.

In Recent conversations, show the source device name on each non-local row when known, even if all rows come from other devices. Leave local rows unchanged.

### Usage details

Keep daily/project/task grouping, dates, search, project, model, account when applicable, and sorting in a compact filter row. Project and model choices come from usage within the selected date scope. Custom dates use an apply/cancel popover; no duplicate date editor is needed.

Show tokens, costs, and event counts above a paginated table. Selecting a day or project updates the visible filters and shows contributing tasks. A task opens a request sheet; summary details open a statistics sheet. Closing a sheet preserves grouping, filters, and pagination. Open details use a stable snapshot; older asynchronous queries cannot replace newer results.

Task grouping sorts and paginates whole conversations, with 100 roots per page. Expand a branch to compare its own usage with up to ten immediate subagents in the selected sort order. In both views, branches start collapsed, keep their totals when expanded, and show a subtotal for any remaining children. Reveal up to ten more at a time. Use the disclosure arrow or left and right arrow keys to navigate branches and Return to open the selected row.

Search supports task titles, IDs and agent nicknames. Keep the path to a matching descendant visible and count only matching requests. Show the number of matching agents out of the active agents in scope when a filter excludes agents. Request records and model breakdowns cover the selected branch or its own usage, as applicable. Combined request lists identify the originating conversation or agent.

### Plan usage

Show ended cycles in a list with the selected cycle's details alongside it. Date presets are 30 days, 90 days, 1 year, and Lifetime, plus custom dates. Show account selection only when multiple known accounts exist, while global results retain unknown-account usage.

The detail card combines percentage, progress, local tokens, estimated costs, and event counts. Its heading shows the first-observation time and reported reset deadline including time. Keep these extra times out of the list.

Pin the current main seven-day cycle above history and select it on first entry when available. Reuse the app's current-account limit snapshot for its percentage and expected reset, without a separate API request. Date filters and pagination affect history only; account filters also control whether the current cycle is visible. Preserve a selected historical cycle during background refresh. Show the current cycle even without history, and retain an expired snapshot as waiting for reset confirmation until the shared snapshot changes. Suppress a matching historical row while that current snapshot is displayed.

Query current-cycle local usage from collected facts using the same resolved first-observation boundary, account, and turn attribution as history. If no accepted matching cycle exists, keep local totals unknown while still showing the current limits. Do not infer a start by subtracting seven days or persist an active cycle in the history table.

After an apparent early reset, show a provisional current cycle when the live login's API deadline and collected logs agree with the pending seven-day window, even while all observations show 0%. Use its first accepted observation and show that the previous cycle is awaiting confirmation. Withdraw the provisional range if the evidence changes, the login changes, or the prior deadline passes. Archive the previous cycle only when the normal completion rules accept it.

### Menu bar and windows

Use one main window and a separate Settings scene, with native keyboard, selection, and accessibility behavior. Choosing About TokenTick in the app menu opens Settings → About, even when another section is already open. Closing the last visible or minimized ordinary window hides the Dock icon but leaves the menu-bar process running; reopening restores it. Do not add multiple main windows, tabs, or global shortcuts.

The menu-bar label uses a template icon with the rounded main-limit percentage, preferring the weekly window. Limits refresh in the background from app launch, even when no window or menu panel has opened. Missing or reset-expired limits fall back to the plain icon when the label updates. Tooltips and accessibility text include the period and full percentage.

The compact menu panel shares current main-limit data and shows usage for today, the current weekly limit cycle, the last 30 days, and the last 90 days plus a 30-day token/cost chart. Click the second usage tile or click the already selected weekly segment in Overview to advance from the rolling last seven days (default) to the current cycle, then to this week, then back to seven days. Selecting the weekly segment from another period shows the remembered range. Both views share the choice, reporting cutoff, and totals. This week starts Monday at midnight in the reporting timezone. The current cycle shows its start date and time on the title line. It covers the signed-in account when that account or All accounts is selected. When a matching cycle is unavailable, both views skip it and fall back to the last seven days if needed. Clicking the subscription header, limits, other usage tiles, or chart opens the main Overview window. The reset time and adjacent refresh icon form one clickable button that requests API data without opening the window. Its loading indicator uses the same footprint as the refresh icon and follows shared API refresh state, including requests started from Overview or automatic synchronization; log-only collection does not activate it. Keep the chart's hover interaction, daily averages, and independent peaks. Its only page/action rows are Overview, Usage details, Plan usage, and Quit; ⌘, still opens Settings.

### Settings, language, and presentation

Settings has General, Data, Remote Devices, and About sections for login items, limit display, synchronization and prices, update controls, CLI installation, and paths/database size. General includes a persistent theme preference: Follow System (default), Light, or Dark. Changes apply immediately to the main window, Settings, and menu-bar panel. General settings creates `/usr/local/bin/tokentick` as a symbolic link to the bundled CLI without administrator privileges. Existing files and other links are never overwritten; installation reports conflicts and permission failures. The linked CLI updates with the app. App usage follows system timezone changes and automatic synchronization is part of normal operation.

General includes an opt-in reset reminder switch and a method picker: Notification only (default), Confetti, Fireworks, or Random (chooses one of the two effects). All methods send normal system notifications, subject to macOS permission and delivery settings. Request notification permission when enabling reminders, show a System Settings action after denial, and refresh permission state on activation. A Test reminder action previews the selected delivery without changing usage or reset detection.

Reminders cover API-confirmed main five-hour and weekly resets while the app runs. Startup, account/plan changes, and newly appearing windows establish a baseline without notification. Do not replay missed reminders or infer resets from cached data, logs, or countdown expiry alone. Coalesce windows reset in one observation into one notification and one effect.

Celebrations follow CodexBar's presentation behavior: transparent full-screen overlays on the system primary display only, no focus or mouse interception, no overlapping celebrations, and automatic dismissal after three seconds. Confetti bursts from the center of the primary display, then slows, tumbles, and falls. Fireworks bloom directly at their burst positions without launch trails. Respect Reduce Motion. System notification delivery always remains under macOS control.

Use native SwiftUI surfaces, restrained colors, rounded geometry, translucent backgrounds, and consistent light/dark appearances. Keep product copy short and user-oriented; put technical caveats in relevant details or help. Preserve hover, selection, scrolling, and drill-down state when background results have not changed. Distinguish initial loading, empty results, errors, and cancellation.

English is the development and fallback language; Simplified Chinese is selected through macOS's native app-language mechanism. There is no in-app language selector. Display strings are localized separately from English internal identifiers. Use **Lifetime** for cumulative history.

## Codex disk-space analysis

See the [README](../README.md) for a feature overview and Storage screenshot.

Storage measures current Codex local data independently of token usage. The About section continues to show TokenTick database file sizes.

- Restore the latest matching `storage.json` snapshot at startup without scanning. Scan the current `CODEX_HOME` in an independent background task on the first entry into the Storage page per app launch or when requesting Refresh. Keep scan state in memory; do not create a database table or historical trend.
- Storage detail shows projectless tasks (their immediate directories), worktrees (their immediate directories, without a redundant `worktrees` row) and conversation records (`sessions` and `archived_sessions`, without deeper expansion). Logs, plugins and skills, generated content (`generated_images` plus `visualizations`) appear only in the summary. Other data is the remaining Codex home usage and always appears last. Projectless task storage reads `desktop.projectlessWorkspaceRoot` from `config.toml`, falling back to `~/Documents/Codex`.
- Add a storage summary below model usage in Overview and a dedicated Storage page in the main sidebar, outside Settings. Both share one result and scan state; only the first entry into Storage triggers an automatic scan; subsequent navigation, Overview, and usage-period changes do not. Show last-scan time in the Storage page toolbar at the upper right, followed by a Refresh button that becomes a disabled spinner while scanning. The Overview module uses a small upper-right refresh indicator.
- Classify conversation records, worktrees (including dependencies/builds), logs, plugins/skills, generated content, projectless tasks, and other data. Categories are mutually exclusive and cover unknown files as well. Existing backups are ordinary files, not a backup-management feature.
- Use the system `du` command for approximate disk usage. Do not maintain a separate per-file accounting algorithm or logical-size metric. Count compressed files as stored, do not follow symlink targets, and leave hard-link accounting to the system.
- Exclude Codex.app, external projects other than the configured projectless task directory, caches outside the root, and other devices. The Storage page only covers Codex; it does not query or display the TokenTick database.
- Scan metadata only. Do not read conversation bodies or modify, compress, or delete source files. APFS shared blocks mean measured size is not guaranteed reclaimable space.
- Provide manual refresh, category and directory drill-down, copyable paths, and Finder reveal. Allow one scan at a time. Retain prior results until the first live totals arrive, then update category and directory sizes during the scan. Mark the display as scanning; intermediate totals are lower bounds. Save only the completed snapshot. Unavailable sizes display as zero without scan error messages; restore the previous completed results if a scan fails or is canceled, and display observation time.
- Validate large directories, symlinks, hard links, permission failures, disappearing files, archive/compression changes, cancellation, and restart. The UI and token synchronization must remain responsive.

## Quality requirements

App and CLI results must agree for the same filters and timezone. Validate deduplication, exact cost math, null semantics, account isolation, reset boundaries, crash recovery, and agreement between facts and caches. Changes to UI behavior require native interaction checks, including window sizing, sheets, keyboard actions, loading/error states, and both appearances.

Performance claims require measured workloads, with first, unchanged, and incremental scan results, memory use, and query latency where relevant. A successful build is not evidence of UI correctness or live API behavior. Record unresolved verification limits in the delivery summary rather than retaining a growing archive of implementation reports in product documentation.

## Product website

The `pages/` project is a single-page product website in English (`/`) and Simplified Chinese (`/zh-CN`) built with Next.js, Tailwind CSS, and shadcn/ui. Lead with the menu-bar screenshot, then alternate app screenshots and feature copy for limits/reset times, token/cost analysis, task/project details, and storage. FAQ addresses privacy, resource use, permissions, and background operation. Downloads, installation instructions, releases, and support link to GitHub rather than separate website documentation. Use the app's dark graphite/mint brand colors regardless of system appearance, and preserve sample-data labels and estimated-cost boundaries.

The website uses Vercel Web Analytics for visitor and page-view statistics. This is separate from the native app diagnostics described above.
