import SwiftUI

struct ChangeRow: View {
    let episode: ChangeEpisode
    let onOpen: (ChangeEpisode) -> Void
    let onReveal: (String) -> Void
    var calendar: Calendar = .current
    var showsDirection = false

    @State private var isHovering = false

    var body: some View {
        if FeedPage.opensContents(episode) {
            Button { onOpen(episode) } label: {
                content(opens: true)
            }
            .buttonStyle(.plain)
            .onHover { hovering in
                withAnimation(.easeInOut(duration: 0.15)) {
                    isHovering = hovering
                }
            }
            .pathContextMenu(episode.rootPath, onShowInFinder: onReveal)
            .accessibilityHint("Shows what is in this place")
            .accessibilityAddTraits(.isButton)
        } else {
            content(opens: false)
        }
    }

    private func content(opens: Bool) -> some View {
        HStack(spacing: 10) {
            if showsDirection {
                Image(systemName: episode.netBytes < 0 ? "arrowtriangle.down.fill" : "arrowtriangle.up.fill")
                    .font(.system(size: 8))
                    .foregroundStyle(episode.netBytes < 0 ? AnyShapeStyle(.secondary) : AnyShapeStyle(Color.orange))
                    .frame(width: 18)
                    .accessibilityHidden(true)
            } else {
                UnitIconTile(category: episode.category, source: episode.rowIconSource, size: 18)
                    .estimatedLook(episode.isEstimated)
            }

            VStack(alignment: .leading, spacing: 1) {
                FittingTitle(title: title, shortTitle: episode.shortTitle, font: .system(size: 13, weight: .medium), isDimmed: episode.isEstimated)
                if let caption {
                    Text(caption)
                        .font(.system(size: 11).monospacedDigit())
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)

            Text(signedBytes(episode.netBytes))
                .font(.system(size: 13).monospacedDigit())
                .foregroundStyle(changeAmountStyle(episode.netBytes, isEstimated: episode.isEstimated))
                .lineLimit(1)
                .fixedSize()

            if opens {
                ListChevron()
            } else {
                Color.clear.frame(width: 12, height: 12)
            }
        }
        .padding(.horizontal, 12)
        .frame(height: caption == nil ? 34 : 44)
        .background(ListRowHoverBackground(isHovering: opens && isHovering))
        .padding(.horizontal, 6)
        .contentShape(Rectangle())
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(accessibilityText)
    }

    private var title: String { episode.title }

    private var caption: String? {
        EpisodeBuilder.timeCaption(for: episode, calendar: calendar)
            ?? EpisodeBuilder.sinceCaption(buildingSince: episode.buildingSince, now: Date(), calendar: calendar)
    }

    private var accessibilityText: String {
        [title, caption, spokenChangeAmount(episode.netBytes)].compactMap { $0 }.joined(separator: ", ")
    }
}

/// A one-line row title: the whole title when it fits, else its short,
/// user-chosen part ("Weatherly" for "Xcode build files · Weatherly"), else
/// that part cut in the middle so a date or version at its end survives.
struct FittingTitle: View {
    let title: String
    var shortTitle: String?
    let font: Font
    var isDimmed = false

    var body: some View {
        ViewThatFits(in: .horizontal) {
            label(title)
            if let shortTitle {
                label(shortTitle)
            }
            label(shortTitle ?? title)
                .truncationMode(.middle)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func label(_ text: String) -> some View {
        Text(text)
            .font(font)
            .foregroundStyle(isDimmed ? AnyShapeStyle(.secondary) : AnyShapeStyle(.primary))
            .lineLimit(1)
    }
}

extension View {
    func estimatedLook(_ isEstimated: Bool) -> some View {
        saturation(isEstimated ? 0.35 : 1)
            .opacity(isEstimated ? 0.78 : 1)
    }
}

func changeAmountStyle(_ netBytes: Int64, isEstimated: Bool = false) -> AnyShapeStyle {
    if isEstimated {
        return AnyShapeStyle(.secondary)
    }
    return netBytes < 0 ? AnyShapeStyle(.secondary) : AnyShapeStyle(Color.orange)
}

func signedBytes(_ bytes: Int64) -> String {
    "\(bytes < 0 ? "\u{2212}" : "+")\(formattedBytes(abs(bytes)))"
}

func spokenChangeAmount(_ bytes: Int64) -> String {
    "\(bytes < 0 ? "down" : "up") \(formattedBytes(abs(bytes)))"
}
