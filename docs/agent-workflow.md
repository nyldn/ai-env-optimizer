# Working with Codex and Claude Code

AI Environment Optimizer gives coding agents a deterministic, read-only starting point.
The repository's `AGENTS.md` and `CLAUDE.md` route both Codex and Claude Code to
the same command:

```sh
./bin/ai-env-optimizer agent-context --json
```

Use the installed command instead when you are not working from a checkout:

```sh
ai-env-optimizer agent-context --json
```

## What the handshake returns

The single JSON document contains:

- `overall_status`: `healthy`, `review`, or `action_required`;
- `agent_contract`: the read-only boundary, workflow, prohibited behavior, and
  completion gates;
- `prioritized_actions`: deduplicated `P0`, `P1`, and `P2` findings with their
  affected tools and existing remediation;
- `reports.doctor`: current macOS, tool, MCP, skill, and product findings;
- `reports.scan`: the same health evidence plus privacy-preserving workspace
  coverage.

The command does not write configuration, start services, install packages,
authenticate providers, or edit repositories. Its exit behavior matches
`doctor` and `scan`: required failures exit 1, while warnings exit 1 only with
`--strict`.

## Recommended agent loop

```text
read repository instructions
        ↓
run agent-context --json
        ↓
inspect prioritized evidence
        ↓
stay read-only or apply an explicitly requested, reversible repair
        ↓
run focused native verification
        ↓
run agent-context --json again and report remaining findings
```

This deliberately separates diagnosis from mutation. An LLM can understand
what to inspect and how to verify it without receiving blanket authority to
rewrite the host.

## Starting a session

For a desktop workflow, open the local repository in Codex or Claude Desktop's
Code tab and ask the agent to run the handshake. Confirm that its shell runs
on the Mac being assessed. Chat, Cowork, and cloud sessions may not have that
host access. Use Terminal and share the redacted report when needed. See
[desktop capabilities and CLI dependencies](desktop-applications.md).

From the repository root, start either agent normally:

```sh
codex
```

or:

```sh
claude
```

A useful first request is:

> Assess this Mac's AI coding environment. Follow the repository agent
> contract, fix only safe and reversible issues I authorized, and report
> anything that needs my decision.

Codex automatically discovers `AGENTS.md`; Claude Code loads `CLAUDE.md`, which
imports the same contract.

## Evening receipts

When the user asks what changed overnight or about a notification, read the stored
result instead of starting a new check:

```sh
./bin/ai-env-optimizer report --json
```

`problems` maps the open finding IDs to their status, and `changes` lists the `new`,
`worsened`, and `resolved` ones, or is `null` for a first run. After a skipped or
incomplete run, use the same keys inside `last_completed`. The IDs match those in
`scan --json`, which has the details and next steps. Five exist only in receipts:
`storage.size` means that the total is over the warning threshold,
`storage.unknown_sources` that some locations could not be measured, and
`storage.inventory` that none could. Run `storage --json` for their current values.
`disk.reclaimable` means that the weekly disk preview found about 5 GB or more, and
`disk.preview` that it could not complete. Run `disk --json` for a new preview.

## Storage requests

Make storage inventory the first command only when the user asks about storage
or the latest evening receipt reports a warning:

```sh
./bin/ai-env-optimizer storage --json
```

The output is read-only and excludes paths and filenames. Historical sessions,
transcripts, Claude-Mem knowledge, worktrees, and active plugin state are
protected. If the user wants cache reclamation, produce a dry-run first and
show its aggregate counts and token. Do not apply that token until the user has
explicitly approved the same `--older-than` and `--min-size` filters. Scheduled
maintenance never supplies that approval and never runs cleanup.

For the rest of the Mac, `disk --json` previews what Mole finds and returns totals and a
token. Tell the user to read `disk-preview.json` in the data folder (`list` says where), which can include files in
their projects, and run `disk --apply` only after they approve that list. Never run
`mo clean`, which deletes for good and empties the Trash.
