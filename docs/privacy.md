# Privacy

AI Environment Optimizer has no telemetry and sends no diagnostic data anywhere.

## Read

The doctor may inspect:

- macOS version and architecture;
- executable presence and version output, from which only the version number is
  reported. This runs `--version` for tools found on PATH, so a wrapper script
  there does whatever it does for that flag;
- whether Claude Code and Codex MCP configuration can be parsed, and how many
  servers it defines, including `.mcp.json` in projects Claude Code has recorded;
- counts, basic frontmatter health, and SKILL.md content hashes (compared
  locally, never reported) for known skill directories;
- counts and Git state for direct child workspaces, read with Git's optional
  locks, file-system monitor hooks, and content filters such as Git LFS disabled.
  A workspace whose filters cannot all be disabled is reported as unchecked, and
  uncommitted changes inside submodules are not looked for. Git may not contact a
  remote, so a partial clone that lacks the needed objects is unchecked too;
  so is one where only files with a content filter may have changed;
- AI Environment Optimizer-owned configuration and launchd state;
- power, FileVault, automatic login, and software update settings. The account name used
  for automatic login is discarded;
- labels and environment variable names of launch agents in `~/Library/LaunchAgents`, and
  how each one last ended. Values are never read;
- the names of variables in the current environment, and three settings in Claude Code and
  Antigravity configuration that select an API key. Values are only tested for being empty;
- owner and permissions of Claude, Codex, and Gemini login files, never their contents;
- aggregate allocated bytes and age buckets for a fixed catalog of AI-related
  storage locations and additional `~/.claude-*` and `~/.codex-*` profiles.

## Never report

- environment variable values;
- command arguments;
- tokens, passwords, API keys, or authorization headers;
- launch agent labels, or the account used for automatic login;
- MCP server names, commands, arguments, URLs, or query strings;
- repository names, paths, remotes, file names, or file contents.
- skill names or additional profile names;
- storage source paths, original paths or filenames, session content, or
  transcript content.

Paths shown during explicit setup are shortened to `~` for the current home.
Unexpected check failures discard command output and become an `unknown`
finding.

## Write

`doctor`, `scan`, and `agent-context` do not write. Storage inventory and
cleanup preview do not write either. `disk` runs Mole's preview in a sandbox without network
access. Mole writes the list of items, which contains private paths, to
`~/.config/mole/clean-list.txt`, and a log to `~/Library/Logs/mole`. AI Environment
Optimizer saves the items that can move, with their paths, as the owner-only
`disk-preview.json` in its data folder, and deletes that file after an apply if the folder is writable. It prints only
totals per section, never a path, and keeps only totals in receipts.
`setup`, `schedule`, and `unschedule` write or remove only AI Environment
Optimizer-owned files and the documented launchd label.
Scheduled maintenance replaces one local latest-run receipt after the execution-time
evening guard, keeps a copy of each completed one for 30 days (the newest until another
run completes), and may show a local macOS
notification containing only public finding IDs. An incomplete run records the
class of the error, never its message. `report` checks the shape of a receipt, not who wrote
it: only your own account can write to the data folder. Configuration, receipts, and scheduler
logs use owner-only permissions. Its fixed maintenance launcher is also
owner-only and uses only the shell-quoted absolute executable path written by the explicit `schedule`
command. That path does not appear in the launchd plist.

AI Environment Optimizer refuses to claim a nonempty Application Support directory unless
its state manifest already proves product ownership. A folder that version 0.3 or
earlier left without a manifest is adopted only if it holds nothing but `bin`,
`logs`, and `reports`, and a launcher or run receipt in the exact format this
product writes proves the origin.

Storage cleanup apply and `disk --apply` are the only mutations of third-party storage.
Neither runs from the evening job, and neither accepts a path.

`disk --apply` moves the items of a list that is at most an hour old and still has the
approved token. An item must still be the same file or folder, compared by device and inode
just before its move; the race described below remains. Folders move as a whole, including
files added to them since the preview.
A list that is not fully understood is refused. The sandbox stops Mole from writing outside
its own folders and the shared temporary files that the system's bash and `mktemp` name, using the network, sending Apple Events, and starting `launchctl`, `open`,
`osascript`, or `sudo`. It does not limit what Mole can read, apart from the Trash, or every
way to reach another macOS service. Mole skips apps that were running during
the preview, but an app started later is not noticed.

Storage cleanup apply
protects sessions, transcripts, memories, worktrees, plugin state, and VM
bundles, and moves only catalog-allowlisted regenerable caches or the two
scheduler logs this product writes. It compares real folders, not only paths, so
a cache that links to or from protected data is refused. It requires a fresh preview token, stopped provider processes,
and a same-filesystem move into a new private Trash folder. Its receipt omits
original paths or filenames. AI Environment Optimizer never empties Trash and
scheduled maintenance never invokes cleanup.

Storage cleanup apply revalidates identity metadata immediately before each rename. A
same-user process with concurrent write access could still change a directory
between that check and the rename because Ruby 2.6 has no portable
directory-descriptor-relative rename API. Provider-process refusal, allowlisted
roots, fresh private destinations, and recoverability through Trash bound this
residual race; it is not a protection against a hostile process already
running as the same macOS user.

Before cleanup, links in protected folders are checked for ones that lead into a
cache, but links found behind those links are not followed. Data stored in a
provider's cache and reached only through two or more links can therefore be moved,
and stays recoverable from Trash. A link to a folder that contains the cache, such as
one to `~/.codex` itself, does not mark the cache as protected. An additional profile whose own cache folder is
a link to the default cache shares that cache, which is then cleaned like any other.
