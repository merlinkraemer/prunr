# Prunr - state

_Updated: 2026-12-09 by prunr thread (claude-rc, on dev). Live state only, max ~80 lines. History: docs/journal.md, facts: memory, long-term: docs/product-roadmap-2026-09-07.md._

## Direction
Stage: off ICE for the week of 7-11 Dec (Merlin 7 Dec: "do another prunr push"; PM go 8 Dec 14:18 UTC). Nightly runs armed, see ## Run. Linux version stays parked until Pad ships.
Core screen settled 2026-10-11 and shipped in alpha.25 (docs/core-screen-episodes-prd-2026-10-11.md). Lens: growth as a sentence ("Since last week, 14 GB appeared: 9 in Xcode caches..."). Parked: website DMG vs App Store, price (~EUR 5.99 one-time).

## Run
nightly: stopped 2026-12-09 (Merlin: "nightly queue is over now"; setup fixes applied today) · was armed 2026-12-08 · until 2026-12-10 (paused: weekly usage limit until 2026-12-10 17:00 UTC) · cap 2 · landing tight · desk mac
rules: every result gets >=2 Fable review rounds; visuals opened and refined 2-3 rounds; taste calls as 2-3 options in the lab Inbox; Mac only via mac-queue (Mac on all night, PM 8 Dec); each worker in its own worktree on dev; nothing pushed, released, deployed or sent.
targets: N1 test-host bundle ID (fixes Mac tests quitting Prunr) · N2 v33 index-rebuild non-blocking (no post-update freeze) + drain/O51 benchmark · N3 synthetic disk-bloat demo + 12 looping dark/light GIFs · N4 security cleanup branch (feedback token, home paths, secret-scanning how-to) · N5 3 landing page variants (branch, Inbox) · N6 Show HN/Reddit launch pack, 2-3 options, drafts only · N7 scanner/parser fuzzing + crash dossier
backlog: B1 investigate prunr mac-queue test FAIL(65) 11-29/11-30 · B2 v32->v33 migration test from a real-shaped snapshot · B3 growth-sentence formatter edge-case tests · B4 low-disk alert threshold tests · B5 full-scan perf harness on a synthetic tree (mac-queue) · B6 DB size growth test over 90 simulated days · B7 O27a watcher churn harness (browser WAL) + report · B8 Swift 6 strict-concurrency audit on a branch (Sendable/Row gap) · B9 Xcode 16.4 runner compatibility check · B10 dead-code report · B11 test coverage report + gaps list · B12 accessibility audit of the core screen (report; fixes on a branch for review) · B13 localization readiness audit · B14 merlins-internet launch post draft, 2-3 angles · B15 press kit draft (one-liner, taglines x3, screenshot list) · B16 README refresh options · B17 competitor scan doc (DaisyDisk, GrandPerspective, OmniDiskSweeper, CleanMyMac) · B18 App Store vs DMG research doc · B19 pricing research doc · B20 onboarding/Full Disk Access copy options (branch, Inbox) · B21 fixes for fuzz crashes from N7 (branch) · B22 website API: timing-safe compare + tests (if not in N4) · B23 release.yml interpolation hardening proposal (doc only, scope fence) · B24 feedback inbox check (read-only) · B25 download stats snapshot (read-only) · B26 docs/README index refresh · B27 demo-mode branch rebased on main (if not in N3) · B28 lessons.md prune · B29 memory/leak check of a long scan (mac-queue) · B30 menu bar icon state options (branch, Inbox) · B31 changelog draft for next alpha · B32 tester outreach message drafts (not sent)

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
   - built 12-08 night on night/N4-security (7fe6810, website tests 20/20, 2 Fable rounds; mac test 20261208-143048-N4-d6f1eabf0-test pending). Endpoint now needs FEEDBACK_SHARED_TOKEN in Vercel and fails closed (503) without it. The app ships the token "prunr-alpha-feedback-v1" (FeedbackService.swift:90), so a new value breaks feedback from alpha.28 and older.
   - decide: 1 (rec) set FEEDBACK_SHARED_TOKEN to the current app value, then land + deploy; 2 ship an app build with a new token first, then rotate. You: enable GitHub secret scanning + push protection. History not rewritten (old tailnet host, a Cloudflare account id in .wrangler cache, old paths) - branch: night/N4-security
4. Unmerged branches (cleanup 11-24): chore/social-gif, chore/social-gif-v2, feat/demo-mode (keep, marketing tooling), drain/O51 (land? perf: resolve dir ids once per chunk, never Mac-tested on its own), feat/brew-download local+remote (drop, superseded by the live download page) - rec: drop feat/brew-download on your yes - branch: see list
5. v33 post-update freeze: fix written 12-08 night on night/N2-v33-rebuild (c1250c1): index built in a read snapshot then swapped in a short write; category taps open at once; 3 new tests; Fable x2. NOT Mac-validated: 4 jobs timed out at 2700s (normal ~7 min), Cause of the timeouts found 12-09: mac-queue timeouts left the remote test shells looping on the Mac (20 at once, killed 12-09 01:40Z), so runs collided; pending N2 jobs and the plain-main control should now give a real answer. mac-queue still needs a remote kill on timeout. O51 + 200k ingest benchmark on night/N2-O51 (88abf12) vs night/N2-bench-main (a34c659), no numbers yet.
   - decide: A (rec) wait for the control run, then fix or requeue; B busy-disk risk: all 3 snapshot attempts can go stale and fall back to the long writer hold (alt: replay changes since the snapshot); C pending category shows a blank list: add an "Updating index..." row (rec) or keep blank - branch: night/N2-v33-rebuild
6. Mac tests quit Merlin's running Prunr: fixed 12-08 night on night/N1-test-host (812fa91, Test config with host id com.prunr.app.testhost; mac-queue PASS, Fable x2). You: on the Mac run xcodegen generate and commit pbxproj + scheme (Linux can't; CI Repo Checks diffs it and was already ~170 lines off). Earlier FAIL(65) jobs were branch bugs, already fixed on main - branch: night/N1-test-host

7. Landing page variants (12-08 night): A growth-sentence hero, B developer, C calm, on night/N5-landing (67e767c, 3 look rounds + 2 Fable rounds, build green). Review: https://dev.tail87069a.ts.net:4193/landing-variants/ (python server, not in ports.tsv). Merging as is would publish all 3 pages via Pages. Unverified claims: notarized, auto updates, data stays local; screenshots show October.
   - pick: 1 (rec) A plus B's "what it watches" block; 2 B; 3 C - branch: night/N5-landing

8. Launch pack drafts (12-08 night) on night/N6-launch-pack (1abe095, 3 Fable rounds). Review: https://dev.tail87069a.ts.net:4193/launch-pack/. Recs: Show HN on the repo URL, first comment in your own words (HN bans generated text), r/macapps R1, launch Tue 12 Jan 2027 14:00 UTC. Blockers before launch: v33 freeze fix shipped, feedback token decision, README "Nothing leaves your Mac" is wrong, landing still "coming soon". Keep the pack off public main (playbook + price idea). DiskFox already does "what changed" - branch: night/N6-launch-pack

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
Nightly run 8-10 Dec: see ## Run. Earlier: Q1-Q18 and O1-O52 done or folded into alpha.25 (journal). Open doubts carried from the hands-on build: O27a watcher churn from browser WAL (watch in feedback); O30a quiesce-timeout error copy needs Merlin if it ever shows.

## Rundown
- 2026-12-09: nightly run stopped (Merlin "nightly queue is over now"); weekly usage limit until 10 Dec 17:00 UTC. Night summary: docs/nights/2026-12-08.md.
- Landed: nothing (landing tight). On branches: N1 test host (mac PASS), N2 v33 freeze fix + O51 bench (not Mac-validated), N3 demo GIFs (render pending), N4 security (website 20/20), N5 landing variants, N6 launch pack, N7 fuzz (WIP, stopped by limit).
- Open Mac jobs (pending, wait for macOS): N2 c1250c1 test, N2-O51 88abf12 test, N2-bench test, N3 render x2. Earlier N2 runs timed out (leftover remote shells, killed 12-09 01:40Z).
- Review: https://dev.tail87069a.ts.net:4193/landing-variants/ and :4193/launch-pack/
- alpha.28 build 29 live on all three channels. Local main docs commits ahead of origin (unpushed).
