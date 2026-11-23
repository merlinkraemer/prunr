# Prunr - state

_Updated: 2026-11-23 by orchestrator (on dev). Live state only, max ~80 lines. History: docs/journal.md, facts: memory, long-term: docs/product-roadmap-2026-09-07.md._

## Direction
Compass: not iced, design mode, alongside Pad/Bounce. Core screen settled 2026-10-11 and shipped in alpha.25 (docs/core-screen-episodes-prd-2026-10-11.md). Lens: growth as a sentence ("Since last week, 14 GB appeared: 9 in Xcode caches..."). Parked: website DMG vs App Store, price (~EUR 5.99 one-time).

## Ship target
A stranger downloads the alpha (website or Homebrew) and gets a one-glance answer to "what grew". Current: alpha.25 build 26 live since 2026-11-17 (Sparkle, website, brew cask). Next done criterion: tester feedback on alpha.25 shows the core screen answers it, no new bugs.

## Rulebook
AGENTS.md ## Unattended. UI/schema lands only on Merlin's ok. No push to main, deploy or release without his go for that action.

## Waiting on Merlin
1. Tester feedback: still 1 item (2026-10-28, positive), nothing on alpha.25 yet (checked 11-23) - rec: recheck weekly - branch: none
2. Background reconciliation + watcher pre-arm still gated on Full Disk Access; access loss after a scan would show skipped folders as a big shrink - rec: decide after beta feedback - branch: none
3. Security review 2026-11-23 (~/dev/pm/reviews/2026-11-23-security-prunr.md, repo is public): no secrets in repo or history. Not fixed, per Merlin 11-23 "no fixes should run now":
   a. medium: hardcoded default feedback token in website/api/feedback.js:9 (anyone can post feedback, spam/Brevo cost only)
   b. low: tailnet hostname in docs/STATE.md and docs/journal.md on origin/main
   c. low: real home paths/username in MainViewModel.swift:315, docs/cpu-leak-analysis-2026-06-15.md, docs/real-data-harness.md
   d. low/info: non-timing-safe token compare, GitHub secret scanning off, release.yml input interpolation
   - rec: one small branch for a, c and secret scanning when Merlin says go; accept history - branch: none (report only)
4. Local main is 2 docs commits ahead of origin (c6d1e3a token rotation, 65ff5c4 CLAUDE.md stub); review says trim secret-store details from them before the next main push - rec: trim at next push - branch: main
5. [done 2026-11-23, Merlin "cleanup yes go"] Removed 3 clean worktrees + old test-log dir, deleted 146 branches already merged into main. Kept 7 unmerged: backup/main-before-rebase, chore/social-gif(-v2), drain/O51, feat/beta-polish-7-10-11, feat/brew-download (superseded landing caption), feat/demo-mode - rec: keep - branch: none

## Done recently (details in journal)
- 11-17 review build landed + alpha.25 build 26 shipped (core screen, DB shrink, pulse, low-disk alert).
- 11-17 Homebrew tap live (merlinkraemer/homebrew-prunr), cask auto-bumps hourly, brew line on the download page.
- 11-18 brew installs counted separately on prunr-web (API deploys only by Vercel CLI, not on push).
- 11-20 DOWNLOAD_STATS_TOKEN rotated, in BWS + Vercel prod; stats 200 (26 downloads all time).
- 11-23 CLAUDE.md Orchestrator block cut to the 2-line stub.

## Queue
Empty. Q1-Q18 and O1-O52 done or folded into alpha.25 (journal). Open doubts carried from the hands-on build: O27a watcher churn from browser WAL (watch in feedback); O30a quiesce-timeout error copy needs Merlin if it ever shows.

## Rundown
- alpha.25 is out on all three channels; no new tester feedback yet.
- Security review clean of secrets; one medium (feedback endpoint default token) waits on Merlin.
- Nothing running for Prunr; mac-queue has no Prunr jobs.
