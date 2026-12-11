# ADR-0008: Merge managed keys into Claude Code's `settings.json`

Status: Accepted

## Context

Claude Code writes to `~/.claude/settings.json` itself: `autoMode` rules,
notification choices, anything set through `/config`. As a plain chezmoi file,
every one of those writes made the target drift.

The settings merged on 2026-11-15 (`attribution`, `skillOverrides`) were still not
live on 2026-12-11. Applying them would have deleted the `autoMode` rules that
guard the Ansible vault and the Kubernetes playbooks. Those rules also describe
the home network, so they cannot be committed to this public repository.

## Decision

`home/dot_claude/modify_settings.json` is a chezmoi modify script. It deep-merges
the keys this repository manages over the live file and leaves the rest alone.

`jq` does the merge rather than chezmoi's `modify-template`, whose JSON output
sorts keys: each write by Claude Code would show up as drift again.

## Consequences

- A managed key wins over a change made in Claude Code; a key absent from the
  script is never touched.
- Removing a key from the script does not remove it from the machine.
- Arrays are replaced, not merged: a hook added locally under `SessionStart` is lost.
- Merging into an existing file needs `jq`. A first install does not.
