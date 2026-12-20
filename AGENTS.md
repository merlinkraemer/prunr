# Prunr — agent notes

macOS menu bar app (Swift/SwiftUI, XcodeGen `project.yml`) plus `website/` (Vite, Vercel API, GitHub Pages).
Docs index: `docs/README.md`. Lessons: `docs/lessons.md`.

## Unattended

platform: mac for the app (code on dev, builds/tests via `mac-queue`); box for `website/`
validation: app → `mac-queue add <dir> <ref> test Prunr` green; website → `cd website && npm ci && npx vite build && npm run test:api`
may land: docs, scripts, tests, website/api backend, and non-UI app slices of the core-screen PRD (validation green); UI slices wait for Merlin
must ask: user-visible (UI, copy, UX, visuals, website pages), data/schema, scan/storage logic, pricing, roadmap/scope
never: push to main (CI + Pages deploy), release workflow, notarise, Sparkle appcast, Vercel/Pages deploy, Brevo sends, secrets
scope fence: `docs/appcast.xml`, `Releases/`, `.github/workflows/`, release/notarise scripts
mac batching: Omarchy is Merlin's daily system; the Mac is online only when he boots macOS (Merlin 2026-12-02). Workers `mac-queue add` only (jobs wait and drain on their own, a waiting job is normal), never drain or ssh mbp. Hands-on Mac items go to ~/dev/pm/mac-needs.md for the batched Mac session
lane rules: core screen settled 2026-10-11 (Merlin lifted the "no code" rule); build per docs/core-screen-episodes-prd-2026-10-11.md
own priorities: finish paused work -> bugs -> tests -> perf -> cleanup (candidates in docs/audits/)
run limits: Mac builds/tests only via mac-queue; one worker per worktree, never two on the same paths
