# AI Environment Optimizer

AI Environment Optimizer (`ai-env-optimizer`) is a read-only health check and
narrowly owned maintenance layer for macOS AI coding environments. It makes Claude
and Codex desktop apps, their standalone CLIs, MCP servers, skills, and Git
workspaces understandable without uploading your configuration or silently changing
third-party tools.

Requires macOS 13 or later. Automated tests run on macOS 15, on Apple Silicon and Intel.

## Install and run in 30 seconds

Homebrew is the recommended installation path:

```sh
brew install nyldn/tap/ai-env-optimizer
ai-env-optimizer setup
ai-env-optimizer doctor
```

`setup` saves local defaults. Running it again changes only what you pass:
the workspace root with `--workspace-root`, the schedule with `--schedule`, or the two
choices for [a Mac that runs alone](#a-mac-that-runs-without-anybody-at-it). It does not change Claude Code, Codex, MCP, skills, or repositories, and it changes
launchd only if you add `--schedule`.

## What you get

- A credential-free `doctor` for macOS, PATH, Claude and Codex desktop bundles,
  standalone CLIs, optional companion tools, MCP configuration health, skills, and
  product-owned state.
- A `scan` that summarizes Git workspace coverage without reporting repository
  names or file contents.
- A privacy-safe storage inventory with protected-history classifications and
  explicit, token-verified cache cleanup through macOS Trash.
- The same stable findings in readable text or one clean JSON document.
- A shared `agent-context` handshake that tells Codex or Claude Code what to
  inspect, how to prioritize findings, where mutation authority stops, and how
  to verify repairs.
- Opt-in evening diagnostics through one product-owned user launch agent.
- No telemetry and no autonomous code repair.

Version 0.6.0 adds a disk cleanup that waits for your approval, and checks for a Mac
that runs AI jobs without anybody at it. See the [changelog](CHANGELOG.md).

Example:

```text
AI Environment Optimizer 0.6.0

[PASS] system.macos - macOS is supported
[PASS] tools.claude.present - Claude Code is available
[WARN] tools.codex.present - Codex CLI is not installed or not on PATH
[INFO] mcp.claude.configured - Claude Code MCP inventory inspected

2 passed, 1 warning
```

MCP counts cover the configuration files on this Mac: user, local, and
`settings.json` scope for Claude Code, `.mcp.json` in projects Claude Code has
recorded, and `~/.codex/config.toml` for Codex. Servers supplied by plugins,
managed policy, or remote connectors are not counted, nor are a project's
`.codex/config.toml` or locations set with `CLAUDE_CONFIG_DIR` or `CODEX_HOME`.
A project file that several projects share is counted once.

A missing optional tool is information, and other problems with it are warnings; neither
makes the environment fail. A required product
or platform failure exits 1. Use `--strict` when warnings should also fail
automation. Usage errors exit 2. Exit 3 means the command could not complete,
which includes a cleanup refused because its preview expired or the affected
application is open. `report` exits with the code of the recorded run.

## Commands

```text
ai-env-optimizer setup [--workspace-root PATH] [--schedule] [--[no-]unattended] [--[no-]weekly-disk-preview]
ai-env-optimizer doctor [--json] [--strict]
ai-env-optimizer scan [--json] [--strict] [--workspace-root PATH]
ai-env-optimizer agent-context [--json] [--strict] [--workspace-root PATH]
ai-env-optimizer storage [--json] [--strict]
ai-env-optimizer storage cleanup [--dry-run] [--older-than DAYS] [--min-size MB] [--json]
ai-env-optimizer storage cleanup --apply TOKEN [--older-than DAYS] [--min-size MB] [--json]
ai-env-optimizer disk [--json]
ai-env-optimizer disk --apply TOKEN [--json]
ai-env-optimizer report [--json]
ai-env-optimizer schedule [--hour H] [--minute M] [--force-outside-window]
ai-env-optimizer schedule status
ai-env-optimizer unschedule
ai-env-optimizer version
```

The default workspace root is `~/git` when it exists, otherwise the current
directory.

## Upgrading from `ai-optimizer`

Version 0.2 renamed the project and canonical command to `ai-env-optimizer`.
Homebrew migrates the old formula name automatically. The legacy
`ai-optimizer` command remains an exact compatibility alias, and the direct
installer recognizes existing v0.1 install roots, state manifests, environment
variables, and schedules. New environment variables use the
`AI_ENV_OPTIMIZER_*` prefix; existing `AI_OPTIMIZER_*` variables remain
supported.

The direct launchd label `io.github.nyldn.ai-optimizer.daily` and Homebrew
service label `homebrew.mxcl.ai-optimizer` intentionally remain stable so an
upgrade cannot create a duplicate background job.

## Use with Codex or Claude Code

You can open this repository in Codex desktop or Claude Desktop's local Code
tab and ask the agent to run the handshake below. Neither provider's standalone
CLI is required for desktop bundle and configuration inspection. The optimizer
itself remains a command-line tool and needs a host shell.

`doctor` reports desktop applications separately from PATH CLIs. It recognizes
verified Claude and Codex bundle IDs in `/Applications` and `~/Applications`,
including the Codex bundle distributed as `ChatGPT.app`. If a desktop app is
present without a standalone CLI, that CLI finding is informational. A bundled
runtime is not executed or treated as a standalone installation.

See [Desktop applications and CLI limits](docs/desktop-applications.md) for
Chat, Cowork, Code, MCP configuration, headless automation, and manual checks.

Clone or open this repository, then start either agent from its root. Codex
automatically reads `AGENTS.md`; Claude Code loads `CLAUDE.md`, which imports
the same operating contract. Both are directed to begin with:

```sh
./bin/ai-env-optimizer agent-context --json
```

The handshake combines current doctor and workspace evidence with deduplicated
priorities, remediation, safety rules, and completion checks. It is read-only.
See [Working with Codex and Claude Code](docs/agent-workflow.md) for the schema,
recommended prompt, and repair loop.

For a storage request, both agents are instructed to start with the read-only
`./bin/ai-env-optimizer storage --json` inventory. They do not infer cleanup
permission from a warning or preview token.

## Storage health and recoverable cleanup

Start with a path-free inventory:

```sh
ai-env-optimizer storage --json
```

It reports aggregate allocated, protected, and potentially reclaimable bytes for known
Claude, Codex, Claude-Mem, and product-owned locations. It also counts additional
`~/.claude-*` and `~/.codex-*` profiles that contain their provider's configuration or
login file, numbered so their names stay private, and an unclassified total for provider
data the catalog does not recognize. Both are always protected. `~/.claude.json`,
`~/Library/Logs/Claude`, and `~/Library/Caches/claude-cli-nodejs` are not measured.
Sessions, transcripts, memories, worktrees, and active plugin state are protected and
are never cleanup candidates. Inventory and preview do not write files.

The reclaimable figure is an upper bound: preview selects only files older than
the chosen age that have no other hard link, and only when a source holds enough
of them. Copies that share space on APFS are counted in full. From its own data
folder it selects only its two scheduler logs. If a location is a symlink or contains
a folder you cannot list, it is reported as `UNKNOWN`, the totals exclude it, and the
command exits 1.

If reclaimable cache data is material, use this exact two-step loop:

```sh
ai-env-optimizer storage cleanup --dry-run --older-than 30 --min-size 100
ai-env-optimizer storage cleanup --apply TOKEN --older-than 30 --min-size 100
```

Preview reports only aggregate source IDs, counts, allocated bytes, and a candidate-set
token. Apply recomputes the candidate set and requires the same filters and token. It
refuses metadata drift, symlinks, a cache that shares a folder with protected data,
running provider apps, cross-filesystem moves, and destinations it did not create.
Eligible files are moved, not copied or deleted, into one private dated folder in
`~/.Trash`, so they remain recoverable until the user empties Trash. The tool never
empties Trash and has no unattended cleanup mode.

## Disk cleanup for the whole Mac

`storage` covers AI tools only. For everything else, `disk` uses
[Mole](https://github.com/tw93/Mole) 1.77.0 or later. The Homebrew formula installs it on
Apple Silicon; elsewhere, run `brew install mole`.

```sh
ai-env-optimizer disk
ai-env-optimizer disk --apply TOKEN
```

The first command takes about a minute, and a few minutes in the evening run. It runs Mole's
preview in a macOS sandbox without network access, where it can write only to Mole's own
settings and log folders and to its temporary files. It then saves the exact items that can
move as `disk-preview.json` in the data folder and prints totals and a token. Read that
list: Mole decides what is on it, and it can include logs, large files, old device backups,
and caches and build files inside your projects.

The second command moves the items on that list to one dated folder in `~/.Trash`, where
each keeps its place relative to your home folder. An item that was replaced since the
preview stays. The token expires after an hour, or when another preview replaces the list.
Links, anything reached through a link, items outside your home folder or on another volume,
whatever a link in a protected folder leads to, and everything under `~/.claude`,
`~/.codex`, `~/.claude-mem`, `~/.gemini`, `~/Library/LaunchAgents`, and additional profiles
are never listed. Mole's own cleanup
command, which deletes for good and empties the Trash, is never run. Emptying the
Trash frees the space, except for files that are also hard-linked from somewhere else.

Quit apps you want to be sure about first: an app that is running can miss a cache that
is moved away.

## A Mac that runs without anybody at it

```sh
ai-env-optimizer setup --unattended --weekly-disk-preview
```

`--unattended` makes `host.restart` warn when the Mac sleeps on AC power, stays off after a
power failure, or restarts by itself for macOS updates, and say `unknown` when the sleep or
update setting cannot be read. Laptops do not report the power failure setting, which the
finding then says. It changes no setting. FileVault
and automatic login are reported but never warned about, because turning FileVault off to
avoid a manual unlock is your decision. `--weekly-disk-preview` adds the disk preview to one
evening run a week and reports `disk.reclaimable` when about 5 GB or more can go. Nothing is
moved until you run `disk` and approve its list. The totals stay in the reports until the
next weekly preview, also after you moved the items. Use `--no-unattended` and
`--no-weekly-disk-preview` to turn them off.

Three more checks run on every Mac:

- `billing.api_keys` warns when `ANTHROPIC_API_KEY`, `ANTHROPIC_AUTH_TOKEN`, or
  `CODEX_API_KEY` is set where it replaces your subscription login. It looks at the
  current environment, launch agents, and your user settings for Claude Code and
  Antigravity, not at project settings, shell profiles, or scripts. A blank value counts
  only in a launch agent, because values there are never read.
- `host.background_jobs` warns when a job in `~/Library/LaunchAgents` ended with an error
  and is not running. For this product's own evening job, use `report`.
- `host.credential_files` warns when the mode or access list of a Claude, Codex, or Gemini
  login file lets another account in.

## Evening maintenance

Scheduling is opt-in:

```sh
brew services start nyldn/tap/ai-env-optimizer
```

For Homebrew installs, this is the recommended path. Homebrew creates a
user-level launchd job that runs at 19:30 local time, does not run when first
loaded, and resolves the stable `opt` path across package upgrades. Check or
remove it with:

```sh
brew services info nyldn/tap/ai-env-optimizer
brew services stop nyldn/tap/ai-env-optimizer
```

Do not enable both schedulers. For a checksum-verified direct install, or when
you need a custom time, use AI Environment Optimizer's own scheduler:

```sh
ai-env-optimizer schedule
```

The default is 21:00 local time. AI Environment Optimizer accepts 19:00 through
02:00 and checks the time again when launchd actually starts the process. A Mac
waking later in the morning records `skipped_outside_window` and performs no scan.
Evening maintenance never applies cleanup; it only records aggregate storage
health and a warning when configured storage exceeds the default 10 GiB threshold.

Each completed run is compared with the previous completed one:

- *New* problems were not open before. *Worse* means that the status of the same finding
  went from `warn` to `unknown` or `fail`, or from `unknown` to `fail`. A count that
  grows inside a finding, such as more unreadable skills, is not a change.
- *Resolved* problems were checked again and are gone. A problem that could not be
  checked again stays open.
- A macOS notification appears only for new or worse problems, or when the check could
  not complete. The first run has nothing to compare with, so it is silent. To turn
  notifications off, use Script Editor in System Settings > Notifications.

`ai-env-optimizer report` lists the open, new, worse, and resolved problems. After a
skipped or incomplete run it shows the last completed run as well, starting with the
first one that 0.5.0 completes. Completed receipts are kept for 30 days in
`reports/history` inside the data folder, and the newest one is kept until another
run completes. A receipt that a wrong clock dated in the future stays until that date.

launchd starts jobs with a minimal PATH, so the evening run also searches
`~/.local/bin`, `/opt/homebrew/bin`, and `/usr/local/bin`. A tool installed elsewhere,
for example by nvm, Volta, or Bun, shows as missing in evening receipts even when
`doctor` finds it in Terminal. A link to it in `~/.local/bin` fixes that; a tool that is
a script also needs a link to its interpreter, such as `node`.

Configuration, receipts, and scheduler logs are stored with owner-only
permissions.
The direct-install launch agent uses an owner-only, product-owned maintenance launcher under
Application Support. Its versioned filename is stable for the configured
executable path, and the Homebrew or direct-install path does not appear in the
launchd plist. Package upgrades therefore leave an already opted-in schedule
registered.

AI Environment Optimizer owns only:

```text
~/Library/LaunchAgents/io.github.nyldn.ai-optimizer.daily.plist
io.github.nyldn.ai-optimizer.daily
```

Remove it with:

```sh
ai-env-optimizer unschedule
```

## Privacy and mutation boundary

`doctor`, `scan`, `agent-context`, `storage`, and storage cleanup preview are read-only.
`disk` moves nothing, but it saves its list, and Mole writes its own list and log.
The first three run `--version` for the AI tools on PATH and read power, update, login, and
launch agent settings with Apple's own tools. `scan` and `agent-context` also run
`git status`. Reports contain status identifiers, counts, tool versions, and
remediation. They do not contain environment values, command arguments, MCP endpoints,
tokens, workspace names, original storage paths, filenames, or file contents.

The only mutating commands are:

- `setup`, which writes AI Environment Optimizer configuration;
- `schedule`, which writes and bootstraps the exact launch agent above;
- `unschedule`, which removes that exact launch agent and records the change in
  existing configuration;
- `storage cleanup --apply TOKEN`, which moves only verified allowlisted cache
  candidates to a private folder in the current user's Trash and writes an
  aggregate owner-only receipt;
- `disk`, which saves the list of its preview for you to read;
- `disk --apply TOKEN`, which moves only the items of the previewed list to a private
  folder in the current user's Trash.

Graphify, Claude-Mem, ATK, and Mole are useful optional companions. AI Environment Optimizer
detects them but does not configure, update, or remove them.

See [Privacy](docs/privacy.md) and [Architecture](docs/architecture.md).

## Direct install fallback

Choose Homebrew or direct install. Do not stack both.

The direct path verifies the installer before it runs, then the installer
verifies the release archive before changing live paths:

```sh
VERSION=0.6.0
curl -fLO "https://github.com/nyldn/ai-env-optimizer/releases/download/v$VERSION/install.sh" &&
curl -fLO "https://github.com/nyldn/ai-env-optimizer/releases/download/v$VERSION/install.sh.sha256" &&
shasum -a 256 -c install.sh.sha256 &&
bash install.sh --version "$VERSION"
```

Direct installs use `~/.local/share/ai-env-optimizer` and link the command into
`~/.local/bin`. If that directory is not on PATH, the installer prints the
exact zsh line to add.

## Upgrade and uninstall

Homebrew:

```sh
brew upgrade nyldn/tap/ai-env-optimizer
```

To remove it:

```sh
brew services stop nyldn/tap/ai-env-optimizer
brew uninstall ai-env-optimizer
```

If you used `ai-env-optimizer schedule` instead, run `ai-env-optimizer unschedule`
before uninstalling.

To upgrade a direct install, repeat the verified install above with the new version
number. To remove it:

```sh
~/.local/share/ai-env-optimizer/scripts/uninstall.sh
```

An install first made with v0.1 stays in `~/.local/share/ai-optimizer`; run
`scripts/uninstall.sh` from there instead.

Add `--keep-state` to retain AI Environment Optimizer configuration and reports.
Uninstall removes the installation, its command links, and the state files the product
writes. Anything else in its data folder is kept, including any file in
`reports/history` that is not a valid receipt. If the evening job cannot be removed,
was scheduled from another LaunchAgents folder, or the data folder is not writable, it
stops and leaves the installation in place. Custom locations must be absolute paths, and
the command and data folders must be outside the installation folder.

To return a direct install to an earlier version, run that release's verified
installer, for example `bash install.sh --version 0.5.0`. Configuration and
reports are kept. An earlier version cannot read receipts with newer content: `report` fails until the next
evening run replaces the latest one, in 0.4.0 always and in 0.5.0 only with the weekly disk
preview on. Uninstallers before 0.6.0 leave `disk-preview.json` and receipts they cannot
read in place, and the 0.4.0 one leaves all of `reports/history`. The Homebrew tap publishes only the current version, so to go
back, uninstall the formula and use the direct installer.

## Development

Runtime code uses the Ruby standard library and stays compatible with the macOS
system Ruby 2.6:

```sh
/usr/bin/ruby -w test/test_all.rb
scripts/check-syntax.sh
```

Release and install verification:

```sh
scripts/build-release.sh
test/install_test.sh
gitleaks git --redact --exit-code 1 .
```

See [Contributing](CONTRIBUTING.md), [Security](SECURITY.md), and
[Troubleshooting](docs/troubleshooting.md).
