import SwiftUI

/// The Help window (M8, author request): a reference to the app itself —
/// what the sections are, what every control does, how files and autosave
/// behave — distinct from Learn's guided course. Content ships as
/// `help01–11.md` in the same audited Markdown subset as the chapters, so
/// one parser, renderer, and validation harness covers both. Try-it
/// buttons work here too: they drive the Lab in the main window.
struct HelpView: View {
    @Environment(AppState.self) private var appState
    private var store: LearnStore { appState.helpStore }
    @State private var selectedTopic = 1

    var body: some View {
        HSplitView {
            topicList
                .frame(minWidth: 200, idealWidth: 230, maxWidth: 300)
            if let topic = store.chapters.first(where: { $0.number == selectedTopic }) {
                ChapterView(chapter: topic, store: store, mode: .help)
                    .id(topic.number)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ContentUnavailableView(
                    "Turmites Help", systemImage: "questionmark.circle",
                    description: Text(
                        store.loadErrors.isEmpty
                            ? "Select a topic."
                            : store.loadErrors.joined(separator: "\n")))
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .frame(minWidth: 700, minHeight: 460)
    }

    private var topicList: some View {
        let selection = Binding<Int?>(
            get: { selectedTopic },
            set: { if let topic = $0 { selectedTopic = topic } })
        return List(selection: selection) {
            Section("Help") {
                ForEach(store.chapters) { topic in
                    Text(topic.title)
                        .font(.body)
                        .padding(.vertical, 2)
                        .tag(topic.number)
                }
            }
            if !store.loadErrors.isEmpty {
                Section("Content problems") {
                    ForEach(store.loadErrors, id: \.self) { error in
                        Text(error).font(.caption).foregroundStyle(.red)
                    }
                }
            }
        }
        .listStyle(.sidebar)
    }
}
