# B9 - Xcode 16.4 runner compatibility (2026-12-10, night N10)

Question: could the app still build and test on `macos-15` (Xcode 16.4, Swift 6.1, macOS 15.5 SDK)? Read-only: `project.yml`, `.github/workflows/*`, Swift sources, `LocalPackages/GRDB.swift`.

## Verdict
No, and it is deliberate. One hard blocker (Liquid Glass SDK symbol), everything else is compatible. CI `build-and-test` and `release.yml` already run on `macos-26` for exactly this reason (`ci.yml:49-51`, `release.yml:33-35`); only `repo-checks` and `lint` stay on `macos-15` and do not compile the app.

## 1. Blocker: macOS 26 SDK symbol
- `Prunr/Services/MenuBarManager.swift:26-27` `NSGlassEffectView(frame:)`, `.cornerRadius`, `.contentView`, and `:92` `glassContainer as? NSGlassEffectView`.
- `#available(macOS 26.0, *)` is a runtime check only. The 15.5 SDK has no `NSGlassEffectView`, so the compiler errors on the symbol itself. This is the single 26-only API found (grep for `NSGlass|glassEffect|GlassEffect|.buttonStyle(.glass|ToolbarSpacer|backgroundExtension|scrollEdgeEffect|safeAreaBar` across `Prunr/` and `PrunrTests/`).
- Fix if 16.4 builds are ever wanted again: wrap the 26 branch in `#if compiler(>=6.2)` (Xcode 26 ships Swift 6.2; a compile-time guard that matches the SDK), keep the `NSVisualEffectView` fallback otherwise. Effort S, risk low (visual path unchanged on 26). Not needed while CI is on `macos-26`. Note `#if canImport` cannot gate an AppKit class, so the compiler check is the practical gate.

## 2. Language and toolchain
- App and tests: `SWIFT_VERSION: "5.0"` (`project.yml`), so Swift 6 language mode features are off on both toolchains. Used features are all Swift 5.10 or older: `nonisolated(unsafe)` (5.10), `if`-expression (`ScanService.swift:329`, 5.9), `@Observable` (5.9, macOS 14). No Swift 6.2-only features found (`@concurrent`, `nonisolated(nonsending)`, `InlineArray`, `isolated deinit`, default-isolation setting, Swift Testing macros).
- GRDB: `LocalPackages/GRDB.swift/Package.swift:1` `swift-tools-version:6.1` (works on 16.4, exactly the floor), with one `#if compiler(>=6.2)` guard (`GRDB/Utils/Utils.swift:26`). Updating the vendored GRDB to a release that bumps tools-version to 6.2 would break 16.4 silently: pin or check on update.
- Sparkle `from: "2.7.1"` (SPM, `project.yml:15-17`): resolves to latest 2.x; its newer releases may require newer Xcode. Pin an upper bound if 16.4 matters.
- `xcodeVersion: "15.0"` in `project.yml`: only affects generated project format; `repo-checks` regenerates and diffs `Prunr.xcodeproj/project.pbxproj`, which depends on the XcodeGen version from `brew install xcodegen` (unpinned) so the diff can flake on a new XcodeGen release (S: pin version).
- Lint job: `brew install swiftlint` is unpinned; newer SwiftLint may require newer Swift than the `macos-15` image provides, and rule changes can flip `--strict`. Pin the version (S).

## 3. SDK/deployment APIs
- Deployment target 14.0 (`project.yml:5`, `LSMinimumSystemVersion` :36). Searched for macOS 15-only SwiftUI/AppKit APIs (`onGeometryChange`, `onScrollGeometryChange`, `pointerStyle`, `presentationSizing`, `Tab(`, `@Previewable`, `MeshGradient`, `windowResizeBehavior`): none. Used newer-than-13 APIs are macOS 14 (`scrollIndicators`, `scrollTargetLayout`, `@Observable`), covered by the target. `SMAppService`, `OSAllocatedUnfairLock`, `Task.sleep(for:)` are macOS 13.
- `MainActor.assumeIsolated` (FSEventsWatcher, AppCatalog, SettingsWindowController) needs the Swift 5.9 runtime / macOS 14: fine at the 14.0 target.

## 4. Concurrency checks that differ on 16.4 (see B8)
- The documented `[Row]`-from-async-read failure is fixed by mapping inside closures. Spot-check found no regressions. A grep guard in `repo-checks` would catch it without needing a 16.4 compile.

## 5. If Merlin wants a 16.4 compile in CI
1. `#if compiler(>=6.2)` gate on the glass branch (S).
2. Add a compile-only job on `macos-15` (`xcodebuild build`, no tests, `CODE_SIGNING_ALLOWED=NO`) after the gate (S). Test run stays on 26.
3. Pin XcodeGen, SwiftLint, GRDB and Sparkle versions (S).
Value: low unless the minimum OS or runner image policy changes; macos-15 runners may be retired. Recommend doing nothing now beyond the pins in item 3.
