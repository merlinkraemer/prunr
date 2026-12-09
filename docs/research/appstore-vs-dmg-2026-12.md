# Mac App Store vs website DMG - 2026-12

Question: should Prunr ship via the Mac App Store, or stay on a notarised website DMG (current: alpha.28 via website DMG, Sparkle and a Homebrew cask)? Researched 2026-12-09; sources are Apple docs and forums plus developer write-ups. Where I could not confirm something it is flagged.

## Recommendation

Stay on Developer ID (notarised DMG + Sparkle + Homebrew cask) as the primary channel. Do not build a sandboxed App Store edition now. Revisit only if (a) direct downloads plateau and (b) a deliberately reduced "folders you pick" edition looks worth maintaining as a second product. Reasons below, short version: the product's core promise (whole-disk "what grew" with accurate attribution) depends on reading the whole disk, which the App Store sandbox does not allow; and Prunr is already built non-sandboxed.

## 1. Sandbox and Full Disk Access

- Mac App Store apps must be sandboxed. Guideline 2.4.5(i): "They must be appropriately sandboxed, and follow macOS File System Documentation." [Apple App Review Guidelines](https://developer.apple.com/app-store/review/guidelines/)
- Full Disk Access does not lift the sandbox. Apple DTS: "AFAIK there's nothing stopping you granting Full Disk Access to a sandboxed app, but that doesn't bypass the App Sandbox checks. The app will only be able to access items within its static or dynamic sandbox." [Apple Developer Forums](https://developer.apple.com/forums/thread/807142) Another developer-forum answer says a Store app has to work fully without FDA or sandbox escapes, since users cannot be told to grant it (forum opinion, not Apple policy). [Forum thread](https://developer.apple.com/forums/thread/124895)
- Dynamic sandbox extension means user-selected folders via an open panel plus security-scoped bookmarks. That gives access to what the user explicitly picks, not "the whole disk, including ~/Library, caches, other users' and system locations". Prunr's headline examples ("9 GB in Xcode caches", DerivedData, simulators, `~/Library/Caches`, dev tool caches) live in places a sandboxed app cannot reach unless the user grants the home folder or `/` through a panel.
- Prunr today: `com.apple.security.app-sandbox` is `false` in `project.yml` and the entitlements file, hardened runtime on, and it uses FSEvents plus a whole-disk scan. A Store build would need a sandbox rewrite of the scanner and watcher access model, not a flag flip.
- FSEvents under the sandbox: I found no authoritative source on FSEvents behaviour in a sandboxed app. General understanding (unverified here): the stream can only be opened for paths the sandbox allows, which brings it back to user-selected folders. Treat as needing a prototype before relying on it.
- Evidence from similar apps: DaisyDisk's Store edition drops scanning as administrator, deleting stuck files and hidden-space detection because of sandboxing; the direct edition keeps them. [DaisyDisk editions](https://www.daisydiskapp.com/guide/3/en/Editions) Even the leader ships a lesser Store edition.

Verdict: a Store version of Prunr would be a different, weaker product (folders the user picks), and attribution quality (the moat per the competitor scan) would suffer.

## 2. Updates: Sparkle vs the Store

- Guideline 2.4.5(vii): Store apps "must use the Mac App Store to distribute updates; other update mechanisms are not allowed." 2.4.5(iv) and 2.5.2 also bar downloading or installing code that adds or changes functionality. [Guidelines](https://developer.apple.com/app-store/review/guidelines/)
- So a Store build cannot include a working Sparkle updater (framework and appcast would be removed). Prunr already sets `SUEnableInstallerLauncherService`, which exists to let a sandboxed app install updates outside its sandbox; [Sparkle sandboxing docs](https://www.sparkle-project.org/documentation/sandboxing) note it applies to sandboxed apps distributed outside the Store.
- Two update systems means two build configs. The Store config must strip Sparkle entirely. Apple's review times for each update (typically 1-2 days for an established Mac app per developer reports, weak sourcing) replace the current "push appcast" immediacy. Hotfixes during alpha would be slower.
- Distributing the same product both ways is possible; DaisyDisk does it (separate editions, Store edition cannot be moved to the direct edition's license without a receipt step). [DaisyDisk editions](https://www.daisydiskapp.com/guide/3/en/Editions)

## 3. Fees and cost

- Apple Developer Program: $99/year (already paid, since Developer ID signing needs it). [Apple](https://developer.apple.com/programs/whats-included/)
- Commission: 30% on digital goods, 15% under the Small Business Program (up to $1M prior-year proceeds). [Apple](https://developer.apple.com/programs/whats-included/), [Apple newsroom 2020](https://www.apple.com/newsroom/2020/11/apple-announces-app-store-small-business-program/) At EUR 5.99 that is roughly EUR 0.90 per sale to Apple versus 5% + 50c (about EUR 0.80 total) at a merchant of record such as Paddle or Lemon Squeezy; see the pricing doc. At this price the fixed per-transaction fee makes direct fees about equal to the Store's 15%, so fees are not the deciding factor.
- Apple handles VAT/sales tax and refunds; direct sales need a merchant of record or own tax handling. See the pricing doc.
- Direct sales need licensing (keys, trial) which is extra build work; the Store provides receipts and DRM. Prunr has no licensing code yet (alpha is free), so either path costs work.

## 4. Review risk

- A disk watcher asking for FDA is not a Store-compatible pattern (above), so the realistic Store submission is the reduced edition. Risk is rejection or churn around 5.1.1 data minimisation (access only what the core function needs) if the app asks for broad folder grants; guideline text is public, outcome for this exact pattern is unknown. [Guidelines](https://developer.apple.com/app-store/review/guidelines/)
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
| DiskFox | Direct only (notarised), the closest competitor |
| GrandPerspective | Free direct (GPL) plus $2.99 Store |
| OmniDiskSweeper | Free direct, Store listing per third parties |
| CleanMyMac | MacPaw Store, Store, Setapp |
| DiskPulse, Diskdiary | Store (folder-scoped) |

The apps that do whole-disk analysis well (DaisyDisk full edition, DiskFox) are direct. Store-only apps track chosen folders. See [competitors-2026-12.md](competitors-2026-12.md).

## Decision summary

| Factor | DMG (Developer ID) | Mac App Store |
|--------|--------------------|---------------|
| Whole-disk access, FDA | Yes | No, user-picked folders only |
| Updates | Sparkle, instant | Store only, review per update |
| Fees | Merchant of record 5% + 50c (see pricing doc) or own Stripe | 15% (Small Business) |
| Tax/VAT | Needs MoR | Apple |
| Discoverability | Low, own channels | Higher but crowded |
| Engineering cost now | None (shipping) | Sandbox rewrite of scan and watch, second build config |

Revisit trigger: if the whole-disk requirement is relaxed (for example a "pick folders" mode becomes a product decision), or if direct conversion is poor after the pricing launch.

## Unverified / needs a look

- FSEvents behaviour for sandboxed apps on arbitrary user-granted folders (prototype before any decision).
- Current Store review turnaround for Mac updates (anecdotal 1-2 days).
- Whether Setapp accepts and pays well for this kind of app.
