import SwiftUI

/// The Lab's right inspector — SPEC.md §6: tabs Rule / World / Measure /
/// View. Tab selection lives on the session so actions elsewhere (starting a
/// comparison) can land the user in Measure.
struct InspectorView: View {
    @Bindable var session: LabSession
    /// The width the panel needs, written from the tab row's natural width
    /// (see `body`); the owner frames the panel with it.
    @Binding var panelWidth: CGFloat

    /// The panel's design width (round 11), kept whenever the tab row fits.
    static let minimumPanelWidth: CGFloat = 340
    private static let rowPadding: CGFloat = 10

    var body: some View {
        VStack(spacing: 0) {
            tabRow
                .padding(Self.rowPadding)
                .background {
                    // The segmented control takes the SDK's own metrics, and
                    // built against the macOS 27 SDK its five segments
                    // outgrew the 340 pt panel and overflowed BOTH edges —
                    // "Rule" over the canvas, "View" cut off by the window
                    // (author report from the Mac mini, 2026-11-01). A
                    // hidden twin at its natural size reports what the row
                    // needs, and the panel is sized from that.
                    tabRow
                        .fixedSize()
                        .hidden()
                        .accessibilityHidden(true)
                        .background {
                            GeometryReader { proxy in
                                Color.clear
                                    .onAppear { adopt(rowWidth: proxy.size.width) }
                                    .onChange(of: proxy.size.width) { _, width in
                                        adopt(rowWidth: width)
                                    }
                            }
                        }
                }
            Divider()
            switch session.inspectorTab {
            case .rule:
                RuleTab(session: session)
            case .world:
                WorldTab(session: session)
            case .measure:
                MeasureTab(session: session)
            case .log:
                LogTab(session: session)
            case .view:
                ViewTab(session: session)
            }
        }
    }

    private var tabRow: some View {
        Picker("Inspector tab", selection: $session.inspectorTab) {
            ForEach(LabSession.InspectorTab.allCases) { Text($0.title).tag($0) }
        }
        .pickerStyle(.segmented)
        .labelsHidden()
    }

    /// The panel's width for a row of this natural width — never below the
    /// design width. Written out of the update transaction, like the canvas
    /// size (a layout pass can deliver several sizes per frame).
    private func adopt(rowWidth: CGFloat) {
        let width = max(Self.minimumPanelWidth, (rowWidth + 2 * Self.rowPadding).rounded(.up))
        Task { @MainActor in
            if panelWidth != width { panelWidth = width }
        }
    }
}
