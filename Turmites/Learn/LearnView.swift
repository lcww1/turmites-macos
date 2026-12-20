import AppKit
import SwiftUI
import TurmiteCore

/// The guided course (SPEC.md §8): eleven Markdown chapters with "Try it"
/// buttons that drive the real Lab canvas and hand over state.
struct LearnView: View {
    @Environment(AppState.self) private var appState
    /// Loaded once by AppState (review F212: a `@State` initial value
    /// re-parsed all eleven chapters on every parent body pass).
    private var store: LearnStore { appState.learnStore }

    var body: some View {
        @Bindable var state = appState
        // A plain HStack, not HSplitView: NSSplitView re-hosted inside the
        // custom-chrome layout pinned itself to the window frame on a
        // second visit, covering the TopBar and the app sidebar (author
        // screenshot, round 13).
        HStack(spacing: 0) {
            chapterList
                .frame(width: 250)
            Divider()
            if let chapter = store.chapters.first(where: { $0.number == state.learnChapter }) {
                ChapterView(chapter: chapter, store: store)
                    .id(chapter.number)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ContentUnavailableView(
                    "Learn", systemImage: "book",
                    description: Text(
                        store.loadErrors.isEmpty
                            ? "Select a chapter."
                            : store.loadErrors.joined(separator: "\n")))
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
    }

    private var chapterList: some View {
        @Bindable var state = appState
        let selection = Binding<Int?>(
            get: { state.learnChapter },
            set: { if let chapter = $0 { state.learnChapter = chapter } })
        return List(selection: selection) {
            Section("The guided course") {
                ForEach(store.chapters) { chapter in
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Chapter \(chapter.number)")
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                        Text(chapter.title)
                            .font(.body)
                    }
                    .padding(.vertical, 2)
                    .tag(chapter.number)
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

/// One chapter, rendered from its parsed blocks. Shared by Learn (course
/// chrome: chapter number, previous/next) and the Help window (M8).
struct ChapterView: View {
    enum Mode {
        case course
        case help
    }

    let chapter: LearnChapter
    let store: LearnStore
    var mode: Mode = .course
    @Environment(AppState.self) private var appState
    @Environment(\.openWindow) private var openWindow
    @State private var scriptError: String?

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                if mode == .course {
                    Text("Chapter \(chapter.number)")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                Text(chapter.title)
                    .font(.largeTitle.weight(.semibold))
                    .padding(.bottom, 4)
                ForEach(Array(chapter.blocks.enumerated()), id: \.offset) { _, block in
                    blockView(block)
                }
                // Also presented as an alert (review F219: appended below
                // a long chapter, the message sat off-screen and the button
                // looked dead).
                if let scriptError {
                    Label(scriptError, systemImage: "exclamationmark.triangle")
                        .font(.caption)
                        .foregroundStyle(.red)
                }
                if mode == .course {
                    navigation
                        .padding(.top, 20)
                }
            }
            .frame(maxWidth: 640, alignment: .leading)
            .padding(28)
            .frame(maxWidth: .infinity)
        }
        .background(.background)
        .alert(
            "This button could not run",
            isPresented: Binding(
                get: { scriptError != nil },
                set: { if !$0 { scriptError = nil } })
        ) {
            Button("OK", role: .cancel) {}
        } message: {
            Text(scriptError ?? "")
        }
    }

    @ViewBuilder
    private func blockView(_ block: LearnBlock) -> some View {
        switch block {
        case .heading(let text):
            Text(text)
                .font(.title2.weight(.semibold))
                .padding(.top, 10)
        case .paragraph(let text):
            Text(text)
                .font(.body)
                .lineSpacing(3)
                .textSelection(.enabled)
        case .quote(let text):
            HStack(alignment: .top, spacing: 10) {
                RoundedRectangle(cornerRadius: 1.5)
                    .fill(Color.accentColor.opacity(0.5))
                    .frame(width: 3)
                Text(text)
                    .font(.body.italic())
                    .lineSpacing(3)
                    .textSelection(.enabled)
                    .foregroundStyle(.secondary)
            }
            .padding(.vertical, 2)
        case .list(let items):
            VStack(alignment: .leading, spacing: 6) {
                ForEach(Array(items.enumerated()), id: \.offset) { _, item in
                    HStack(alignment: .top, spacing: 8) {
                        Text("•").foregroundStyle(.secondary)
                        Text(item).lineSpacing(3).textSelection(.enabled)
                    }
                }
            }
        case .tryIt(let directive):
            Button {
                if mode == .help {
                    // A Help-window button must never drive an invisible
                    // Lab: front the existing main window first — on a
                    // WindowGroup, `openWindow(id:)` CREATES another one per
                    // click (review F205) — and reopen one only when none
                    // is left.
                    // A minimised main window counts too (post-batch review:
                    // it is not `isVisible`, and opening another beside it
                    // left two canvases on one session).
                    if let main = NSApp.windows.first(where: {
                        $0.identifier?.rawValue.hasPrefix("main") == true
                            && ($0.isVisible || $0.isMiniaturized)
                    }) {
                        if main.isMiniaturized { main.deminiaturize(nil) }
                        main.makeKeyAndOrderFront(nil)
                    } else {
                        openWindow(id: "main")
                    }
                }
                scriptError = appState.lab.runLearnScript(
                    directive, presets: appState.presets.presets)
                if scriptError == nil {
                    appState.selectedSection = .lab
                }
            } label: {
                Label(directive.label, systemImage: "play.circle.fill")
                    .font(.body.weight(.medium))
                    .padding(.vertical, 2)
                    .padding(.horizontal, 4)
            }
            .buttonStyle(.bordered)
            .tint(.accentColor)
            .help("Runs in the Lab — the canvas is the real engine, not a recording.")
        }
    }

    private var navigation: some View {
        @Bindable var state = appState
        return HStack {
            if chapter.number > 1,
                store.chapters.contains(where: { $0.number == chapter.number - 1 })
            {
                Button {
                    state.learnChapter = chapter.number - 1
                } label: {
                    Label("Previous", systemImage: "chevron.left")
                }
            }
            Spacer()
            if let next = store.chapters.first(where: { $0.number == chapter.number + 1 }) {
                Button {
                    state.learnChapter = chapter.number + 1
                } label: {
                    HStack {
                        Text("Next: \(next.title)")
                        Image(systemName: "chevron.right")
                    }
                }
                .buttonStyle(.borderedProminent)
            }
        }
    }
}
