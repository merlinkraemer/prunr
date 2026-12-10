# Mac App Store vs website DMG - 2026-12

Question: should Prunr ship via the Mac App Store, or stay on a notarised website DMG (current: alpha.28 via website DMG, Sparkle and a Homebrew cask)? Researched 2026-12-09; sources are Apple docs and forums plus developer write-ups. Where I could not confirm something it is flagged.

## Recommendation

Stay on Developer ID (notarised DMG + Sparkle + Homebrew cask) as the primary channel. Do not build a sandboxed App Store edition now. Short version: a Store edition is possible in principle (the user can grant the disk or home folder through a panel) but it would be a weaker, costlier second product: sandbox rewrite of scan and watch, no admin or hidden-space visibility, Store-only updates with review lag, no shared licence/trial system, and weak discoverability in a crowded category. The case rests on cost and benefit, not on impossibility. Revisit if direct sales stall after launch (suggested trigger: fewer than about 50 paid licences in the first 90 days) and a prototype shows a user-granted `/` scan and FSEvents work acceptably in the sandbox.

## 1. Sandbox and Full Disk Access

- Mac App Store apps must be sandboxed. Guideline 2.4.5(i): "They must be appropriately sandboxed, and follow macOS File System Documentation." [Apple App Review Guidelines](https://developer.apple.com/app-store/review/guidelines/)
- Full Disk Access does not lift the sandbox. Apple DTS (said in a different context: a sandboxed app running command-line tools): "AFAIK there's nothing stopping you granting Full Disk Access to a sandboxed app, but that doesn't bypass the App Sandbox checks. The app will only be able to access items within its static or dynamic sandbox." [Apple Developer Forums](https://developer.apple.com/forums/thread/807142) Another developer-forum answer says a Store app has to work fully without FDA or sandbox escapes, since users cannot be told to grant it (forum opinion, not Apple policy). [Forum thread](https://developer.apple.com/forums/thread/124895)
- The dynamic sandbox, by contrast, does extend access with a user grant: user-selected folders via an open panel plus security-scoped bookmarks. That gives access to what the user explicitly picks. A user could in principle grant the home folder or `/` through a panel, but coverage of other apps' containers, protected system locations and hidden space is unverified. Prunr's headline examples ("9 GB in Xcode caches", DerivedData, simulators, `~/Library/Caches`, dev tool caches) live in places that would need that grant.
- Prunr today: `com.apple.security.app-sandbox` is `false` in `project.yml` and the entitlements file, hardened runtime on, and it uses FSEvents plus a whole-disk scan. A Store build would need a sandbox rewrite of the scanner and watcher access model, not a flag flip.
- FSEvents under the sandbox: I found no authoritative source on FSEvents behaviour in a sandboxed app. General understanding (unverified here): the stream can only be opened for paths the sandbox allows, which brings it back to user-selected folders. Treat as needing a prototype before relying on it.
- Evidence from similar apps: DaisyDisk's Store edition drops scanning as administrator, deleting stuck files and hidden-space detection because of sandboxing; the direct edition keeps them. [DaisyDisk editions](https://www.daisydiskapp.com/guide/3/en/Editions) Even the leader ships a lesser Store edition.

Verdict: a Store version of Prunr is feasible but would be a weaker product (user grant required, onboarding friction, no admin or hidden-space visibility, uncertain coverage), and attribution quality (the moat per the competitor scan) could suffer. DiskFox states it is not on the Mac App Store for the same sandbox reasons. [DiskFox](https://diskfox.app)

## 2. Updates: Sparkle vs the Store

- Guideline 2.4.5(vii): Store apps "must use the Mac App Store to distribute updates; other update mechanisms are not allowed." 2.4.5(iv) and 2.5.2 also bar downloading or installing code that adds or changes functionality. [Guidelines](https://developer.apple.com/app-store/review/guidelines/)
- 2.4.5 also says Store apps may not "present a license screen at launch, require license keys, or implement their own copy protection" (vi, as read from the live page in review), may not auto-launch at login without consent (iii), and may not escalate to root (v); 2.5.2 bars reading or writing data outside the container. A Store edition therefore cannot share the direct build's license or trial system (a trial there means free plus in-app purchase). [Guidelines](https://developer.apple.com/app-store/review/guidelines/)
- So a Store build cannot include a working Sparkle updater (framework and appcast would be removed). Prunr already sets `SUEnableInstallerLauncherService`, which exists to let a sandboxed app install updates outside its sandbox; [Sparkle sandboxing docs](https://www.sparkle-project.org/documentation/sandboxing) note it applies to sandboxed apps distributed outside the Store.
- Two update systems means two build configs. The Store config must strip Sparkle entirely. Apple's review times for each update (typically 1-2 days for an established Mac app per developer reports, weak sourcing) replace the current "push appcast" immediacy. Hotfixes during alpha would be slower.
- Distributing the same product both ways is possible; DaisyDisk does it with separate editions: the standalone app detects a Store purchase and needs no key, but standalone to Store requires buying again. [DaisyDisk editions](https://www.daisydiskapp.com/guide/3/en/Editions)

## 3. Fees and cost

- Apple Developer Program: $99/year (already paid, since Developer ID signing needs it). [Apple](https://developer.apple.com/programs/whats-included/)
- Commission: 30% on digital goods, 15% if enrolled in the Small Business Program (up to $1M prior-year proceeds; enrolment is not automatic). Apple takes it on the price net of VAT (from memory, not fetched). [Apple](https://developer.apple.com/programs/whats-included/), [Apple newsroom 2020](https://www.apple.com/newsroom/2020/11/apple-announces-app-store-small-business-program/) At EUR 5.99 (19% VAT, net about 5.03) that is about EUR 0.76 to Apple, proceeds about 4.28, versus about 0.80 at a merchant of record charging 5% + 50c (proceeds about 4.23, assuming the fee is on gross and 50c is about EUR 0.50); see the pricing doc. Proceeds are about equal at 5.99 and differ by a few cents at higher prices, so fees are not the deciding factor.
- Apple handles VAT/sales tax and refunds; direct sales need a merchant of record or own tax handling. See the pricing doc.
- Direct sales need licensing (keys, trial) which is extra build work; the Store provides receipts and DRM. Prunr has no licensing code yet (alpha is free), so either path costs work.

## 4. Review risk

- A disk watcher asking for FDA is not a Store-compatible pattern (above), so the realistic Store submission is the reduced edition. Risk is rejection or churn around 2.5.2 (no access outside the container) and 5.1.1 data minimisation (access only what the core function needs) if the app asks for broad grants; guideline text is public, outcome for this exact pattern is unknown. The EU DMA changes nothing here: Apple's alternative-distribution terms concern iOS and iPadOS, and macOS already allows direct distribution. [Guidelines](https://developer.apple.com/app-store/review/guidelines/)
- Reduced editions of disk tools exist and ship (DaisyDisk, GrandPerspective, Disk Space Analyzer, DiskPulse, Diskdiary), so category rejection is not the main risk; feature loss is.
- Direct: notarisation is already in the release workflow; no review gate.

## 5. Discoverability

- The Store's real advantage: search, "disk" keyword traffic, trust in one-click install, no Gatekeeper dialogs, Apple-handled purchase. The category is crowded with cheap analyzers, so ranking for a new entrant is hard (competitor scan: many near-identical listings).
- Direct plus Homebrew cask reaches the developer audience that Prunr's examples (Xcode caches, DerivedData) already target, and avoids competing in a crowded Store list. Most users in 2026 notice little difference between a notarised direct download and a Store install (single weak source, [Sweetbits survey of indie devs](https://thesweetbits.com/we-asked-indie-mac-developers-about-ship-outside-the-app-store/)).
- Alternative discovery channels without sandboxing: Setapp (subscription bundle that accepts non-sandboxed apps, unverified details), Product Hunt, Hacker News, Homebrew.

## 6. What similar apps do

| App | Channel |
|-----|---------|
| DaisyDisk | Both: direct (full features) and Store (sandboxed, reduced) |
| DiskFox | Direct only (notarised, says Store sandbox would block it), the closest competitor |
| GrandPerspective | Free direct (GPL) plus $2.99 Store |
| OmniDiskSweeper | Free direct, Store listing per third parties |
| CleanMyMac | MacPaw Store, Store, Setapp |
| DiskPulse, Diskdiary | Store (DiskPulse folder-scoped; Diskdiary unverified) |

The apps that do whole-disk analysis with extras (DaisyDisk standalone, DiskFox) are direct; DiskPulse is confirmed folder-scoped, and Diskdiary's scope rests only on a developer forum post (weakly sourced). See [competitors-2026-12.md](competitors-2026-12.md).

## Decision summary

| Factor | DMG (Developer ID) | Mac App Store |
|--------|--------------------|---------------|
| Whole-disk access, FDA | Yes | Partial, via user grant of `/` (coverage unverified) |
| Updates | Sparkle, instant | Store only, review per update |
| Fees | Merchant of record 5% + 50c (see pricing doc) or own Stripe | 15% (Small Business) |
| Tax/VAT | Needs MoR | Apple |
| Discoverability | Low, own channels | Higher but crowded |
| Engineering cost now | None (shipping) | Sandbox rewrite of scan and watch, second build config |

Revisit trigger: direct sales stall after the pricing launch (about 50 paid licences in 90 days as a rough bar, no demand data behind the number), or a "pick folders" mode becomes a product decision. Note the Store route needs no licensing code, while the direct route needs license, trial and activation work (see the pricing doc).

## Unverified / needs a look

- FSEvents behaviour for sandboxed apps on arbitrary user-granted folders (prototype before any decision).
- Current Store review turnaround for Mac updates (anecdotal 1-2 days).
- Whether Setapp accepts and pays well for this kind of app.
