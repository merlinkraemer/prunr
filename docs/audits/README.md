# Audits (night N10, 2026-12-10)

Report-only, static analysis from the code (no build, no Mac run). Confidence flagged per finding.

| Report | Topic |
|---|---|
| [B10-dead-code.md](B10-dead-code.md) | Unused files, types, members, leftover debug |
| [B8-swift6-concurrency.md](B8-swift6-concurrency.md) | Swift 6 strict-concurrency readiness, 16.4 vs 26 |
| [B11-test-coverage-gaps.md](B11-test-coverage-gaps.md) | By-reference coverage map and riskiest gaps |
| [B13-localization-readiness.md](B13-localization-readiness.md) | German localization effort and blockers |
| [B9-xcode-16.4-compat.md](B9-xcode-16.4-compat.md) | Can the app build on the Xcode 16.4 runner |

## Top 5 findings

1. About 700-900 lines are dead outside tests: `PathManager.swift`, `CategoryDetectionService.swift`, `DeltaService.swift`, and `MainViewModel.swift` (516 lines, referenced only by 3 smoke tests), plus about 40 unreferenced members in `SettingsStore`, `DatabaseManager`, `BaselineService`, `MenuBarManager` (B10). Safe, mostly S effort.
2. Swift 6 blocker cluster is one class: `DatabaseManager` is a non-Sendable singleton with mutable `dbPool` read from many actors (`DatabaseManager.swift:5-12`, 35 `.shared` uses). Fix it once and most Swift 6 errors go (B8). No current `[Row]`-from-async-read offenders were found.
3. Migrations are the biggest test risk: v1-v15 data-rewriting migrations, v16-v20, v28, v30 have no tests, and the only full-chain real-DB test skips unless a local DB exists (`ReplayHarnessTests.swift:1011`). Add a seeded, checked-in fixture DB (B11).
4. Localization is from zero: no catalog, about 330 literals, hand-rolled plurals and byte formatting, locale pinned to en_US/en_GB (`FormattedBytes.swift`, `EpisodeBuilder.swift:828`). German is about 6-9 days; step 1 (unify formatting, drop pins) is small and safe (B13).
5. The only thing stopping a Xcode 16.4 compile is `NSGlassEffectView` at `MenuBarManager.swift:26,92`; a `#if compiler(>=6.2)` gate fixes it. Unpinned XcodeGen, SwiftLint, Sparkle, and vendored GRDB (tools 6.1) are the quiet CI flake risks (B9).
