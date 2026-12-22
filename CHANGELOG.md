# Changelog

All notable changes are documented here. AI Environment Optimizer follows semantic
versioning.

## 0.6.0 - 2026-12-22

- Add `disk`, a preview of what can be cleaned up on the whole Mac. Mole finds the items
  inside a sandbox that denies changes to your files, and `disk --apply TOKEN` moves only
  the items that the preview saved to the Trash. Mole's own cleanup, which deletes for good
  and empties the Trash, is never run. `setup --weekly-disk-preview` adds the preview to the
  evening run.
- Add `host.restart`: sleep, power failure, automatic macOS updates, FileVault, and
  automatic login. After `setup --unattended`, settings that would keep an unattended
  Mac offline are a warning.
- Add `billing.api_keys`: API keys that replace a Claude or ChatGPT subscription login in
  this environment, in launch agents, or in your Claude Code settings, and Antigravity
  settings that select an API key.
- Add `host.background_jobs`: launch agents that ended with an error and stayed down.
- Add `host.credential_files`: login files whose mode or access list lets other accounts in.
- Warn about Claude Code before 2.1.317, Codex before 0.131.0, and Antigravity before
  1.5.27, which have published faults
  ([Claude Code](https://github.com/anthropics/claude-code/issues/105645),
  [Codex](https://nvd.nist.gov/vuln/detail/CVE-2026-19592),
  [Antigravity](https://antigravity.google/docs/changelog/)). Detect Antigravity and Mole.
- Report missing optional tools, and shared skills that differ, as information instead of
  warnings. Several skill installers write a different version for each tool on purpose.
- Keep the other results of an evening run when storage cannot be measured, and say in
  `doctor` when the data folder is inside a folder that another tool manages.
- Remove access lists that let other accounts into the data folder, and read command output
  beyond 2,000 characters.
- Keep a workspace problem open in an evening run that did not scan workspaces, and let
  `setup` change other choices while the saved workspace folder is not mounted.
- Skip the workspace scan in an evening run when no workspace root is saved and `~/git`
  does not exist, instead of scanning the folder that launchd starts in.

## 0.5.0 - 2026-12-22

- Keep 30 days of evening receipts and record which problems are new, worse, or
  resolved since the previous completed run. A problem that could not be checked
  again stays open. `report` shows the lists, and after a skipped or incomplete run
  it still shows the last completed one.
- Send a macOS notification only when an evening run finds a new or worsened
  problem, or cannot complete. The first run after upgrading is a silent
  baseline.
- Search `~/.local/bin`, `/opt/homebrew/bin`, and `/usr/local/bin` during evening
  runs, and start the tools found there with the same search path. launchd's
  minimal PATH had hidden the Claude Code, Codex, and Graphify CLIs.
- Record the kind of error when an evening run cannot complete.
- Say in `doctor` when the data folder is a symlink, is not a folder, or holds files that
  do not belong to this product, instead of reporting that setup never ran.
- Start tools without the relative PATH entries, so that a script's interpreter is never
  taken from the current folder.
- Refuse cleanup when the home folder cannot be listed, because protected data in
  another profile could then be missed.
- `scripts/uninstall.sh` also removes the stored receipts.

## 0.4.0 - 2026-12-22

Accurate MCP, skill, and workspace evidence:

- Count each Codex MCP server once instead of also counting its nested tables,
  whether it is written as a table, a dotted key, or an inline table.
- Split the Claude Code count into user, local, project `.mcp.json`, and
  `settings.json` scope, and state which servers are not counted. A project file
  that cannot be read is reported instead of counted as empty.
- Follow symlinked provider configuration, as Claude Code and Codex do. A broken
  link is a warning instead of zero servers.
- An unreadable or malformed configuration for one provider no longer hides the
  other provider's result.
- Compare skills shared across tool roots. Links to one file and copies
  with a matching SKILL.md stay informational; a different SKILL.md now warns.
  Unreadable copies are reported separately from invalid ones.
- Warn when `git status` or a tool's `--version` command fails or times out.
  These were previously reported as clean and available.
- Run `git status` without optional locks, monitor hooks, content filters, or the
  caller's Git settings, including tracing, so a scan never rewrites an index or
  checks another repository. A workspace whose filters cannot be disabled is reported
  as unchecked, and so is one where only filtered files, such as Git LFS files, may
  have changed. Submodules are compared by commit only.
- Count `.claude/CLAUDE.md` as agent instructions.
- Report only a version number that a tool's `--version` output names as its own.
- Accept Claude Code skills without a header, `name`, or `description`, all of which
  are optional there.
- Never let `git status` contact a remote, so scanning a partial clone downloads
  nothing.
- Count the skills Codex bundles in `.system`, and report skill and workspace
  folders that cannot be opened instead of skipping them.
- An Agentation launch agent without its command is informational, not available.
- Report an undetermined macOS version as unknown instead of unsupported.

Storage and cleanup:

- Find the Claude Desktop cache behind its `Cache.noindex` symlink. The symlink
  made `storage` exit 1 and made cleanup preview refuse to run.
- Include Codex thread history, packages, and generated images, Claude
  transcripts, and additional `~/.claude-*` and `~/.codex-*` profiles in
  storage totals. Profiles are numbered so their names stay private.
- Add an unclassified total for data no catalog entry covers. It is always
  protected from cleanup.
- Report a location as unknown, and exit 1, when it is a symlink or contains a
  folder that cannot be listed. Such folders were previously left out silently.
  A home folder that cannot be listed is reported as `home.profiles`.
- Count a file hard-linked into several storage locations once, as protected
  data when any of those locations is protected.
- Skip files that disappear during a storage scan instead of discarding the
  whole measurement.
- Add the warning threshold to `storage` output, and label the reclaimable total
  as an upper bound.
- Recognize every process name Codex runs under before moving its cache, check
  again during a long cleanup, and refuse when the check itself fails.
- Check every folder above a file for symlinks again just before moving it.
- Refuse cleanup of a cache that shares a real folder with protected data through
  a link, and clean only this product's two scheduler logs from its data folder.
- List each source in the text cleanup preview, and say when nothing is eligible. An
  expired preview now exits 3, as documented.
- Warn only when storage exceeds the threshold, not when it equals it.
- Write the cleanup receipt, with its Trash folder name, before the first move.

Setup, scheduling, and installation:

- `schedule` no longer writes to a fixed temporary name, which could overwrite
  another file through a symlink, and checks saved configuration before it
  changes launchd.
- `setup` keeps the saved schedule, storage threshold, and workspace root when it is
  run again.
- `report` prints only a receipt in the format this product writes, and its text
  form includes storage health.
- Errors, `setup`, and the install scripts no longer repeat command-line input,
  configuration content, or paths outside the standard locations.
- Check ownership before changing the permissions of a data directory, and
  before scheduled maintenance writes to it.
- Preserve the existing schedule when launchd state cannot be determined, and
  report a previous schedule that could not be reloaded.
- Report a job scheduled from another LaunchAgents folder instead of calling it
  absent.
- Recognize the evening job only by the exact launch agent this product writes, and
  fail when its file cannot be removed. Similar files of other products were
  accepted, and a failed removal was reported as success.
- Adopt state that 0.3 left without a manifest only when its launcher or receipt
  proves the origin, so existing schedules keep working after an upgrade.
- `unschedule` succeeds when saved configuration is damaged and no longer creates
  state on a Mac that has none.
- `uninstall.sh` checks that its data folders are writable and that the evening job
  can be removed before it removes anything else, and removes only the files this
  product writes. It previously deleted the whole data folder, including files added
  by someone else.
- A failed install deletes only the folder it created, never one that replaced it.
- `install.sh` compares the archive itself with the published hash. It previously
  checked whichever file the checksum file named.
- `install.sh` swaps versions through a new private folder, so it never removes
  an existing one, and restores the previous version if it is interrupted.
- Install and uninstall refuse a symlinked install folder even when its path ends in
  a slash, which previously removed the folder it pointed to, and refuse command or
  data folders inside the installation folder, which upgrades erased.
- Install and uninstall reject symlinked ownership markers, and a failed fresh
  install removes any command link it created.
- Commands that leave a child process holding their output no longer hang a
  check, and captured output is limited to 1 MiB.

## 0.3.0 - 2026-09-05

- Detect Claude and Codex desktop bundles separately from standalone PATH CLIs,
  including the verified Codex bundle distributed under the ChatGPT app name.
- Keep missing standalone CLIs informational when the desktop app is detected;
  describe headless automation dependencies and checks that remain in the app.
- Add a separate, redacted manual Claude Desktop MCP inventory and document
  current desktop, CLI, and cloud configuration boundaries.
- Report distinct app copies without executing bundled runtimes or modifying
  provider installations, accounts, connectors, or schedules.

## 0.2.0 - 2026-08-23

- Rename the public project, repository, formula, release archive, and primary
  command to AI Environment Optimizer and `ai-env-optimizer`.
- Preserve `ai-optimizer` as a working command alias and accept existing v0.1
  state, install markers, environment variables, and direct-install roots.
- Keep both existing launchd service labels stable to prevent duplicate jobs,
  while new installs use the canonical state directory and environment prefix.
- Add a Homebrew same-tap formula migration so installed users upgrade without
  uninstalling or losing their opted-in service.
- Add path-free storage inventory for Claude, Codex, Claude-Mem, and product
  state with historical sessions, memories, worktrees, and active state
  protected by code-level classifications.
- Add token-verified, provider-idle, same-filesystem cleanup of allowlisted old
  caches through a recoverable private Trash folder; no scheduled deletion or
  arbitrary path mode exists.
- Add report-only storage health to evening maintenance with a configurable
  10 GiB warning threshold.

## 0.1.8 - 2026-08-23

- Add a read-only `agent-context` handshake with embedded doctor and workspace
  reports, deduplicated priorities, authorization boundaries, and completion
  gates for coding agents.
- Give Codex and Claude Code one shared repository-root operating contract,
  including distinct environment-operator and product-development workflows.
- Document and test the complete agent onboarding and verification loop.

## 0.1.7 - 2026-08-23

- Warn (and therefore fail `--strict`) when a linked skill directory cannot be
  used, while keeping its path out of both human and JSON reports.
- Document Homebrew's native, opt-in 19:30 service as the recommended scheduled
  maintenance path for Homebrew installations.

## 0.1.6 - 2026-08-22

- Keep the configured AI Optimizer executable out of the launchd plist
  entirely; a versioned product-owned launcher embeds its absolute path with
  shell-safe quoting.
- Make launcher identity stable across Homebrew keg target changes and refuse
  drifted or symlinked launcher files.
- Add live-upgrade regression coverage using a Homebrew revision change that
  removes the prior Cellar directory.

## 0.1.5 - 2026-08-22

- Replace the short-lived `/usr/bin/env` launch item with a stable,
  product-owned maintenance launcher under Application Support.
- Keep the exact AI Optimizer executable out of launchd's program arguments so
  it is not the registered launch program. This was superseded by v0.1.6 after
  live evidence showed an executable path in plist environment state was still
  associated with keg replacement.
- Refuse symlinked launcher targets and install the launcher atomically with
  owner-only permissions.

## 0.1.4 - 2026-08-22

- Use immutable `/usr/bin/env` as the launch program. This was superseded by
  v0.1.5 after live Background Task Management evidence showed macOS removed
  the generic `env` launch item.

## 0.1.3 - 2026-08-22

- Pre-create scheduled-maintenance logs with owner-only permissions and repair
  older product-owned log modes without truncating their contents.
- Refuse symlinked log targets before launchd registration.

## 0.1.2 - 2026-08-22

- Treat skill names intentionally shared across Claude, Codex, and agent roots
  as informational instead of reporting false duplicate warnings.
- Replace destructive PATH cleanup advice with safe guidance to prefer one
  executable and update or remove only a confirmed stale installation.

## 0.1.1 - 2026-08-22

- Move public product state to the collision-resistant macOS Application
  Support name `io.github.nyldn.ai-optimizer`.
- Refuse to claim or uninstall a nonempty data directory without a valid
  AI Optimizer ownership manifest.

## 0.1.0 - 2026-08-22

- Add read-only Claude Code, Codex, MCP, skills, PATH, macOS, and workspace
  diagnostics.
- Add stable human and JSON finding formats with redaction.
- Add explicit setup and product-owned evening launchd scheduling.
- Add deterministic release archives, checksum-verified direct installation,
  and provenance-gated uninstall.
