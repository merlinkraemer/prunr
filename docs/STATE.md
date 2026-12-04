# Prunr - state

_Updated: 2026-12-04 by orchestrator (Omarchy thread, on dev). Live state only, max ~80 lines. History: docs/journal.md, facts: memory, long-term: docs/product-roadmap-2026-09-07.md._

## Direction
Stage: ICE (Merlin's triage 2026-12-04 via PM). No queue runs, no new workers, no refill, land nothing new, branches stay as they are. No Linux version; revisit after Pad ships.
Before ICE: design mode, alongside Pad/Bounce. Core screen settled 2026-10-11 and shipped in alpha.25 (docs/core-screen-episodes-prd-2026-10-11.md). Lens: growth as a sentence ("Since last week, 14 GB appeared: 9 in Xcode caches..."). Parked: website DMG vs App Store, price (~EUR 5.99 one-time).

## Ship target
A stranger downloads the alpha (website or Homebrew) and gets a one-glance answer to "what grew". Current: alpha.28 build 29 live since 2026-11-30 (Sparkle, website, brew cask). Next done criterion: tester feedback on alpha.25-27 shows the core screen answers it, no new bugs.

## Rulebook
AGENTS.md ## Unattended. UI/schema lands only on Merlin's ok. No push to main, deploy or release without his go for that action.

## Waiting on Merlin
1. Tester feedback: still 1 item (2026-10-28, positive), nothing on alpha.25+ yet (checked 12-01) - rec: recheck weekly - branch: none
2. Background reconciliation + watcher pre-arm still gated on Full Disk Access; access loss after a scan would show skipped folders as a big shrink - rec: decide after beta feedback - branch: none
3. Security review 2026-11-23 (PM review 2026-11-23, repo is public): no secrets in repo or history. Not fixed, per Merlin 11-23 "no fixes should run now":
   a. medium: hardcoded default feedback token in website/api/feedback.js:9 (anyone can post feedback, spam/Brevo cost only)
   b. low: tailnet hostname in docs/STATE.md and docs/journal.md on origin/main
   c. low: real home paths/username in MainViewModel.swift:315, docs/cpu-leak-analysis-2026-06-15.md, docs/real-data-harness.md
   d. low/info: non-timing-safe token compare, GitHub secret scanning off, release.yml input interpolation
   - rec: one small branch for a, c and secret scanning when Merlin says go; accept history - branch: none (report only)
4. Unmerged branches (cleanup 11-24): chore/social-gif, chore/social-gif-v2, feat/demo-mode (keep, marketing tooling), drain/O51 (land? perf: resolve dir ids once per chunk, never Mac-tested on its own), feat/brew-download local+remote (drop, superseded by the live download page) - rec: drop feat/brew-download on your yes - branch: see list
5. alpha.28 note: after the update, taps on rows do nothing for ~5 min while the index rebuilds (v33) - rec: watch tester feedback - branch: none
6. Mac tests quit Merlin's running Prunr (test host shares bundle id com.prunr.app) - rec: separate bundle id for the test host - branch: none

## Done recently (details in journal)
- 11-29 alpha.27 build 28 shipped: review fixes (smaller-changes tail, ~/Builds and dev caches as Developer, footer day), "since <day>" on older rows, Finder icons in drill-downs; Sparkle, website, brew cask live
- 11-29 O54 landed on local main (not pushed): 4 review bugs fixed (smaller-changes tail, ~/Builds, dev caches + generic icon, footer day), Mac tests green
- 11-24 cleanup: merged/patch-equivalent branches and worktrees removed (local 6 branches, remote main + feat/brew-download), stray May scratch files archived to .agent/; CI red since 11-17 was the committed Xcode project lagging new test files, fixed by the alpha.26 release commit
- 11-23 alpha.26 build 27 shipped: automatic scans at background priority (fix for ~105% CPU during the daily full rescan); Sparkle, website and brew cask live
- 11-17 review build landed + alpha.25 build 26 shipped (core screen, DB shrink, pulse, low-disk alert).
- 11-17 Homebrew tap live (merlinkraemer/homebrew-prunr), cask auto-bumps hourly, brew line on the download page.
- 11-18 brew installs counted separately on prunr-web (API deploys only by Vercel CLI, not on push).
- 11-20 DOWNLOAD_STATS_TOKEN rotated, in the secret store + Vercel prod; stats 200 (26 downloads all time).
- 11-23 CLAUDE.md Orchestrator block cut to the 2-line stub.

## Queue
Empty. Q1-Q18 and O1-O52 done or folded into alpha.25 (journal). Open doubts carried from the hands-on build: O27a watcher churn from browser WAL (watch in feedback); O30a quiesce-timeout error copy needs Merlin if it ever shows.

## Rundown
- alpha.28 build 29 out on all three channels (B1 rename, C2 path caption, dev caches under Developer).
- Nothing running: no workers, no worktrees, no Prunr mac-queue jobs. Local main docs commits ahead of origin (unpushed).
- Mac (2026-12-02): online only when Merlin boots macOS; mac-queue jobs wait, hands-on items go to ~/dev/pm/mac-needs.md.
- 2026-12-01 new Omarchy thread took over from the handoff; feedback rechecked, still only the alpha.24 item.
- 2026-12-04 Linux plan decided, parked: UI as Omarchy plugin (bar-widget + QML panel over CLI/timer); Merlin: plan only, Linux not a current focus.

