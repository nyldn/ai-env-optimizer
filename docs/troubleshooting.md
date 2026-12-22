# Troubleshooting

## The command is not found after direct install

The installer links the command into `~/.local/bin`. Add that directory to
zsh once:

```sh
echo 'export PATH="$HOME/.local/bin:$PATH"' >> ~/.zshrc
exec zsh
```

## JSON consumers fail

Use `ai-env-optimizer doctor --json` or `scan --json`. These write exactly one
JSON document to stdout. Do not merge stderr into stdout.

## A missing tool is a warning

Claude Code, Codex, Graphify, Claude-Mem, and ATK are detected independently.
Missing optional tools warn and exit 0. Use `--strict` when warnings should
fail CI.

## The launch agent is not loaded

For a Homebrew install:

```sh
brew services info nyldn/tap/ai-env-optimizer
brew services restart nyldn/tap/ai-env-optimizer
```

For a direct install or custom schedule:

```sh
ai-env-optimizer schedule status
ai-env-optimizer unschedule
ai-env-optimizer schedule
```

The scheduler is idempotent and reconciles file and launchd state. It owns only
`io.github.nyldn.ai-optimizer.daily`.

Do not run both scheduling modes. Stop the Homebrew service before enabling a
custom AI Environment Optimizer schedule.

## A morning run says skipped

launchd coalesces calendar events missed while a Mac sleeps and may start the
job when the computer wakes. AI Environment Optimizer rechecks local time and records
`skipped_outside_window` instead of scanning outside 19:00-02:00.

## An MCP configuration could not be parsed

The configuration exists but is invalid, unreadable, or a link to a missing file.
Open `~/.claude.json`, `~/.claude/settings.json`, or `~/.codex/config.toml`, fix a
broken link or permission first, then check the syntax. If the finding says a
project `.mcp.json` could not be read, check the projects Claude Code has opened;
macOS may be blocking your terminal from folders such as Documents.

## Storage reports UNKNOWN

A location is `UNKNOWN` when it is a symlink, sits behind one, or contains a
folder your user cannot list. Its size is left out of every total, and
`storage` exits 1 so automation does not mistake a partial total for a complete
one. Cleanup preview stops when the location is a cache, or protected data that
it cannot check for links into a cache.

Find the location for the reported ID here. `App` is
`~/Library/Application Support/Claude`:

| ID | Location |
|---|---|
| `claude.projects`, `claude.transcripts` | `~/.claude/projects`, `~/.claude/transcripts` |
| `claude.plugin_cache`, `claude.marketplaces` | `~/.claude/plugins/cache`, `~/.claude/plugins/marketplaces` |
| `claude.app_cache_legacy` | `App/Cache`, when `App/Cache.noindex` also exists |
| `claude.app_cache`, `claude.code_cache`, `claude.gpu_cache` | `App/Cache` or `App/Cache.noindex`, `App/Code Cache`, `App/GPUCache` |
| `claude.local_sessions`, `claude.vm_bundles` | `App/local-agent-mode-sessions`, `App/vm_bundles` |
| `codex.sessions`, `codex.archived_sessions` | `~/.codex/sessions`, `~/.codex/archived_sessions` |
| `codex.thread_history`, `codex.generated_images` | `~/.codex/thread_history_1.sqlite`, `~/.codex/generated_images` |
| `codex.packages`, `codex.plugins` | `~/.codex/packages`, `~/.codex/plugins` |
| `codex.worktrees`, `codex.cache` | `~/.codex/worktrees`, `~/.codex/cache` |
| `claude_mem.index`, `claude_mem.database`, `claude_mem.logs` | `~/.claude-mem/chroma`, `~/.claude-mem/claude-mem.db`, `~/.claude-mem/logs` |
| `product.logs` | `logs` in this product's data folder |
| `claude.unclassified`, `claude.app_unclassified` | the rest of `~/.claude`, the rest of `App` |
| `codex.unclassified`, `claude_mem.unclassified` | the rest of `~/.codex`, the rest of `~/.claude-mem` |

Numbered `profile` IDs are the extra `~/.claude-*` and `~/.codex-*` directories
in alphabetical order. Then:

- `home.profiles` means your home folder itself cannot be listed, so extra
  profiles could not be looked for;
- for a symlink, no repair is needed if you made it on purpose; the optimizer
  does not follow it, but `storage` keeps exiting 1 and evening receipts keep
  saying `unknown` because its size stays unmeasured;
- for an unreadable folder, check its owner and permissions with `ls -leO`, or
  grant your terminal access under System Settings > Privacy & Security.

## Cleanup says the preview expired

Something in the candidate set or its filters changed after preview. Run the
same dry-run again, review the new aggregate counts, and use only its new token.
Do not reuse the old token or add a force flag.

## Cleanup asks you to close an AI application

Quit whichever of the named applications is running, rerun the dry-run because cache metadata
may have changed, then apply the new token. The optimizer will not move a
provider's live cache.

## Cleanup says the Trash folder could not be created

macOS can block a terminal from `~/.Trash`. Allow your terminal under System
Settings > Privacy & Security > Full Disk Access, or run the command in a terminal
that already has access. Nothing was moved, so the same preview can be applied again.

## Recover files moved by cleanup

Successful and partial cleanup runs preserve files under
`~/.Trash/ai-env-optimizer-<timestamp>-<token-prefix>`, grouped by public source
ID. Move the required entries back before launching the affected provider.
AI Environment Optimizer never empties Trash. The owner-only
`latest-cleanup.json` receipt records aggregate moved counts and the exact
Trash folder basename without recording original filenames.
