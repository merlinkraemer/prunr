# Security cleanup, 2026-12-08

Follows the 2026-11-23 security review (docs/STATE.md, Waiting on Merlin item 3). Built on `night/N4-security`, merged into `fix/website-api` 2026-12-24, nothing pushed or deployed.

## What changed

- `website/api/feedback.js`: the hardcoded default feedback token is gone. The endpoint reads `FEEDBACK_SHARED_TOKEN` and, when it is unset or empty, logs `Feedback endpoint is missing FEEDBACK_SHARED_TOKEN` and answers 503 (fail closed, including for the old default value). A wrong or missing token still answers 401.
- `website/api/secure-compare.js` (new): `safeEqual` hashes both values with SHA-256 and compares with `crypto.timingSafeEqual`, so length differences do not leak and nothing throws.
- Used for every token compare in `website/api/`: the feedback token, the agent bearer token (`agent-feedback-auth.js`) and the download-stats bearer tokens (`download-stats.js`).
- Tests (`feedback.test.js`): wrong token, missing token, token with extra suffix, env unset (old default rejected, log message checked), right token (existing test).
- Home paths: `MainViewModel.generateTestData` (DEBUG only) now uses `NSHomeDirectory()`; `docs/cpu-leak-analysis-2026-06-15.md` uses `~` and no username. `docs/real-data-harness.md` held no real username (only `~` paths and the neutral `/Users/tester`), so it is unchanged.
- Tailnet hostname (`*.ts.net`): the one remaining occurrence in `docs/journal.md` is replaced with a placeholder. Git history is not rewritten, so old commits keep it.
- `.wrangler/cache/wrangler-account.json` (Cloudflare account id and account email name, not a secret) is untracked and `.wrangler/` is gitignored; it stays in history.

## Important: the app ships the token

`Prunr/Services/FeedbackService.swift:90` has `static let sharedToken = "prunr-alpha-feedback-v1"`. It is in every released binary, and the value is already public in this repo and its history. App behaviour was not changed. Consequences:

- The token is only a deterrent, never a secret. Removing the server default does not make it secret.
- If `FEEDBACK_SHARED_TOKEN` is set to anything other than `prunr-alpha-feedback-v1`, every installed alpha (up to alpha.28) gets 401 and in-app feedback stops working until a new build ships with the new value.
- So: keep the value and do not rotate it. A new token in the next app would be just as public and would cut off every older install. Real abuse protection is the rate limit per install and per IP.

## Before deploying (Merlin)

**Set `FEEDBACK_SHARED_TOKEN` to the value the current app ships before deploying, and do not rotate it.** The value is `sharedToken` in `Prunr/Services/FeedbackService.swift`. Without the variable all feedback fails with 503, with any other value every installed app gets 401.

1. In Vercel, project settings, Environment Variables: set `FEEDBACK_SHARED_TOKEN` for Production (and Preview if previews should accept feedback). If it is already set, check that it is exactly the app's value.
2. Deploy, then probe with a wrong token: `curl -X POST <site>/api/feedback -H 'Content-Type: application/json' -d '{"token":"bad"}'` must answer 401. A 503 means the variable is missing for that environment. A 401 does not prove the value is right: send one real feedback from the installed app, it must be accepted.
3. `FEEDBACK_AGENT_TOKEN` and `DOWNLOAD_STATS_TOKEN` are unchanged (already required, already fail closed).

## GitHub secret scanning and push protection (you must do this)

Repo on GitHub, Settings, Advanced Security (Settings, Code security and analysis on older layouts):

1. Secret scanning: Enable.
2. Push protection: Enable.
3. Optional: Dependabot alerts.

For public repos these are free. The review found no secrets in the repo or history.

## Proposal only: release.yml input interpolation

`.github/workflows/release.yml` expands `${{ inputs.version }}` and `${{ inputs.build }}` directly inside `run:` scripts (lines around 60-70 and 139). Only repo writers can dispatch the workflow, so risk is low, but a crafted version string such as one containing a quote and shell syntax would execute on the runner that holds signing and notarization secrets. Even the regex check on `build` (line 60) interpolates the input into the script before it validates, so both inputs are injectable.

Proposed fix (not applied, workflows are out of scope for this branch):

- Pass inputs through `env:` (`VERSION: ${{ inputs.version }}`, `BUILD: ${{ inputs.build }}`) and use `"$VERSION"` and `"$BUILD"` in scripts.
- Validate early: `[[ "$VERSION" =~ ^[0-9]+\.[0-9]+\.[0-9]+(-alpha\.[0-9]+)?$ ]]`.
