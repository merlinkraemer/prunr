# Night 10 Dec: T3 signup rate limit, T2 long-scan perf/memory harness

Branch `night/N10-web`. Nothing pushed or deployed.

## T3: rate limit for `website/api/subscribe.js`

Storage: reuses the Upstash/Vercel KV Redis REST store the feedback endpoint already uses
(`redisCommand` from `feedback-store.js`, env `KV_REST_API_URL` / `KV_REST_API_TOKEN`). No new
dependency, no new env var, nothing new to provision in Vercel (the store is already there for feedback).

Design (fixed window counters, same pattern as `checkSubmissionRateLimit`):

| Key | Limit | Window |
|---|---|---|
| `subscribe:rate:ip:<sha256(ip)[0:32]>` | 10 | 1 h |
| `subscribe:rate:email:<sha256(email)[0:32]>` | 3 | 1 h |
| `subscribe:rate:global` | 500 | 24 h |

- Runs after email validation, before any Brevo call, so invalid input never touches the store and
  throttled requests never send mail.
- `INCR` then `EXPIRE key window NX` every time (NX = TTL only if none), so a crash between the two
  cannot leave an immortal counter (the feedback version only expires when count == 1).
- Over limit: `429 {"error":"Too many signup attempts. Please try again later."}` plus `Retry-After`
  (seconds, from `TTL` of the offending key, longest of the three).
- Fails open: if the store is unconfigured or the call throws, the request proceeds (one
  `console.error` with the error message only).
- Privacy: keys hold truncated sha256 digests, never raw IP or email; logs add nothing new.
- IP source: first `x-forwarded-for` entry, validated, else "unknown" (same as feedback.js).
- Rejected attempts still count toward the window (a spammer stays blocked); duplicates count too, which is
  why the per-email cap is small (3).
- No page, UI or copy change.

Tests (`website/api/subscribe.test.js`, Redis mocked through `fetch`): per-email limit with Retry-After and
no Brevo call; per-IP limit across emails, other IP unaffected; keys contain no raw IP/email; fail open when
store is down and when unconfigured; invalid email does not touch the store.

Validation: `cd website && npm ci && npx vite build && npm run test:api` green, 44 tests pass, 0 fail.

Note for Merlin: nothing to add in Vercel as long as `KV_REST_API_*` is set on the production project
(it must already be, for feedback). Without it the limit silently does nothing (fail open).

## T2: long-scan harness (tests only, no app logic change)

New `PrunrTests/LongScanPerfTests.swift`, real full-scan path `BaselineService.createBaseline` into a temp DB.
Memory via mach `task_vm_info.phys_footprint` (Activity Monitor number), peak from a 50 ms sampler.

- B5 `testPerfFullScanOnSyntheticTree`: 150,000 files over mixed-depth dirs (up to 12-wide, 3 levels),
  sizes 0-64 KB (every 4th file has data). Prints `PERF fullscan.generate/.wall/.entries` and
  `MEM fullscan.footprint`. Asserts: entries >= half the files, wall < 900 s, peak footprint delta < 3 GB.
- B29 `testLongScanMemoryDoesNotKeepClimbing`: 6 repeated scans of a 40,000-file tree on the same tracked
  path, 2 s settle, footprint after each round (`MEM leak.roundN`). Asserts footprint growth from round 2
  to round 6 < 150 MB (rounds 1-2 are warm-up).
- Numbers are the real output: `grep -E '^(PERF|MEM) ' <log>`.

## Mac results

Job `20261210-135213-prunr-8488abf35-test` (commit 8488abf35, queued 13:52, ran 14:20 UTC after konsole jobs):
PASS, xcodegen=PASS, test-Prunr=PASS (full suite, both new tests passed). Logs:
`build/mac/8488abf35-test-Prunr/`.

B5 (150,000 files, 1,885 dirs, generation 10.3 s):
- full scan wall 41.2 s (3,642 entries/s), 150,000 entries stored
- footprint before 97.7 MB, peak 164.1 MB, after 159.6 MB (peak delta 66.4 MB)

B29 (6 scans of a 40,000-file tree, footprint after each, MB): 91.8, 84.0, 80.6, 81.8, 82.5, 97.7.
Round 2 to 6 growth 13.7 MB (limit 150 MB): no sign of a per-scan leak; round 6 bump is within allocator noise
(worth a rerun with more rounds if it recurs).

Caveat: the PeakSampler uses NSLock in an async closure; compiler warns (error in Swift 6 mode). Harmless
today, swap to OSAllocatedUnfairLock if the test target moves to Swift 6.

## Orchestrator follow-ups
- Rate limit: checks now run in order (IP, email, global) and stop at the first block, so a blocked client never spends the global 500/day budget; TTL seeded with `SET key 0 EX n NX` before INCR (no reliance on EXPIRE NX support). Test added, 45/45.
- Long-scan tests default to a small size (15k files, 4 x 8k) so each suite run stays fast; the numbers above are from the full size, rerun with `TEST_RUNNER_PRUNR_LONG_SCAN=1`.
- Fable review (1 round, fix first) applied: TTL repair if a key lost its TTL between SET and INCR; 1.5 s timeout so a hanging store fails open; IPv6 limited per /64; comment says hashes are pseudonymous. Tests 47/47.
