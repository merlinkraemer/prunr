# Competitor scan - 2026-12

Scope: Mac disk-space tools, focused on anything that answers "what grew". Prunr's angle: a menu bar app that tells you what grew since last week as a sentence ("14 GB appeared: 9 in Xcode caches..."). Researched 2026-12-09 via web search and page fetches; most facts come from vendor or store pages, so prices can be regional or stale. Items marked (unverified) came from search snippets only.

## Summary table

| App | Price / model | Distribution | Tracks change over time? | Last update seen |
|-----|---------------|--------------|--------------------------|------------------|
| DaisyDisk | $9.99 lifetime (direct); MAS price differs by region (AU $14.99, unverified) | Own store (FastSpring) + Mac App Store | No, snapshot only | 4.34.2, 2026-07-10 |
| GrandPerspective | Free (GPL) direct; $2.99 on MAS | SourceForge/site + MAS | No | 3.8.x, 2026-09 (sources disagree) |
| OmniDiskSweeper | Free | Omni Group site (MAS per third parties) | No | 1.16, 2025-09-12 |
| CleanMyMac | Subscription from about $39.95/yr, or one-time about $119.95 (current major version only) | MacPaw Store, MAS, Setapp | No (cleanup focus) | unknown |
| DiskFox | EUR 9.99 one-time on its site (third parties list $10.99), Family EUR 16.99 for 5 Macs, 14-day trial | Direct only (diskfox.app), notarised, explicitly not on the MAS | Yes, closest to Prunr | 1.4.13 (date unknown) |
| Diskdiary | Free; one-time Pro for longer comparisons (price unknown) | Mac App Store | Yes, folder-level snapshot diff | unknown |
| DiskPulse | $4.99 | Mac App Store | Yes, per-folder growth rate, 7-day chart | 1.2, "Nov" (year not shown) |
| disc/nsider | unknown | unknown | Keeps last 10 scans for comparison (unverified) | unknown |
| DeltaFree | Free | Eclectic Light Co. | Free-space trend only, no per-folder cause | 1.1 (2026-09), update 2026-10 |

## Per app

### DaisyDisk
- Price/model: $9.99 lifetime license, one-time, up to 5 personal Macs, 30-day refund, minor updates included. [Pricing page](https://daisydiskapp.com/support/pricing)
- Distribution: own store via FastSpring and the Mac App Store. The App Store edition drops features such as scanning as administrator and showing hidden space because of sandboxing; a standalone (Developer ID) edition keeps them. A search summary also said the standalone build is free to download; I could not confirm that on the vendor pages (unverified). [Editions guide](https://www.daisydiskapp.com/guide/3/en/Editions), [App Store listing](https://apps.apple.com/au/app/daisydisk/id411643860?mt=12)
- What it does: sunburst map of one scan, collect and delete. No history.
- Vs Prunr: the "go look and clean" tool you open when the disk is already full. Prunr is the passive "what changed" feed. Complementary, not a direct rival.
- Last update: 4.34.2, 2026-07-10 (pricing page).

### GrandPerspective
- Price/model: free and open source (GPL); $2.99 on the Mac App Store (US). Developer Erwin Bonsma. [App Store](https://apps.apple.com/us/app/id1111570163), [Wikipedia](https://en.wikipedia.org/wiki/GrandPerspective), [SourceForge](https://grandperspectiv.sourceforge.net/)
- What it does: treemap of one scan with filters. No history.
- Last update: FossHub lists 3.8.1 (2026-09-13); SourceForge named 3.8.0 and the App Store showed 3.7.2, so the store lags. [FossHub](https://www.fosshub.com/GrandPerspective.html)
- Vs Prunr: a free treemap sets the floor for "show me where space is". Prunr should not compete on visualisation.

### OmniDiskSweeper
- Price/model: free since 2009. Latest 1.16, 2025-09-12 per Wikipedia. [Wikipedia](https://en.wikipedia.org/wiki/OmniDiskSweeper), [Omni Group](https://www.omnigroup.com/more)
- What it does: sorted list of biggest files and folders, delete. No visual, no history.
- Vs Prunr: the "boring list" baseline, updated about yearly.

### CleanMyMac
- Price/model: subscription from about $39.95/yr for one Mac; one-time about $119.95 covering the current major version only (upgrades cost extra). Prices differ across MacPaw Store, App Store and Setapp. [GetApp](https://www.getapp.com/operations-management-software/a/cleanmymac-x/), [Macworld](https://www.macworld.com/article/352922/cleanmymac-x-review-macos.html), [MacPaw purchase options](https://macpaw.com/support/cleanmymac/knowledgebase/purchase-options), [MacRumors 2024](https://www.macrumors.com/2024/10/16/macpaw-releases-redesigned-cleanmymac/). MacPaw's own page lists no amounts; the figures are from third-party reviews and listings (one low-authority site said $89.95), so confirm before quoting.
- What it does: all-in-one cleaner (junk, malware scan, uninstaller, performance tools). Not a change tracker.
- Vs Prunr: much bigger category and marketing budget, but trust-sensitive users dislike its upsell style. Prunr's counter-position: small, read-only, explains rather than cleans.

### DiskFox (closest competitor)
- Price/model: EUR 9.99 one-time on the vendor site (a Family licence at EUR 16.99 covers 5 Macs); third-party listings show $10.99 / GBP 8.99 for up to 2 Macs. 14-day trial without card, 14-day refund, v1 updates included. Product Hunt showed $9.99 lifetime with $6.99 launch pricing. A review pass of the vendor site found version 1.4.13. [Toolradar](https://toolradar.com/tools/diskfox.md), [Product Hunt](https://www.producthunt.com/products/diskfox), [AlternativeTo](https://alternativeto.net/software/diskfox/about/)
- Distribution: direct from diskfox.app, signed and notarised. Per the vendor site it is deliberately not on the Mac App Store (sandbox would block folder measurement and the admin helper).
- What it does: scan history with a "What Changed" view listing dated changes with likely causes ("likely" when macOS cannot confirm), Storage Trends graph, folder breakdown of what grew, map coloured by this week's growth, System Data breakdown (60+ storage locations), a Watch feature that warns when storage regrows, duplicates, uninstaller, review-first cleanup, external drives. macOS 14+.
- Vs Prunr: it already owns "what changed" and bundles a cleaner and uninstaller on top, at a one-time price close to Prunr's idea (EUR 5.99). Independent signal is thin (no reviews or press found, mostly its own posts and listing sites).
- Last update: 1.4.13 on the vendor site; no date found.

### Other change-tracking apps
- Diskdiary: compares two scans of the same folders, Changes view after two daily snapshots, charts used space over time. Compare-with-yesterday is free, longer comparisons need a one-time Pro. Free on the Mac App Store. Source is a post by the developer in a [TidBITS thread](https://talk.tidbits.com/t/any-app-method-to-quickly-tell-what-changed-in-storage/22742).
- DiskPulse: menu bar app, $4.99 on the Mac App Store, per-folder scan schedules (30s to 30min), 7-day trend chart, large new file alerts, moves vs new data detection, daily growth summary, macOS 14+. Version 1.2. [App Store](https://apps.apple.com/app/diskpulse/id6761638331). Closest in form factor and price.
- disc/nsider: keeps the last 10 scans to compare without rescanning (unverified, search snippet only).
- DeltaFree: free tool from Eclectic Light Co. that measures the free-space consumption rate and forecasts fill time, aimed at backup sizing. No per-folder cause. [Oct 2026](https://eclecticlight.co/2026/10/26/how-free-space-has-been-changing-with-an-update-to-deltafree/), [Sep 2026](https://eclecticlight.co/2026/09/01/deltafree-version-1-1-greatly-improves-its-charting/)
- Static analyzers without history (Disk Graph, Disk Space Analyzer: Inspector, DiskMap, DiskLens and similar) fill the Mac App Store; not tracked here.
- Folk workarounds in the TidBITS thread: Finder search sorted by size/date, `tmutil` snapshots, iStat Menus graphs.

## Positioning takeaways

1. "What changed" is no longer empty space. DiskFox (direct, about EUR 10), Diskdiary (MAS, free+Pro) and DiskPulse (MAS, $4.99) all ship some form of it. Prunr cannot claim "first"; it has to claim "clearest".
2. The differentiator is the sentence and the attribution: plain-language episodes ("9 GB in Xcode caches") rather than a diff table, chart or map. DiskFox's "likely cause" is the nearest match, so wording quality and accuracy are the moat to protect.
3. Form factor: passive, always-on menu bar, whole disk, weekly framing. DiskFox and Diskdiary are mainly scan-and-review apps (DiskFox also has a Watch alert; its depth is unverified); DiskPulse is menu bar but tracks chosen folders on a 30s-30min poll. "Zero setup, whole disk" is a real gap, at the cost of needing Full Disk Access.
4. Price anchors cluster at $5-$11 one-time (DiskPulse $4.99, DaisyDisk $9.99, DiskFox EUR 9.99 / $10.99, GrandPerspective free or $2.99). EUR 5.99 sits low-middle, below DiskFox. Subscription (CleanMyMac) is the outlier and trust-negative in this category. See the pricing doc.
5. Avoid the cleaner feature race. DiskFox and CleanMyMac bundle cleanup, duplicates and uninstallers; free tools cover manual inspection. Keep the story: read-only, explains what grew, tells you where to look, with drill-down and open-in-Finder as the action.
