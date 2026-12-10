# B13 - Localization readiness (2026-12-10, night N10)

Verdict: not localizable today. Zero localization infrastructure: no `.xcstrings`/`.strings`/`.lproj`, no `knownRegions`, no `NSLocalizedString`/`String(localized:)` anywhere in `Prunr/`. Every string is an English literal, many assembled in model/service code (not views). Estimate for a German release: about 6-9 working days (strings 3-4, plurals/formatting 1-2, layout/QA 2-3), plus translation review. Copy/UI is Merlin's call (AGENTS.md "must ask"), so this is an audit only.

## 1. Hardcoded user-facing strings (about 330 literals, 25 files)

Rough count of sentence-like literals per file (regex `"Capitalized words..."`): `SettingsView.swift` 47, `MenuBarManager.swift` 48, `MenuBarView.swift` 29, `UnitRules+Developer.swift` 17, `UnitNamer.swift` 16, `ChangesHeaderView.swift` 15, `EpisodeBuilder.swift` 15, `ScanError.swift` 11, `ChangeFeedView.swift` 9, `FooterStatus.swift` 8, `FeedbackService.swift` 8, `UnitRules+Media.swift` 7. Plus 102 SwiftUI `Text("...")/Button("...")/Label/Toggle/Picker/.help(` literals (SwiftUI auto-localizes these once a catalog exists, so they are the cheap part) and 10 AppKit `NSAlert`/`NSMenuItem`/`title =` sites (not auto-localized):
- `Prunr/PrunrMenuBar.swift:50` NSAlert, `MenuBarManager.swift:1178` NSAlert, `:870` status item title, `SettingsWindowController.swift:41,44` window title.
- Strings built in non-view code, must become `String(localized:)`: `ScanError.swift:41` (errorDescription/recoverySuggestion), `FeedbackService.swift:46`, `MenuBarManager.swift:744-760` (`lastScanStatusText`, dead, see B10), `EpisodeBuilder.swift:124,642,697,702` (episode labels, "Watching since", "Nothing over 1 GB since"), `GrowthJournalDetail.swift:137`, `ChangesHeaderView.swift:112` ("This week up/down X"), `ScanFolderName.swift:25` ("the X folder").
- Rule-driven naming: `UnitNamer.swift` / `UnitRules+*.swift` carry display names and descriptions ("Docker images", cache names, etc.). Brand and tool names stay English; generic nouns ("Trash", "Downloads", "Library") need translation and each rule's `name` closure builds text procedurally. About 40 strings, but structurally the hardest because composition order is hardcoded.
- `OnboardingFlow.swift` copy (2 pages, plus views). `Info.plist` human-readable keys (`project.yml:37`, no `InfoPlist.strings`).
- Fix: add `Localizable.xcstrings`, `developmentLanguage: en`, `knownRegions: [en, de]` in `project.yml`; wrap non-view strings with `String(localized:)`. Effort L (mechanical but wide), risk low, UI/copy-visible so needs Merlin's go.

## 2. Concatenation and plurals

Word order and grammar differ in German; the following use manual `count == 1 ? ... : "...s"` or interpolation:
- `EpisodeBuilder.swift:124` `"in \(count) smaller \(count == 1 ? "change" : "changes")"`
- `CategoryGrowthListView.swift:671` `count == 1 ? "1 file" : "\(n) files"`
- `MenuBarView.swift:158` `"\(n) files scanned"`, `:1164` `"Return to this day's \(owner) changes"` (possessive form), `ScanFolderName.swift:25`
- `MainViewModel.swift:234,472-477` (day/hour/minute plurals, dead file, delete instead)
- `SettingsView.swift:212` and `MarketingScreenshotRenderer.swift:387` `"keeps \(days) days of changes"`
- `ChangesHeaderView.swift:112`, `GrowthJournalDetail.swift:137` ("Now X \u{00B7} moved Y")
- Fix: use String Catalog plural variations (`%lld file(s)`) and positional args (`%1$@`); effort M, risk low. German needs one/other, no extra forms, so this is easy once keys exist.

## 3. Number, byte, date formatting and locale pins

| Where | Issue | Fix | Effort |
|---|---|---|---|
| `Helpers/FormattedBytes.swift:4-20` | Hand-rolled SI formatter using `String(format: "%.1f")` which is locale-independent (always "." decimal) and fixed English "KB/MB/GB". German expects "1,2 GB". Also `GrowthCategory.swift:48-52` duplicates the logic. 22 call sites use `formattedBytes` or `ByteCountFormatter`. | One shared `ByteCountFormatter`/`Measurement.formatted(.byteCount(style: .file))` (base-10 like the current output) replaces both | S |
| `MenuBarView.swift:158`, `CategoryGrowthListView.swift:671` | `.formatted(.number.locale(Locale(identifier: "en_US")))` pins thousands separators to en_US on purpose | drop the pin, use current locale | S |
| `EpisodeBuilder.swift:828-833` | `DateFormatter` locale pinned `en_GB`, formats `"EEE d MMM"`, `"d MMM"` for day headers and watching-since (`:642,697,702`) | `setLocalizedDateFormatFromTemplate` or `Date.FormatStyle` with the user locale; tests (`EpisodeBuilderTests`) assert English strings, update them to inject locale | M |
| `SettingsView.swift:130` | `.medium/.short` with relative formatting: already locale-aware | OK | - |
| `MenuBarManager.swift:745` | `RelativeDateTimeFormatter`: locale-aware (in dead code) | OK | - |
| `ByteCountFormatter` in `DiskAccountingResult.swift:44-63`, `DiskSpaceService.swift:16` | locale-aware but base-10 "file" style mixed with `formattedBytes`; inconsistent units are a defect even in English | unify (see first row) | S |
| `Calendar.current` throughout `GrowthJournalService`, `FileDateHistory` | uses system locale first weekday: `weekStart` (:30) would shift to Monday vs Sunday in DE. Is the "This week" semantics intended to follow locale? | decide; tests inject calendar so cheap to cover | S |
| `PerfSignpost.swift`, `StressScanCommand`, `E2ETestCommand` | `String(format:)` for diagnostics/logs | keep English/fixed, internal only | - |

## 4. Layout and other risks
- German strings run 30-40% longer. The panel has fixed widths (`ChangesHeaderView.swift` `HeaderRowMetrics`, `FooterStatus`, `ChangeRow.FittingTitle` already truncates). Settings tabs and the toolbar items (`SettingsWindowController` NSToolbar) need a pseudo-localization pass (`-NSDoubleLocalizedStrings YES`, or a "xx" test locale) to find clipping. Effort M.
- Right-to-left is out of scope; menu bar title "Prunr" stays.
- Sparkle update UI localizes itself; website, `docs/appcast.xml` release notes, and brew cask are English-only and out of scope for the app string work (website is Vite, separate effort).
- Tests that assert English text (`EpisodeBuilderTests`, `FooterStatusTests`, `OwnerFeedTests`, `GrowthJournalDetailTests`) lock current wording; they should run under a forced `en` locale so adding German does not break them.

## 5. Suggested plan
1. Unify byte/number formatting and drop the en_US/en_GB pins (S, invisible in English, can land early).
2. Add the string catalog and migrate view literals (SwiftUI picks them up, extract with Xcode "Export Localizations").
3. Convert service/model strings and plurals, inject locale in tests.
4. Pseudo-locale layout pass, German translation, review by a native speaker (Merlin).
Delete dead code first (B10: `MainViewModel`, `lastScanStatusText`) to avoid translating unused strings (about 15 of the literals).
