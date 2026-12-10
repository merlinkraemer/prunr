# Release workflow hardening proposal (B23)

Status: proposal only. Nothing under `.github/` was changed; `.github/workflows/` is in the scope fence and needs Merlin's go. Read 2026-12-10 from `ci.yml`, `pages.yml`, `release.yml`.

## Problem

GitHub expands `${{ ... }}` expressions into the script text before the shell runs. If the value contains shell metacharacters, it becomes code (script injection). Passing the value through an environment variable keeps it as data. Safer pattern: `env: X: ${{ inputs.x }}` and then `"$X"` in the script.

Risk is low in practice: `release.yml` is `workflow_dispatch` only, which needs write access to the repo, and the job has `contents: write` plus signing and notary secrets in later steps. But a typo or a pasted value such as `0.1.5"; curl ...` in the `version` input would execute with those privileges, and `version` is never validated (only `build` is). The security review of 2026-11-23 listed this as low/info.

## Inventory of interpolations into `run:` shells

| File:line | Expression | In shell? | Verdict |
|-----------|------------|-----------|---------|
| release.yml:60 | `${{ inputs.build }}` in `[[ ... =~ ... ]]` | yes | unsafe, free-text input |
| release.yml:65 | `${{ inputs.build }}` in `-le` test | yes | unsafe |
| release.yml:66 | `${{ inputs.build }}` in `echo` | yes | unsafe |
| release.yml:69 | `${{ inputs.version }}` in `git ls-remote` | yes | unsafe, version unvalidated |
| release.yml:70 | `${{ inputs.version }}` in `echo` | yes | unsafe |
| release.yml:139 | `${{ inputs.version }}` and `${{ inputs.build }}` in `bash scripts/release.sh` | yes, in the step that holds secrets | unsafe, highest impact |
| ci.yml:13 | `${{ github.workflow }}`, `${{ github.ref }}` | no, concurrency group | fine |
| pages.yml:29 | `${{ steps.deployment.outputs.page_url }}` | no, environment url | fine |
| release.yml:79-139 | `${{ secrets.* }}`, `${{ runner.temp }}`, `${{ github.token }}` | under `env:` | already the recommended pattern |

No `github.event.*`, branch name, PR title or other attacker-controlled `github.*` context is interpolated into a `run:` anywhere. `ci.yml` also runs on `pull_request`; it uses no PR-controlled strings in shells.

Related, lower priority (not interpolation):
- All actions are pinned to tags (`actions/checkout@v4`, `configure-pages@v5`, `upload-pages-artifact@v3`, `deploy-pages@v4`), not commit SHAs. A SHA pin is the stricter option for the release job.
- `scripts/release.sh` quotes `$VERSION` in most places but also uses it in `sed -e "s/{{VERSION}}/$VERSION/g"`, so a `/` in the version would break or alter the sed expression. Validating the input (below) covers this too.

## Proposed changes (release.yml)

### 1. Validate inputs through env vars

```diff
       - name: Validate inputs
+        env:
+          INPUT_VERSION: ${{ inputs.version }}
+          INPUT_BUILD: ${{ inputs.build }}
         run: |
           set -euo pipefail
-          if [[ ! "${{ inputs.build }}" =~ ^[0-9]+$ ]]; then
+          if [[ ! "$INPUT_VERSION" =~ ^[0-9]+\.[0-9]+\.[0-9]+(-[A-Za-z0-9.]+)?$ ]]; then
+            echo "version must look like 0.1.5 or 0.1.5-alpha.6" >&2
+            exit 1
+          fi
+          if [[ ! "$INPUT_BUILD" =~ ^[0-9]+$ ]]; then
             echo "build must be a positive integer" >&2
             exit 1
           fi
           current_build="$(perl -ne 'print $1 if /CURRENT_PROJECT_VERSION: "(\d+)"/' project.yml)"
-          if [[ -n "$current_build" && "${{ inputs.build }}" -le "$current_build" ]]; then
-            echo "build ${{ inputs.build }} must be greater than current build $current_build" >&2
+          if [[ -n "$current_build" && "$INPUT_BUILD" -le "$current_build" ]]; then
+            echo "build $INPUT_BUILD must be greater than current build $current_build" >&2
             exit 1
           fi
-          if git ls-remote --exit-code origin "refs/tags/v${{ inputs.version }}" >/dev/null 2>&1; then
-            echo "tag v${{ inputs.version }} already exists on origin" >&2
+          if git ls-remote --exit-code origin "refs/tags/v$INPUT_VERSION" >/dev/null 2>&1; then
+            echo "tag v$INPUT_VERSION already exists on origin" >&2
             exit 1
           fi
```

The regex check runs before any other use of the value, so the later steps only ever see a vetted string. Because the value is read from the environment, the validation step itself cannot be injected, even if the regex were wrong. Existing versions follow `0.1.5-alpha.N`, which this pattern accepts.

### 2. Pass values to `release.sh` through env

```diff
       - name: Run release
         env:
+          RELEASE_VERSION: ${{ inputs.version }}
+          RELEASE_BUILD: ${{ inputs.build }}
           NOTARY_KEY: ${{ runner.temp }}/notary-key.p8
           ...
         run: |
           set -euo pipefail
           git config user.name "github-actions[bot]"
           git config user.email "github-actions[bot]@users.noreply.github.com"
-          bash scripts/release.sh "${{ inputs.version }}" "${{ inputs.build }}"
+          bash scripts/release.sh "$RELEASE_VERSION" "$RELEASE_BUILD"
```

### 3. Optional extras

- Add a job-level `env:` block with `INPUT_VERSION` and `INPUT_BUILD` once and reference `$INPUT_*` in both steps, instead of repeating step-level env.
- Pin the four action references to full commit SHAs (keep the tag as a comment) with Dependabot for `github-actions` to bump them.
- Optionally restrict the release job to the default branch: `if: github.ref == 'refs/heads/main'` on the job, so a run from another ref cannot sign with the secrets.
- Optional: `permissions: contents: write` is workflow-wide; it is needed for the commit, tag and release, so leave as is.

## Risk and testing

- Behaviour is identical for valid inputs. For an invalid version the job now fails in "Validate inputs" with a clear message, before the certificate import.
- Test without releasing: run a throwaway copy of the "Validate inputs" step on a branch with `workflow_dispatch` and inputs `0.1.5-alpha.99` / `999` (passes), `0.1.5"; echo pwned` (rejected, nothing executed), and a build equal to the current one (rejected). Do not dispatch the full Release workflow to test.
- Landing needs Merlin's go because `.github/workflows/` is fenced and a release is an outward action. Suggest folding it into the small security branch already proposed in STATE.md waiting item 3 (a, c, secret scanning).
