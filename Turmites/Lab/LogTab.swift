import SwiftUI

/// The event log as its own inspector tab (author request, session 4):
/// detector events, halts, twin events, and user notes, newest first.
/// Clicking a step jumps there and fits the track (§6.4).
struct LogTab: View {
    @Bindable var session: LabSession

    var body: some View {
        Group {
            if session.logEntries.isEmpty {
                // Fill the tab: without an expanding frame the empty view
                // shrinks and the inspector's tab bar drifts down to centre
                // it (author report).
                ContentUnavailableView(
                    "No events yet",
                    systemImage: "list.bullet.rectangle",
                    description: Text(
                        session.detectorsEnabled
                            ? "Detector events (highways, symmetries), halts, and your notes appear here as the run progresses."
                            : "Detectors are off — enable them in the Measure tab to record events."
                    ))
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                let shown = session.logEntries.suffix(500)
                List(shown.reversed()) { entry in
                    HStack(alignment: .firstTextBaseline, spacing: 6) {
                        Image(systemName: entry.icon)
                            .frame(width: 16)
                            .foregroundStyle(entry.isNote ? .secondary : Color.accentColor)
                        Button(entry.step.formatted()) {
                            session.jumpAndFit(entry.step)
                        }
                        .buttonStyle(.plain)
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(.blue)
                        .help("Jump to step \(entry.step.formatted()) and fit")
                        Text(entry.fromTwin ? "\(entry.text) (perturbed twin)" : entry.text)
                            .font(.caption)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                    .listRowSeparator(.hidden)
                }
                .listStyle(.plain)
                .safeAreaInset(edge: .bottom, spacing: 0) {
                    // The hidden rows are visible in the UI, not only in Help
                    // (review F231).
                    if session.logEntries.count > shown.count {
                        Text(
                            "Showing the newest \(shown.count) of \(session.logEntries.count.formatted()) entries — Export… writes them all."
                        )
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .padding(6)
                        .frame(maxWidth: .infinity)
                        .background(.bar)
                    }
                }
            }
        }
        // The note bar is a safe-area inset with an opaque bar background:
        // list rows scroll beneath it but are never obscured by it (the
        // author hit the topmost entry half-hidden under the field).
        .safeAreaInset(edge: .top, spacing: 0) {
            VStack(spacing: 0) {
                HStack {
                    TextField("Note at this step…", text: $session.noteDraft)
                        .textFieldStyle(.roundedBorder)
                        .onSubmit { session.addNote() }
                    Button("Add") { session.addNote() }
                        .disabled(
                            session.noteDraft.trimmingCharacters(in: .whitespaces).isEmpty)
                    Button("Export…") {
                        ExportPanels.save(
                            data: Data(session.eventLogText().utf8), type: .plainText,
                            suggestedName: "\(session.experimentName)-events.txt")
                    }
                    .disabled(session.logEntries.isEmpty)
                    .help("Save the event log as a text file (File → Export has it too)")
                }
                .padding(10)
                Divider()
            }
            .background(.bar)
        }
    }
}
