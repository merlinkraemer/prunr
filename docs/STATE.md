# Prunr - state

_Updated: 2026-12-24. Live state only, keep under 6,000 bytes (only that much loads at session start). History and the longer 12-20 version: docs/journal.md. Long-term: docs/product-roadmap-2026-09-07.md._

## Direction
Landing page (live popover + sign-up B) is the live thread work, waiting on Merlin's look since 12-14. No night run armed. Linux version parked until Pad ships. Parked: website DMG vs App Store, price (~EUR 5.99 one-time); research in docs/research/.

## Run
nightly: none armed (last stopped 2026-12-10, docs/nights/2026-12-10.md)
full review (Merlin 12-23, "code review the whole thing"): 198 findings + 61 from the gap round, files in .lab/audit-2026-12-23/ (local only: all.json, gap-findings.json #199-259, verdicts/, fixes/*.md). Done, unmerged: fix/naming, fix/first-run (Mac CI green), fix/website-api, feat/landing-live-popover. Finishing: fix/live-tracking, fix/measuring, fix/lists, fix/settings (each with its gap findings). Next: merge all to review/fixes, then on the merged code #218 #219 #225 #228 #236 #238 #241 #244 #247-250 #254-256 #215 #209 #200, freeze branch #9-#11, engine scenarios + db timing, Mac tests via gh workflow run ci.yml --ref, REPORT.md, Merlin's ok. Credits $33 of max $50. Heavy commands via /srv/overflow/scratch/prunr/slot.
review: landing preview :4193/landing-live/ (systemd user unit review@4193)
backlog: none queued; candidates in docs/audits/ (dead code removal, older migration tests)

## Ship target
A stranger downloads the alpha (website or Homebrew) and gets a one-glance answer to "what grew". Live: alpha.28 build 29 since 2026-11-30 (Sparkle, website, brew cask). Next done criterion: tester feedback on alpha.25+ shows the core screen answers it, no new bugs.

## Rulebook
AGENTS.md ## Unattended. UI/schema lands only on Merlin's ok. No push to main, deploy or release without his go for that action.

## Waiting on Merlin
1. Tester feedback: 1 item (2026-10-28, positive), nothing on alpha.25+ (checked 12-01) - rec: recheck weekly - branch: none
2. Background reconciliation + watcher pre-arm gated on Full Disk Access; access loss after a scan would show skipped folders as a big shrink - rec: decide after beta feedback - branch: none
3. Security (repo is public; no secrets in repo or history). Fix built, Mac PASS, website 20/20. The endpoint then needs FEEDBACK_SHARED_TOKEN in Vercel and returns 503 without it; a value other than the one the app ships breaks feedback from alpha.28 and older.
   - decide: 1 (rec) set it to the current app value, then land + deploy; 2 ship an app build with a new token first, then rotate
   - You: enable GitHub secret scanning + push protection
   - left open: home path in MainViewModel.swift:315, release.yml input interpolation (proposal doc), git history not rewritten - branch: night/N4-security
4. Kept branches: chore/social-gif, chore/social-gif-v2, feat/demo-mode (marketing tooling) - rec: none
5. v33 post-update freeze fix: Mac PASS, Fable review sound - decide: 1 (rec) land and ship in the next alpha; 2 hold.
   - UI picks: pending category shows a blank list (rec: "Updating index..." row, or keep blank); a tap can strand mid-load if the rebuild finishes in between; pending tap no longer reveals a sole file in Finder - branch: night/N2-v33-rebuild (report docs/nights/2026-12-09-T1-freeze-hang.md there)
7. Landing: review fixes in (phones scroll, demo adds up, no outside scripts), preview :4193/landing-live/ - needs his iPhone swipe + ok on the privacy line, title, darker green - rec: go live (merge to main = Pages deploy; keep main's website/api) - branch: feat/landing-live-popover
8. Launch pack drafts, review :4193/launch-pack/. Recs: Show HN on the repo URL, first comment in his own words (HN bans generated text), r/macapps R1, launch Tue 12 Jan 2027 14:00 UTC. Blockers: item 5 shipped, item 3 decided, README "Nothing leaves your Mac" is wrong, landing still "coming soon". Keep the pack off public main (playbook + price idea) - branch: night/N6-launch-pack
9. Demo GIFs: Merlin records his own (12-10, "too automated"); renderer parked - branch: night/N3-demo-gifs
10. From night 10 Dec:
   a. Signup rate limit is on local main, live only after a Vercel API deploy - rec: deploy with item 3
   b. Browsers writing nonstop cost ~1 refresh/s: ignore -wal/-shm/-journal files in the watcher filter (scan logic) - rec: yes, small - branch: none yet
   c. Sizes just under a unit read "1000 KB" instead of "1 MB" (copy) - rec: fix - branch: none yet
11. Push the CI fix to main (project file + docs; all 3 GitHub checks passed on side branch ci/project-sync 12-23) - rec: yes - branch: main

## Done recently
See docs/journal.md. Last: AGENTS/STATE clean-up 12-22, sign-up B built 12-14, night 10 Dec landed (Mac PASS 622), alpha.28 live 11-30.

## Queue
Q1-Q18 and O1-O52 done or folded into alpha.25; O51 speed fix dropped (slower on scattered dirs). Open doubts: O27a watcher churn from browser WAL (item 10b); O30a quiesce-timeout error copy needs Merlin if it ever shows.

## Rundown
- Full review running, see ## Run. No Prunr jobs in the Mac queue.
- First: Merlin's look at the landing page (7) and his go for the CI fix push (11).
- Ready to pick: freeze fix (5), feedback token (3), launch pack (8), small fixes (10b, 10c).
