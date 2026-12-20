# Prunr - state

_Updated: 2026-12-20 (weekly recon) by prunr thread (claude-rc, on dev). Live state only, max ~80 lines. History: docs/journal.md, facts: memory, long-term: docs/product-roadmap-2026-09-07.md._

## Direction
Stage: push week 7-11 Dec is over. No night run armed; landing page (live popover + sign-up B) is the live thread work, waiting on Merlin's look since 12-14. Linux version parked until Pad ships.
## Run
nightly: none armed (last: stopped 2026-12-10, sprint 13:50-17:00 UTC, seat, cap 2; summary docs/nights/2026-12-10.md)
review: landing preview :4193/landing-live/ (sign-up B + popover matched to the real app 12-14; served by systemd unit review@4193)
open: none - night/N10-all landed on local main after the stop (Mac PASS 622).
backlog left: none from the 10 Dec list; next candidates from docs/audits/ (dead code removal, older migration tests).

## Ship target
A stranger downloads the alpha (website or Homebrew) and gets a one-glance answer to "what grew". Current: alpha.28 build 29 live since 2026-11-30 (Sparkle, website, brew cask). Next done criterion: tester feedback on alpha.25-27 shows the core screen answers it, no new bugs.

## Rulebook
AGENTS.md ## Unattended. UI/schema lands only on Merlin's ok. No push to main, deploy or release without his go for that action.

## Waiting on Merlin
1. Tester feedback: still 1 item (2026-10-28, positive), nothing on alpha.25+ yet (checked 12-01) - rec: recheck weekly - branch: none
2. Background reconciliation + watcher pre-arm still gated on Full Disk Access; access loss after a scan would show skipped folders as a big shrink - rec: decide after beta feedback - branch: none
3. Security review 2026-11-23 (PM review 2026-11-23, repo is public): no secrets in repo or history. Not fixed, per Merlin 11-23 "no fixes should run now":
   a. medium: hardcoded default feedback token in website/api/feedback.js:9 (anyone can post feedback, spam/Brevo cost only)
   b. low: tailnet hostname in docs/STATE.md and docs/journal.md on origin/main - scrubbed on local main 12-14, leaves origin with the next push (history keeps it)
   c. low: real home paths/username in MainViewModel.swift:315, docs/cpu-leak-analysis-2026-06-15.md, docs/real-data-harness.md
   d. low/info: non-timing-safe token compare, GitHub secret scanning off, release.yml input interpolation
   - built 12-08 night on night/N4-security (7fe6810, website tests 20/20, 2 Fable rounds; mac test 20261208-143048-N4-d6f1eabf0-test pending). Endpoint now needs FEEDBACK_SHARED_TOKEN in Vercel and fails closed (503) without it. The app ships the token "prunr-alpha-feedback-v1" (FeedbackService.swift:90), so a new value breaks feedback from alpha.28 and older.
   - decide: 1 (rec) set FEEDBACK_SHARED_TOKEN to the current app value, then land + deploy; 2 ship an app build with a new token first, then rotate. You: enable GitHub secret scanning + push protection. History not rewritten (old tailnet host, a Cloudflare account id in .wrangler cache, old paths) - branch: night/N4-security
4. Branches: 8 stale ones dropped 12-13 per PM recon (tips in journal). Kept: chore/social-gif, chore/social-gif-v2, feat/demo-mode (marketing tooling) plus the open picks in items 3, 5, 7, 8, 9 - rec: none - branch: none
5. v33 post-update freeze fix (night/N2-v33-rebuild): now Mac-validated 12-09, full suite PASS. The 45-min timeouts were a test bug (seed never created the index row, untimed wait), fixed test-only; Fable review found the fix sound. Speed fix O51 measured 12-09: clustered 1-2% faster, scattered ~10% slower, rec drop it. Report: docs/nights/2026-12-09-T1-freeze-hang.md
   - decide: 1 (rec) land the freeze fix and ship it in the next alpha; 2 hold. UI leftovers for your pick: pending category shows a blank list ("Updating index..." row, rec, or keep blank); a tap can strand mid-load if the rebuild finishes in between; pending tap no longer reveals a sole file in Finder - branch: night/N2-v33-rebuild

7. Landing: live popover replica + Homebrew line built; sign-up = version B picked 12-14 (email pill + "Get updates", download as text link with caption, quiet brew line), built + previewed at :4193/landing-live/ - rec: merge to main once he's happy (main push = Pages deploy) - branch: feat/landing-live-popover

8. Launch pack drafts (12-08 night) on night/N6-launch-pack (1abe095, 3 Fable rounds). Review: <review-host>:4193/launch-pack/. Recs: Show HN on the repo URL, first comment in your own words (HN bans generated text), r/macapps R1, launch Tue 12 Jan 2027 14:00 UTC. Blockers before launch: v33 freeze fix shipped, feedback token decision, README "Nothing leaves your Mac" is wrong, landing still "coming soon". Keep the pack off public main (playbook + price idea). DiskFox already does "what changed" - branch: night/N6-launch-pack

9. Demo GIFs (Merlin 12-10): too automated, he records his own. night/N3-demo-gifs parked (renderer kept as tooling).

11. Push local main to origin (99 commits, docs/tests/website-api only, secret scan clean, host scrubbed). PM relayed a go 12-14; asked Merlin first-hand in chat, no answer yet - rec: yes - branch: main

10. New from night 10 Dec (rec first):
   a. Signup rate limit landed on local main (website tests 47/47, Fable reviewed). Goes live only with a Vercel API deploy - rec: deploy together with the feedback token change (item 3) - branch: main
   b. Browsers writing nonstop cost ~1 refresh/s while busy: ignore -wal/-shm/-journal files in the watcher noise filter (scan logic) - rec: yes, small - branch: none yet
   c. Sizes just under a unit read "1000 KB" instead of "1 MB" (copy) - rec: fix - branch: none yet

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
- 2026-12-20 recon: nothing running, no Prunr jobs in the Mac queue. Local main 99 ahead of origin, push waits on Merlin (item 11). Landing preview waits on his look (item 7).
- 2026-12-13 recon: nothing running, Mac queue empty. Local main 96 commits ahead of origin (unpushed; note item 3b: STATE/journal carry the tailnet host, publishes on push). Landing: live popover done, sign-up 5 versions waiting on pick.
- 2026-12-10 sprint: signup rate limit + long-scan perf/leak tests + code audits landed locally; data-safety tests, 90-day DB simulation and a rare crash fix landed after the stop (Mac PASS 622). Mac queue was the bottleneck (150 MB result copy per job).
- 2026-12-10: night 9 Dec done. Landed locally (not pushed): Mac tests no longer quit Prunr, fuzz hardening + footer crash fix, research docs (competitors, App Store vs DMG, pricing). Main Mac PASS.
- Ready to pick: v33 freeze fix (Mac PASS, land rec), demo GIFs, landing variants, launch pack. O51 speed fix: drop (slower on scattered dirs).
- Review: <review-host>:4193/demo-gifs/ , :4193/landing-variants/ , :4193/launch-pack/
- alpha.28 build 29 live. Local main ahead of origin (unpushed).
