# Pricing and payments - 2026-12

Question: what should Prunr cost, in which model, and how to take payment (idea so far: about EUR 5.99 one-time). Researched 2026-12-09. Fee figures from vendor pages where I could fetch them, otherwise from third-party comparison blogs (flagged). Prices change; confirm on vendor pages before launch. Not tax advice.

## Recommendation (ranked)

1. One-time license, EUR 6.99-7.99, 14-day full trial, sold direct through a merchant of record (Paddle or Lemon Squeezy; check the under-$10 caveat below). Keep EUR 5.99 as an intro/launch price if you want the original number: it is below every direct competitor (DiskFox $10.99, DaisyDisk $9.99) and the fixed 50c fee takes a bigger bite at 5.99 (13%) than at 7.99 (11%). Includes all 0.x/1.x updates; a paid major version later.
2. Free + Pro one-time (same price): free tier gives the weekly sentence and top episodes; Pro unlocks drill-down, longer history and alerts. This is the Diskdiary shape (free compare with yesterday, one-time Pro for longer). Better for reach, worse for revenue per install, and needs a clean line between free and Pro. Only worth it if conversion from the trial looks poor or word of mouth is the plan.
3. Subscription (about EUR 1-2/month or 12-20/year). Not recommended: the category's trust signal is one-time (DaisyDisk, DiskFox, DiskPulse, GrandPerspective all one-time or free), only CleanMyMac, which sells a much broader suite, leads with subscriptions, and Prunr has no server-side cost to justify recurring fees. Reconsider only if a sync or multi-Mac feature with running costs appears.

## Comparable price points

| App | Price | Model | Source |
|-----|-------|-------|--------|
| GrandPerspective | free direct, $2.99 MAS | free / one-time | [App Store](https://apps.apple.com/us/app/id1111570163) |
| OmniDiskSweeper | free | free | [Wikipedia](https://en.wikipedia.org/wiki/OmniDiskSweeper) |
| DiskPulse | $4.99 | one-time (MAS) | [App Store](https://apps.apple.com/app/diskpulse/id6761638331) |
| DaisyDisk | $9.99 (direct, up to 5 Macs) | lifetime | [pricing](https://daisydiskapp.com/support/pricing) |
| DiskFox | $10.99 (EUR 9.99), 14-day trial, 2 Macs | one-time | [Toolradar](https://toolradar.com/tools/diskfox.md) |
| Diskdiary | free + one-time Pro (price unknown) | free + Pro (MAS) | [TidBITS](https://talk.tidbits.com/t/any-app-method-to-quickly-tell-what-changed-in-storage/22742) |
| CleanMyMac | about $39.95/yr or about $119.95 one-time | subscription / one-time | [GetApp](https://www.getapp.com/operations-management-software/a/cleanmymac-x/), [MacPaw](https://macpaw.com/support/cleanmymac/knowledgebase/purchase-options) |

Read: the "what grew" and disk-map tools sit at $3-11. DiskFox, the feature leader for change tracking, sits at the top of that band, so EUR 5.99 positions Prunr as the cheaper simpler option and EUR 7.99-9.99 as parity. Details in [competitors-2026-12.md](competitors-2026-12.md).

Model evidence is anecdotal: blogs report a revival of one-time pricing for small on-device Mac utilities, while some big names moved to subscriptions (Fantastical, iStat Menus per one buyer's guide). The only survey figure found (MacPaw 2022, 36% prefer one-time) is old and from a subscription-bundle vendor. Treat "one-time is the norm in this niche" as supported by the competitor list above, not by market data. Sources: [TeenyApps](https://teenyapps-website.pages.dev/articles/best-one-time-purchase-mac-apps/) (sells one-time apps), [Setapp](https://setapp.com/app-reviews/setapp-subscription-vs-buying-apps) (sells subscriptions).

## Payment platform fees

| Channel | Fee | Tax/VAT | Notes |
|---------|-----|---------|-------|
| Paddle | 5% + 50c per checkout transaction | Merchant of record, handles collection, filing and remittance | Vendor page says products under $10 may need custom pricing and high volume can negotiate. [Paddle pricing](https://www.paddle.com/pricing) |
| Lemon Squeezy | 5% + 50c, plus possible extra fees (non-US, PayPal, edge cases) | Merchant of record, global collection and filing | One third-party source reports 7% + 50c; fetch the fees page before choosing. [Lemon Squeezy pricing](https://www.lemonsqueezy.com/pricing) |
| Gumroad | 10% + 50c direct, 30% via Discover | Merchant of record since 2025-01-01 | Most expensive at low prices. [Gumroad pricing](https://gumroad.com/pricing) |
| Polar | 5% + 50c (free) down to 3.8% + 40c (Pro, $20/mo), extra on non-US cards | Merchant of record (per third-party comparison) | Blog figures dated Nov 2026. [Checkoutpage](https://checkoutpage.com/blog/polar-sh-pricing) |
| Stripe direct | about 2.9% + 30c (US cards; EU cards differ) | You are the seller: you handle VAT | Cheapest, most paperwork. Stripe's Managed Payments (MoR) adds a surcharge, reported 3.5% (third-party). [Flavio Copes comparison](https://flaviocopes.com/payment-provider-fees/) |
| Mac App Store | 15% (Small Business Program, under $1M) else 30% | Apple handles | Annual $99 developer fee. [Apple](https://developer.apple.com/programs/whats-included/) |

Net to you per sale at EUR 5.99 gross, fee on the gross price (whether the percentage applies to the gross or net-of-VAT amount is not stated on the vendor pages): Paddle/Lemon Squeezy about 0.80 (13%), Gumroad about 1.10 (18%), Apple about 0.90 (15%). VAT comes out separately (below). At 7.99: Paddle about 0.90 (11%), Apple 1.20. Vendor pricing pages are the source for percentages; the euro arithmetic is mine.

Other costs for the direct route: a license/trial mechanism (not built; alpha is free), and Sparkle already exists for updates. See [appstore-vs-dmg-2026-12.md](appstore-vs-dmg-2026-12.md).

## EU VAT

- Consumer prices in the EU are quoted VAT-inclusive; a EUR 5.99 price in Germany contains 19% VAT (about EUR 0.96) so the net is about EUR 5.03. Prices differ per country rate unless you charge one gross price and accept a different net per country (general VAT knowledge, not from a fetched source).
- Selling digital goods to EU consumers means VAT of the customer's country applies. An EU-established seller can use the home country VAT up to a EUR 10,000 EU-wide yearly threshold of cross-border B2C digital sales; above it, customer-country VAT applies and the One Stop Shop (OSS) lets one quarterly return cover all countries. Non-EU sellers get no threshold. A later 2027 ViDA change is reported but unverified. [EU OSS portal](https://vat-one-stop-shop.ec.europa.eu/index_en), [Sage](https://www.sage.com/en-ie/blog/ecommerce-vat-eu-need-to-know/), [Taxually](https://www.taxually.com/blog/eu-vat-oss-ioss-distance-selling-2026)
- A merchant of record (Paddle, Lemon Squeezy, Gumroad, Polar) is the legal seller: it collects, files and remits VAT worldwide and issues the invoices, so Prunr's own VAT exposure is mostly your income-side bookkeeping on the payouts. This is the main reason to pay 5% + 50c instead of using Stripe directly. [Paddle pricing](https://www.paddle.com/pricing), [Lemon Squeezy pricing](https://www.lemonsqueezy.com/pricing)
- Apple likewise handles tax for Store sales.
- Not researched: the German small-business exemption (Kleinunternehmerregelung, section 19 UStG) and how it interacts with MoR payouts and OSS. Ask a tax advisor before the first sale; it depends on Merlin's own tax setup.

## Practical notes

- A trial (DiskFox: 14 days no card; refund window 14 days) is the category norm for paid change-tracking tools; DaisyDisk offers 30 days refund. Match with trial plus a 14-30 day refund.
- Seats: DaisyDisk 5 Macs, DiskFox 2 Macs. Suggest 2-3 Macs.
- Free alpha testers: honour them with a free key or a discount, and say so in the launch email.
- Currency: set EUR and USD prices explicitly (EUR 7.99 / USD 7.99 style) rather than converting, to avoid odd VAT-inclusive numbers.

## Unverified / to check before launch

- Paddle acceptance and exact terms for a sub-$10 product.
- Lemon Squeezy current fee schedule and surcharges (sources conflict, 5% vs 7%).
- Whether percentage fees are charged on gross or net of VAT.
- Merlin's own tax status for direct sales and OSS.
