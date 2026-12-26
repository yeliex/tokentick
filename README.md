# TokenTick

A native macOS app and CLI for tracking **Codex usage limits, token usage, estimated API costs, and local storage**. A Codex-focused alternative to [CodexBar](https://github.com/steipete/CodexBar) and [ccusage](https://ccusage.com/guide/).

- Explore usage by day, task, project, and model.
- Track Skydive active time and cost. Recent conversations and the task list show one Skydive entry per device per day. Open the entry to see hourly details.
- Expand a conversation to compare its own usage with each subagent. Open request records directly from Overview or Usage details.
- Monitor current limits and review completed weekly windows.
- Get system notifications when limits reset, with optional confetti or fireworks.
- Estimate when limits will run out or how much allowance will remain at reset, starting with the current cycle's average pace and adapting as new usage observations arrive.
- View available reset credits, their expiry dates, and the credits balance returned by Codex.
- Compare usage by model, usage mode, and reasoning effort.
- Inspect Codex disk usage by category and browse worktree and projectless task directories, with results updating during scans.
- Check recent activity from the menu bar.
- Export detailed usage as JSON with the CLI.
- Background CPU usage below 1%, with peak memory usage just one-fifth that of comparable tools.
- Compare the subscription allowance estimate and API value for the same requests. The subscription estimate uses dated prices and model-specific speed and context rules. API value uses the model's dated API tier and request length. API or unknown usage uses the API estimate.
- Account for Fast pricing, avoid double-counting cached input and reasoning output, and deduplicate inherited usage in forked tasks.

Requires **macOS 26+ and Apple Silicon**. Supports English and Simplified Chinese through macOS language settings. Costs are USD estimates based on public API prices, not subscription charges.

## Screenshots

Screenshots use sample data.

**Overview and limit forecasts**

See current limits, estimated exhaustion or remaining allowance at reset, available resets, and credits alongside token usage and estimated costs.

<img src="assets/screenshots/dashboard.png" alt="Overview with exhaustion and reset allowance forecasts, available resets, credits, and usage totals" width="1120">

<details>
<summary>Model usage, storage, usage details, plan history, and menu bar</summary>

**Model usage and storage summary**

<img src="assets/screenshots/model-usage.png" alt="Usage by model, usage mode, and reasoning effort, with a disk-space summary" width="1120">

**Storage details**

<img src="assets/screenshots/storage.png" alt="Disk usage by category with worktree and projectless task directories" width="1120">

**Usage details**

<img src="assets/screenshots/usage-details.png" alt="Daily token usage, estimated costs, and request counts with filters" width="1120">

**Plan history**

<img src="assets/screenshots/plan-usage.png" alt="Completed weekly windows and the selected cycle's local usage" width="1120">

**Menu bar**

<img src="assets/screenshots/menu.png" alt="Menu bar panel with limit forecasts, reset credits, credits balance, and usage trends" width="344">

</details>

## Installation

Download an archive from [GitHub Releases](https://github.com/yeliex/tokentick/releases). Verify it with the matching checksum file:

```sh
shasum -a 256 -c <archive-name>.zip.sha256
```

### App

Extract the archive, move `TokenTick.app` to Applications, and open it. Older ad-hoc signed releases may require approval in System Settings → Privacy & Security after confirming the download's source.

Update through **Check for Updates…** in the app menu or Settings → About.

### CLI

In Settings → General → Command line, click **Install CLI**. TokenTick creates a symbolic link at `/usr/local/bin/tokentick`. Existing files or other links are not overwritten; the app reports conflicts and permission failures without requesting administrator access.

Keep TokenTick in Applications before installing the CLI. The linked CLI updates with the app. `/usr/local/bin` is on the default macOS shell PATH. If installation requires additional permissions, an administrator can create `/usr/local/bin` and install the link manually:

```sh
sudo mkdir -p /usr/local/bin
sudo ln -s /Applications/TokenTick.app/Contents/Helpers/tokentick /usr/local/bin/tokentick
```

For an independent installation, the full distribution also includes `bin/tokentick` and its required resource bundle. From the extracted directory:

```sh
mkdir -p "$HOME/.local/bin"
install -m 755 bin/tokentick "$HOME/.local/bin/tokentick"
ditto bin/TokenTick_TokenTickCore.bundle "$HOME/.local/bin/TokenTick_TokenTickCore.bundle"
```

Add `$HOME/.local/bin` to your PATH. This independent copy is updated manually and requires the resource bundle beside it.

## Remote devices

Add devices in Settings → Remote Devices using an SSH address or **Use Local Folder**. Select the Codex data folder itself. Connections can be tested, synced, paused, edited, or removed individually. Remote collection is available in the app.

| Address | Meaning |
| --- | --- |
| `ssh://workstation` | Use an existing SSH host alias and discover the Codex directory |
| `ssh://user@host:2222/home/user/.codex` | Specify the user, port, and Codex directory |
| `ssh://workstation/D:/Users/user/.codex` | Specify a Windows Codex directory |

SSH uses your existing system configuration. If the address has no path, TokenTick uses the remote `CODEX_HOME` or `~/.codex`.

Specify the Codex directory in the SSH address when it is configured only in the remote interactive shell. A missing directory is reported as a connection error. If the Codex CLI or account cannot be read, connection tests show the account error and synchronization keeps collecting readable logs with a warning.

TokenTick prefers the Codex CLI bundled with Codex.app or ChatGPT.app over standalone installations.

TokenTick does not load local shell startup files. Use absolute executable paths in SSH `ProxyCommand` settings, such as `/opt/homebrew/bin/cloudflared` for a Homebrew installation on Apple Silicon.

Overview groups usage across devices by account. Filter by account in Overview or by device in usage details. When removing a connection, choose whether to keep its collected history. Account limits and storage information remain specific to your local device.

## Skydive

TokenTick reads Skydive activity on this Mac and connected devices, including Windows over SSH. It uses recorded active seconds when available and estimates missing hours from local activity events. macOS can give the app and the CLI different access to Skydive's activity database. Check the source in the hourly details. If recorded time becomes available later, it replaces the estimate. Devices without accessible local evidence contribute no Skydive usage.

The full rates are $2 per active minute for Default and $20 for Fastest, prorated by the second. If the speed is unknown, the time is visible without a cost. Both subscription and API totals include the same time charge once. Skydive has no separate API price and adds no tokens or requests.

## Cloud usage

Cloud usage is off by default. Enable **Settings → General → Cloud usage** to fetch daily usage from `chatgpt.com` using your current Codex sign-in. Turning it off stops these requests and returns the app to local totals. Previously saved usage stays on this Mac.

Choose **Combined**, **Local**, or **Cloud** in Overview. The menu bar follows that choice. Plan Usage always shows the combined cycle when enabled. Cloud can include tasks started from the desktop that may also appear in local logs. To avoid counting them twice, Combined and Plan Usage exclude those estimates on days with matching local activity.

## CLI

```sh
tokentick sync --scope all
tokentick usage --group day --json
tokentick records --limit 100
tokentick current-limits
tokentick api-usage --limit 30
```

Run `tokentick --help` for filtering, pricing, and export options. `api-usage` queries the same SQLite cloud usage records as the app.

## Diagnostics

The app keeps local activity logs in `~/Library/Application Support/TokenTick/Logs/` for up to seven local calendar days, with a 1 MiB daily limit. Each JSON line records an operation and its outcome. Match the random batch ID to follow a refresh across tasks. Local Codex app-server calls (`rpc.*`), SSH calls (`ssh.rpc.*`), and direct cloud report requests (`cloud_usage.daily_*`) are separate. An RPC does not reveal how many HTTP requests Codex made. Exclude skipped reports when counting calls. A `log` event with result `truncated` marks an incomplete day.

The macOS app sends crash reports, sanitized operational errors, and session statistics to Sentry. An anonymous installation ID measures active installations and version adoption; it is not a Codex account or a count of people. Error reports include diagnostic messages and related file locations, with credential patterns redacted. Codex conversations, credentials, usage records, and full API responses are not intentionally collected. The CLI does not initialize Sentry.

## Testing

Run `./script/test.sh` for Core and telemetry tests. Xcode keeps build products in its default DerivedData location. Set `TOKENTICK_TEST_NODE` to a Node.js executable with `node:sqlite` support to include the SQLite query contract tests. With Docker running, `./script/test_remote_ssh.sh` tests incremental collection against an isolated SSH container using temporary keys. It does not use configured remote devices or modify your SSH configuration.

## Documentation

- [Product requirements](docs/requirements.md)
- [Architecture and maintenance](docs/technical-design.md)
- [Contributor and agent guidance](AGENTS.md)
- [Icon assets](assets/icons/README.md)
