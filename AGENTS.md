# Prunr - agent notes

macOS menu bar app (Swift/SwiftUI, XcodeGen `project.yml`) plus `website/` (Vite, Vercel API, GitHub Pages).
Docs index: `docs/README.md`. Lessons: `docs/lessons.md`.

## Unattended

platform: mac for the app (code on dev, builds/tests via `mac-queue`); box for `website/`
validation: app → `mac-queue add <dir> <ref> test Prunr` green; website → `cd website && npm ci && npx vite build && npm run test:api`
may land: docs, scripts, tests, website/api backend, and non-UI app slices of the core-screen PRD (validation green); UI slices wait for Merlin
must ask: user-visible (UI, copy, UX, visuals, website pages), data/schema, scan/storage logic, pricing, roadmap/scope
never: push to main (CI + Pages deploy), release workflow, notarise, Sparkle appcast, Vercel/Pages deploy, Brevo sends, secrets
scope fence: `docs/appcast.xml`, `Releases/`, `.github/workflows/`, release/notarise scripts
deploy facts: a push to main runs CI, and Pages when `website/**` or `docs/appcast.xml` changed; the Vercel API deploys only by CLI, never on push
mac: online only when Merlin boots macOS. Workers only `mac-queue add` (waiting jobs are normal and drain on their own); never drain or ssh mbp. Hands-on Mac items go to `~/dev/pm/mac-needs.md`
core screen: build per `docs/core-screen-episodes-prd-2026-10-11.md`
own priorities: finish paused work -> bugs -> tests -> perf -> cleanup (candidates in docs/audits/)
run limits: one worker per worktree, never two on the same paths
