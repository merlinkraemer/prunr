@AGENTS.md

## Orchestrator

This project runs as one always-on `claude-rc@prunr` thread on `dev` (see the `orchestrator` skill). Live state: `docs/STATE.md`; history: `docs/journal.md`; worker rulebook: `AGENTS.md` `## Unattended`.

- Seat (Max plan) by default; API credit runs only when Merlin says "use credits".
- Night runs follow the `nightly-run` skill.
- Permissions: global policy plus this repo's `.claude/policy.json`; no per-repo ask lists.
- Merlin decides roadmap, anything user-visible, outward actions and taste; those wait as a numbered item in STATE.md "Waiting on Merlin" with a recommendation and a branch. Routine engineering is yours to decide. Protected pushes, deploys, releases and prod data writes still need his explicit go.
