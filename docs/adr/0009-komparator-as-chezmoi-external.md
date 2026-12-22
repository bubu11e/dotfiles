# ADR-0009: Install komparator as a pinned chezmoi external

Status: Accepted. Exception to ADR-0006.

## Context

The `komparator` skill is not self-contained. Its `SKILL.md` runs `komparator.py`
from the parent of the skill directory, and that program writes `dossiers/`,
`cache/` and `sessions/` (login cookies) there. Vendoring `skill/` alone gives a
skill whose every command fails. Upstream also has no licence, and this
repository is mirrored publicly, so its files cannot be copied here.

## Decision

`home/.chezmoiexternal.toml` unpacks the upstream archive at a pinned SHA into
`~/.local/share/komparator`, and `~/.claude/skills/komparator` is a symlink to its
`skill/` directory. Renovate bumps the SHA.

## Consequences

- A bump shows only a new SHA: read the upstream diff before merging. gitleaks
  does not scan the content either.
- The external must never be `exact`, which would delete dossiers and sessions. In
  return, a file removed upstream lingers until deleted by hand.
- `chezmoi apply`, including the CI dry run, needs `git.ipv5.fr` to be reachable
  when the archive is not cached.
- `uv` and Playwright's Firefox (`make setup`) are installed by hand.
