import SwiftUI
import TurmiteCore

/// Belt-and-braces beneath `.windowStyle(.hiddenTitleBar)`: keep the
/// window from ever drawing titlebar text of its own (the ghost
/// "Turmites" that survived every toolbar-level fix), and keep the
/// titlebar transparent so the custom TopBar owns the whole strip.
private struct WindowConfigurator: NSViewRepresentable {
    private static func configure(_ window: NSWindow?) {
        guard let window else { return }
        window.titleVisibility = .hidden
        window.titlebarAppearsTransparent = true
        // A real name: `.hiddenTitleBar` + hidden visibility already draw
        // nothing, and an empty title emptied the Window menu's row and
        // VoiceOver's window announcement (review F199).
        window.title = "Turmites"
        // §7.7: no extra windows or tabs — the tab bar's "+" made a second
        // ContentView that stole the Metal view's delegate (review F203).
        NSWindow.allowsAutomaticWindowTabbing = false
        window.tabbingMode = .disallowed
    }
    func makeNSView(context: Context) -> NSView {
        let view = NSView()
        DispatchQueue.main.async { Self.configure(view.window) }
        return view
    }
    func updateNSView(_ view: NSView, context: Context) {
        DispatchQueue.main.async { Self.configure(view.window) }
    }
}

struct ContentView: View {
    @Environment(AppState.self) private var appState

    @State private var sidebarShown = true
    // The inspector's visibility lives on the session (closed by default:
    // first launch shows one clean sidebar, §7.7; it joins on demand —
    // TopBar button or ⌥⌘I, as in Xcode — and now from "Compare…" and a
    // chapter's `inspector:` directive, review F120).

    var body: some View {
        @Bindable var appState = appState
        let lab = appState.lab
        // Author's layout (round 12): ONE chrome bar across the whole
        // window top; BOTH sidebars are ordinary layout siblings beneath
        // it — no NavigationSplitView, no system inspector, nothing that
        // can restyle or overlap the bar.
        VStack(spacing: 0) {
            // zIndex: scroll views (the sidebar List, Learn's chapter
            // list) auto-extend into the window's top safe-area strip —
            // where this bar lives — and as later siblings they painted
            // OVER it (the round-13 "top bar disappeared", intermittent
            // because platform-view re-hosting shuffles order). Top
            // z-priority makes content slide UNDER the opaque bar instead.
            TopBar(sidebarShown: $sidebarShown)
                .zIndex(1)
            HStack(spacing: 0) {
                if sidebarShown {
                    // ⌘-click on the selected row would deselect into a
                    // dead "Select a section" state (review F200): nil
                    // writes are ignored, as LearnView's chapter list does.
                    let selection = Binding<SidebarSection?>(
                        get: { appState.selectedSection },
                        set: { if let section = $0 { appState.selectedSection = section } })
                    List(
                        SidebarSection.allCases,
                        selection: selection
                    ) { section in
                        Label(section.rawValue, systemImage: section.systemImage)
                    }
                    .listStyle(.sidebar)
                    .scrollContentBackground(.hidden)
                    .background(SidebarMaterial())
                    .frame(width: 200)
                    Divider()
                }
                Group {
                    switch appState.selectedSection {
                    case .learn: LearnView()
                    case .lab: LabView()
                    case .library: LibraryView()
                    case .survey: SurveyView()
                    case nil: Text("Select a section")
                    }
                }
                .frame(maxWidth: .infinity)
            }
        }
        // The hidden titlebar still reserves a top safe area; the bar owns
        // that strip (the round-12 "odd gap" was content sitting below it).
        .ignoresSafeArea(edges: .top)
        .background(WindowConfigurator())
        // The Lab's alert is presented from the section container, so an
        // auto-pause, a restore watchdog or a failed Open… is seen in
        // whichever section is up — not minutes later on the next Lab visit
        // (review F122/F183). The Survey keeps its own.
        .alert(
            "Turmites",
            isPresented: Binding(
                get: { lab.alertMessage != nil },
                set: { if !$0 { lab.alertMessage = nil } })
        ) {
            Button("OK", role: .cancel) {}
        } message: {
            Text(lab.alertMessage ?? "")
        }
        .onOpenURL { appState.openFile($0) }
        // A document dragged onto the window opens like a double-clicked
        // one (release-readiness review: the standard gesture showed the
        // no-drop cursor). A user drag grants access under the
        // user-selected-files entitlement, as the open panel does.
        .dropDestination(for: URL.self) { urls, _ in
            let documents = urls.filter {
                ["turmite", "turmitesurvey"].contains($0.pathExtension.lowercased())
            }
            for url in documents { appState.openFile(url) }
            return !documents.isEmpty
        }
    }

}

/// Matches the sidebars' chrome exactly (author spec: the bar's colour
/// should be the sidebars', identical on every palette).
private struct SidebarMaterial: NSViewRepresentable {
    func makeNSView(context: Context) -> NSVisualEffectView {
        let view = NSVisualEffectView()
        view.material = .sidebar
        view.blendingMode = .behindWindow
        view.state = .active
        return view
    }
    func updateNSView(_ view: NSVisualEffectView, context: Context) {}
}

/// The app's ONE top strip, drawn by the app: title + loaded model on the
/// left, the Lab's controls on the right, on sidebar chrome — identical
/// for every palette (round 11: an over-canvas transparent bar left
/// system controls illegible on light palettes). In the Lab it sits above
/// the canvas AND the manual inspector panel (LabView's VStack).
struct TopBar: View {
    @Environment(AppState.self) private var appState
    @Binding var sidebarShown: Bool

    var body: some View {
        @Bindable var session = appState.lab
        let inLab = appState.selectedSection == .lab
        return HStack(spacing: 12) {
            Button {
                sidebarShown.toggle()
            } label: {
                Image(systemName: "rectangle.leadinghalf.inset.filled")
            }
            .buttonStyle(.borderless)
            .foregroundStyle(.secondary)
            .help("Show or hide the sections sidebar")
            .accessibilityLabel("Show or hide the sections sidebar")

            VStack(alignment: .leading, spacing: 0) {
                Text(verbatim: "Turmites")
                    .font(.headline)
                // Always rendered so the bar's layout is IDENTICAL across
                // sections (author round 14) — the model line just hides
                // where it doesn't apply, its space reserved.
                Text(labSubtitle.isEmpty ? "—" : labSubtitle)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .opacity(inLab ? 1 : 0)
                    .accessibilityHidden(!inLab)
            }

            Spacer(minLength: 12)

            // The Lab controls stay in place in every section — disabled
            // outside the Lab (active ones would silently drive the Lab
            // from elsewhere; greyed-but-present is the macOS idiom and
            // keeps the arrangement constant, author round 14).
            Group {
                Picker("View", selection: $session.viewMode) {
                    ForEach(labToolbarModes) { mode in
                        Text(mode.title).tag(mode)
                    }
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .fixedSize()
                .padding(.horizontal, 8)
                .padding(.vertical, 4)
                .background(.ultraThinMaterial, in: Capsule())
                .overlay(Capsule().strokeBorder(.quaternary))
                .help("Symbols · Track · Truchet (rule strings) · Difference (comparison)")

                // Icon-only controls carry labels for VoiceOver (review
                // F198: it read the SF Symbol names), with the View tab's
                // singular/plural wording for colonies.
                let plural = session.stats.liveHeadCount != 1
                HStack(spacing: 10) {
                    Toggle(isOn: $session.pencilActive) {
                        Image(systemName: "pencil")
                    }
                    .disabled(session.comparisonActive)
                    .help(
                        session.comparisonActive
                            ? "Pencil: unavailable during a comparison (end it to draw)"
                            : "Pencil: click cycles a cell's symbol, drag paints (paused, at step 0)")
                    .accessibilityLabel("Pencil")

                    Toggle(isOn: $session.showHeads) {
                        Image(systemName: "location.north")
                    }
                    .help(plural ? "Show the heads" : "Show the head")
                    .accessibilityLabel(plural ? "Show the heads" : "Show the head")

                    Toggle(isOn: $session.followHead) {
                        Image(systemName: "scope")
                    }
                    .help(plural ? "Follow the heads" : "Follow the head")
                    .accessibilityLabel(plural ? "Follow the heads" : "Follow the head")

                    Button {
                        // The same fit as ⌘0: the inked extent, falling back
                        // to the track (review F185: the track box is one
                        // cell at step 0 of a pattern preset).
                        session.fitCurrentPattern()
                    } label: {
                        Image(systemName: "arrow.up.left.and.arrow.down.right")
                    }
                    .help("Fit the pattern")
                    .accessibilityLabel("Fit the pattern")

                    Button {
                        session.inspectorShown.toggle()
                    } label: {
                        Image(systemName: "sidebar.trailing")
                    }
                    .keyboardShortcut("i", modifiers: [.command, .option])
                    .help("Show or hide the inspector (⌥⌘I)")
                    .accessibilityLabel("Show or hide the inspector")
                }
                .toggleStyle(.button)
                .buttonStyle(.borderless)
                .padding(.horizontal, 10)
                .padding(.vertical, 6)
                .background(.ultraThinMaterial, in: Capsule())
                .overlay(Capsule().strokeBorder(.quaternary))
            }
            .disabled(!inLab)
            .opacity(inLab ? 1 : 0.5)
        }
        .padding(.leading, 78)  // the floating traffic lights' zone
        .padding(.trailing, 14)
        .padding(.vertical, 8)
        .frame(maxWidth: .infinity)
        .background(SidebarMaterial())
        .gesture(WindowDragGesture())
    }

    private var labSubtitle: String {
        let session = appState.lab
        return "\(session.experimentName) — \(session.ruleLabel)"
    }

    /// ONE source for the modes the canvas can draw (F299/F300).
    private var labToolbarModes: [CanvasViewMode] { appState.lab.availableViewModes }
}
