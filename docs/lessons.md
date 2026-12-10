# Lessons

## Never hand non-Sendable values across an async DB boundary (2026-06-02)

**Symptom:** Code built locally (Xcode 26.4) but the GitHub runner of the time (`macos-15`, Xcode 16.4) failed with cascade errors like `value of tuple type '()' has no member 'count'`. CI was red on every run from May 26 because releases were cut locally.

**Root cause:** Returning a non-`Sendable` type (GRDB `[Row]`) out of an `async` `dbPool.read { ... }` closure. Xcode 26.4 tolerates it; 16.4 rejects the overload and infers the closure result as `()`.

**Rule:** Map to a `Sendable` tuple/struct inside the closure: `...read { db in try Row.fetchAll(...).map { (a: $0["a"] ?? "", b: $0["b"] ?? 0) } }`.

**Caveat:** A clean local build does not prove CI passes; build what ships on the runner that ships it. Current state: `build-and-test` and `release.yml` run on `macos-26` (Xcode 26, needed for `NSGlassEffectView`); only the lint and repo-check jobs stay on `macos-15`. The old 16.4 gap no longer applies to the app build, but the Sendable rule stands.

## CI build/test must not require signing (2026-06-02)

A plain build/test needs no signed binary; automatic signing fails on a runner with no certs. The Makefile takes `XCODE_EXTRA_FLAGS` and CI sets `CODE_SIGNING_ALLOWED=NO`. Only the release workflow imports signing certs.

## Remote-tester diagnostics must be self-serve (2026-06-03)

**Correction:** CPU instrumentation shipped as os_signpost + `Logger` on `com.prunr.perf`, read via `log show`. Rejected: there is no way to pull logs off an alpha tester's machine without walking them through Terminal.

**Rule:** For non-technical testers, telemetry must reach you without touching their machine. Fits a handful of testers: an in-app button that writes a snapshot file and reveals it in Finder so they can send it. See `DiagnosticsReporter` (PerfSignpost.swift), Settings > Troubleshooting > "Generate Diagnostics Report", file at `~/Library/Logs/Prunr/diagnostics.log`. Dense and structured (meant to be pasted into Claude): 30-minute window lines plus a manual full snapshot; CPU sampled via mach `thread_basic_info` every 20 s.

## Hidden SwiftUI views are live views (2026-08-22)

**Symptom:** Hovering empty space highlighted an unrelated category, and the app did unnecessary UI work while the panel was open.

**Root cause:** A zero-sized transparent background used to pre-warm drilldown branches permanently instantiated a second list tree whose `onHover` handlers shared state with the visible list. Hiding it did not remove its tracking areas or rendering work.

**Rule:** No invisible duplicate SwiftUI trees for pre-warming. Warmup must be one-shot and removed before interaction; treat transparent or zero-sized views as live until proven otherwise.

## Confirm which control a request names (2026-08-22)

"Back button" meant the drilldown navigation control, not the visually identical onboarding chevron. When a request names a navigation context, locate and confirm that interaction path before editing; do not infer the target from shared iconography.

A `contentShape` larger than a view's layout bounds does not create a bigger hit target when an ancestor constrains hit testing. Use a real frame for the required size and compensate surrounding layout when the visuals must stay fixed.

## GRDB's default foreign key check scans the whole DB (2026-11-03)

v26 and v27 only create empty tables, yet on a real 4.4M-path DB each took 7-9 s at first launch: GRDB's default `foreignKeyChecks: .deferred` runs `PRAGMA foreign_key_check` over the entire database after every migration.

**Rule:** Register migrations that do not touch existing rows (CREATE TABLE, CREATE INDEX, new empty tables) with `foreignKeyChecks: .immediate`. Measure new migrations on a real-sized DB copy (`ReplayHarnessTests` real-DB test).