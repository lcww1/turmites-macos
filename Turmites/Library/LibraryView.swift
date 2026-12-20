import SwiftUI
import TurmiteCore

/// The Library — SPEC.md §9: annotated presets with thumbnails, badges,
/// citations, and landmark chips that jump-and-fit. Opening one configures
/// the Lab.
struct LibraryView: View {
    @Environment(AppState.self) private var appState

    private let columns = [GridItem(.adaptive(minimum: 300, maximum: 340), spacing: 14)]

    var body: some View {
        ScrollView {
            LazyVGrid(columns: columns, spacing: 14) {
                ForEach(appState.presets.presets) { preset in
                    PresetCard(preset: preset)
                }
            }
            .padding(16)
        }
    }
}

/// Card: the header row has a reserved height; the blurb and chips show in
/// full and the card stretches to the tallest card in its grid row.
private struct PresetCard: View {
    @Environment(AppState.self) private var appState
    let preset: Preset

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .top, spacing: 10) {
                thumbnail
                VStack(alignment: .leading, spacing: 4) {
                    Text(preset.name)
                        .font(.headline)
                        .lineLimit(1)
                    let rule = appState.presets.rule(for: preset)
                    Text(rule?.compactDescription ?? preset.rule)
                        .font(.caption.monospaced())
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .help(preset.rule)
                    if let rule {
                        ScrollView(.horizontal, showsIndicators: false) {
                            RuleBadges(rule: rule)
                        }
                    }
                }
                Spacer(minLength: 0)
            }
            .frame(height: 84, alignment: .top)

            // The blurb and every chip show in full (author request: the M6
            // cards' 50-word blurbs and 5–7 chips overflowed a fixed slot);
            // the card stretches to its row's height instead.
            Text(preset.blurb)
                .font(.caption)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: .leading)

            landmarkRow

            Spacer(minLength: 0)

            HStack(alignment: .center, spacing: 6) {
                Text(preset.citation)
                    .font(.caption2)
                    .foregroundStyle(.tertiary)
                    .lineLimit(1)
                if let note = preset.conventionNote {
                    Image(systemName: "info.circle")
                        .font(.caption2)
                        .foregroundStyle(.tertiary)
                        .help(note)
                }
                Spacer(minLength: 8)
                Button("Open in Lab") {
                    open(jumpTo: nil)
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.small)
            }
        }
        .padding(12)
        .frame(maxWidth: .infinity, minHeight: 246, maxHeight: .infinity, alignment: .top)
        .background(.background.secondary, in: RoundedRectangle(cornerRadius: 10))
        .overlay(RoundedRectangle(cornerRadius: 10).strokeBorder(.quaternary))
    }

    /// Chips wrap into the fixed two-row slot at their TRUE size — never
    /// width-compressed (compression both truncated labels and convinced a
    /// scroll view the content fitted).
    @ViewBuilder
    private var landmarkRow: some View {
        if preset.landmarks.isEmpty {
            Text("no published landmarks")
                .font(.caption2)
                .foregroundStyle(.quaternary)
                .frame(maxWidth: .infinity, alignment: .leading)
        } else {
            FlowLayout(spacing: 5) {
                ForEach(preset.landmarks) { landmark in
                    Button {
                        open(jumpTo: landmark.step)
                    } label: {
                        Text("\(landmark.name) · \(landmark.step.formatted())")
                            .font(.caption2)
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.mini)
                    .fixedSize()
                    .help(
                        "\(landmark.name): jump to step \(landmark.step.formatted()) and fit the view"
                    )
                }
            }
        }
    }

    private var thumbnail: some View {
        let slot = appState.presets.slot(for: preset)
        return Group {
            if let image = slot.image {
                Image(decorative: image, scale: 1)
                    .resizable()
                    .interpolation(.none)
                    .aspectRatio(contentMode: .fit)
            } else if slot.failed {
                Image(systemName: "questionmark.square.dashed")
                    .font(.title2)
                    .foregroundStyle(.tertiary)
            } else {
                ProgressView()
                    .controlSize(.small)
            }
        }
        // Generation starts when the card appears, never inside a body
        // (review F227/F228).
        .task(id: preset.id) { appState.presets.requestThumbnail(for: preset) }
        .frame(width: 84, height: 84)
        .background(Color(red: 0.98, green: 0.97, blue: 0.94))
        .clipShape(RoundedRectangle(cornerRadius: 6))
        .overlay(RoundedRectangle(cornerRadius: 6).strokeBorder(.quaternary))
    }

    private func open(jumpTo step: UInt64?) {
        appState.lab.load(preset, jumpTo: step)
        appState.selectedSection = .lab
    }
}

/// Minimal wrapping layout for the landmark chips.
private struct FlowLayout: Layout {
    var spacing: CGFloat = 5

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        arrange(proposal: proposal, subviews: subviews).size
    }

    func placeSubviews(
        in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()
    ) {
        let positions = arrange(proposal: proposal, subviews: subviews).positions
        for (subview, position) in zip(subviews, positions) {
            subview.place(
                at: CGPoint(x: bounds.minX + position.x, y: bounds.minY + position.y),
                proposal: .unspecified)
        }
    }

    private func arrange(
        proposal: ProposedViewSize, subviews: Subviews
    ) -> (size: CGSize, positions: [CGPoint]) {
        let maxWidth = proposal.width ?? .infinity
        var positions: [CGPoint] = []
        var x: CGFloat = 0
        var y: CGFloat = 0
        var rowHeight: CGFloat = 0
        var width: CGFloat = 0
        for subview in subviews {
            let size = subview.sizeThatFits(.unspecified)
            if x > 0, x + size.width > maxWidth {
                x = 0
                y += rowHeight + spacing
                rowHeight = 0
            }
            positions.append(CGPoint(x: x, y: y))
            x += size.width + spacing
            rowHeight = max(rowHeight, size.height)
            width = max(width, x - spacing)
        }
        return (CGSize(width: width, height: y + rowHeight), positions)
    }
}
