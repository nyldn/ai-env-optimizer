# Architecture

AI Environment Optimizer is deliberately smaller than an agent framework or package
manager. It observes existing tools and mutates only its own state.

```mermaid
flowchart LR
    A[macOS and PATH] --> D[Diagnostic engine]
    B[Claude, Codex, MCP, skills] --> D
    C[Git workspace root] --> D
    D --> E[Finding objects]
    E --> F[Human report]
    E --> G[JSON report]
    G --> L[Agent context handshake]
    M[Known AI storage catalog] --> N[Read-only allocation scanner]
    N --> O[Path-free inventory and preview]
    O -->|Explicit token apply| P[Same-volume move to Trash]
    H[Explicit setup or schedule] --> I[Owned config and direct-install launchd state]
    J[Explicit brew services start] --> K[Homebrew-managed launchd state]
```

## Runtime

The CLI uses the Ruby standard library and supports the macOS system Ruby 2.6.
External commands run as argument arrays with timeouts. Results retain the
executable basename and exit metadata; arguments are not serialized.

## Finding contract

Each finding has a stable ID, category, status, message, optional detail and
remediation, required flag, affected component list, and public reference
links. Human and JSON output render the same ordered finding collection.

Statuses are `pass`, `warn`, `fail`, `info`, `skip`, and `unknown`.
Required `fail` or `unknown` findings exit 1. A top-level internal failure
exits 3.

## MCP inventory

Counts come from configuration files only; no provider CLI or server is run.
System Ruby 2.6 has no TOML parser, so `codex_config.rb` follows just enough
structure to find Codex server names. A file it cannot follow becomes a parse
warning, never a count. Each provider is read separately, so one failure does
not hide the other result.

## Desktop inspection

Desktop checks read bounded app metadata through macOS `plutil` and inspect
the manual Claude Desktop MCP JSON separately. Application roots are injected
into the check context; the CLI supplies the system and current user's
Applications folders. App bundle identities are allowlisted, versions are
restricted to numeric components, and app executables are never launched.
Desktop-only installs keep missing standalone CLI findings informational.
This does not certify session readiness or resolve effective configuration.

## Agent context

`agent-context` runs the doctor and workspace scanner over one read-only check
context. It embeds both redacted reports in a single JSON document, deduplicates
actionable findings, assigns deterministic P0/P1/P2 priorities, and includes a
static authorization and verification contract for Codex and Claude Code. It
does not infer repair commands or introduce another mutation path.

## Storage subsystem

The immutable catalog classifies known Claude, Codex, Claude-Mem, and
product-owned locations as `regenerable`, `bounded_logs`, `historical`,
`active`, or `unclassified`. An `unclassified` source measures what the other
entries under a provider root miss, and is never cleanup-eligible. Additional
provider profiles are recognized by a marker file and reported by number. Only entries explicitly marked cleanup-eligible in source code can
reach the planner. Historical sessions and memories plus active worktrees,
plugin state, and VM bundles cannot be made eligible through CLI arguments or
configuration.

The scanner uses `lstat`, refuses symlinked source ancestors, does not follow
symlinks, de-duplicates allocation by device and inode, and emits only source
IDs and aggregates. Protected sources are measured first, so a file shared with
a cache counts as protected. A folder that cannot be listed makes its source
unknown. Cleanup preview selects old eligible files and hashes its
options plus filesystem identity metadata into a token. Apply recomputes that
set, checks provider processes and filesystem devices, then uses atomic rename
operations into a new mode-0700 folder under the current user's Trash. There
is no copy, recursive-delete, arbitrary-path, force, or scheduled apply path.
The owner-only receipt contains only counts, source IDs, and the Trash folder
basename.

## Disk cleanup

`disk_cleanup.rb` separates finding from removing. Mole's `clean --dry-run` runs under
`sandbox-exec` with a profile that denies network access, Apple Events, new launchd jobs,
reads of the Trash, and all writes apart from Mole's own two folders and its temporary
files. Its list is parsed strictly, and a file name with a line break that could pass for
another path stops the preview. What may move is saved with each item's device and inode, and
the token is the hash of that saved list. Apply never starts Mole or reads its list: it
checks each saved item again and renames it into a new mode-0700 folder in the Trash. An item
is left alone if it is, is inside, or contains a protected catalog source or the target of a
link in one. Folders are compared by device and inode; the files in an item are not searched
for hard links, because the other link survives the move.

## Host checks

`host_checks.rb` reads macOS settings and launch agents through the tools Apple ships.
Environment variables are extracted with `plutil ... raw`, which prints the names of a
dictionary and never its values. Restart settings are a warning only after
`setup --unattended`, because on a Mac in daily use they are a choice. Vendor login
commands are not run: some refresh the stored login, which is not a read-only act.

## Ownership

For a new installation, configuration and reports live under
`~/Library/Application Support/io.github.nyldn.ai-env-optimizer`. An existing
v0.1 installation keeps using its owned
`~/Library/Application Support/io.github.nyldn.ai-optimizer` directory so a
read-only command never moves state as a side effect. The direct-install
scheduler uses the exact label `io.github.nyldn.ai-optimizer.daily`. Writes
reject symlink targets, stage and validate before rename, and record product
provenance.

Homebrew installations can instead opt into the formula service, whose exact
label is `homebrew.mxcl.ai-optimizer`. Its command resolves through Homebrew's
stable `opt` path and its 19:30 schedule is generated by Homebrew's public
service DSL. The direct scheduler uses `launchctl bootstrap`, `bootout`, and
`print` in the current user's GUI domain. Neither path writes a user crontab.

The old labels are stable internal compatibility identifiers, not the public
product name. Keeping them prevents duplicate launchd jobs during the v0.2
rename. The canonical CLI is `ai-env-optimizer`; `ai-optimizer` is shipped as a
compatibility alias. Canonical `AI_ENV_OPTIMIZER_*` environment variables take
precedence over supported legacy `AI_OPTIMIZER_*` variables.

Both scheduling paths run diagnostics only within 19:00–02:00 local time.
Completed runs are stored in `reports/history` and compared by finding ID and
status; only new or worsened problems, and runs that cannot complete, reach the
notifier. A finding declares in `unchecked` which other findings it kept from being checked, and those stay open
instead of counting as resolved. Every run, including a skipped or incomplete one,
ends by removing this product's own `run-*.json` receipts after 30 days. The newest
completed one is kept as the baseline, and a file that cannot be removed is left for the next run.
Storage inventory may add an aggregate warning to the maintenance receipt, but
maintenance has no dependency on the cleanup planner or executor. The weekly disk preview is
opt-in, and its totals are copied from receipt to receipt until the next one.
