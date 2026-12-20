import AppKit
import SwiftUI
import TurmiteCore

/// The four sidebar sections (SPEC.md §3).
enum SidebarSection: String, CaseIterable, Identifiable, Hashable {
    case learn = "Learn"
    case lab = "Lab"
    case library = "Library"
    case survey = "Survey"

    var id: Self { self }

    var systemImage: String {
        switch self {
        case .learn: "book"
        case .lab: "flask"
        case .library: "books.vertical"
        case .survey: "tablecells"
        }
    }
}

/// App-wide state: sidebar selection and the Lab session (which persists
/// across sidebar switches).
@MainActor @Observable
final class AppState {
    var selectedSection: SidebarSection? = .lab
    /// The Learn section's current chapter (survives section switches).
    var learnChapter: Int = 1
    let lab = LabSession()
    let presets = PresetStore()
    let survey = SurveySession()
    /// §7.7 session restoration; keeps snapshotting for the life of the app.
    @ObservationIgnored private var autosaver: Autosaver?
    /// The Learn course and the Help reference, loaded once (review F212:
    /// a `@State` initial value re-read and re-parsed every chapter on
    /// each parent body pass).
    let learnStore = LearnStore()
    let helpStore = LearnStore(prefix: "help", numbers: 1...11)
    /// §7's Recents (review F196): the system list, mirrored here so the
    /// File menu re-renders when it changes.
    private(set) var recentDocuments: [URL] = NSDocumentController.shared.recentDocumentURLs
    /// How long an opened document may re-run toward its saved step before
    /// the opener stops and leaves Jump prefilled (Q29). Deliberate and
    /// cancellable (⌘.), unlike the autosave's silent 15 s at launch.
    static let documentReplayBudgetSeconds: Double = 60

    init() {
        survey.noteRecent = { [weak self] url in self?.noteRecentDocument(url) }
        // Testing switch (`-TurmitesTestingSession YES`): the UI suite runs
        // this same bundle, so without it every test launch restored the
        // author's own session — measuring whatever was last open — and its
        // snapshots overwrote the author's autosave (v3 review). A testing
        // session neither restores nor saves; it opens on the first-launch
        // world.
        if UserDefaults.standard.bool(forKey: "TurmitesTestingSession") {
            // Deterministic as well: Max speed whatever Settings' "Speed at
            // launch" says on this machine, and a document may be handed in
            // (`-TurmitesTestingDocument <base64 of a .turmite>`) so the
            // suite can measure a restored state, the configuration the
            // canvas tests exist for (v3 fix-layer review). Never a recent.
            lab.maxSpeed = true
            if let encoded = UserDefaults.standard.string(forKey: "TurmitesTestingDocument"),
                let data = Data(base64Encoded: encoded)
            {
                selectedSection = .lab
                openExperiment(data: data, url: nil)
            }
        } else {
            Autosaver.restore(into: self)
            let saver = Autosaver(appState: self)
            saver.start()
            autosaver = saver
        }
        // Testing switch, like `-TurmitesForceSoftwareRenderer`: press Play
        // once the restored world lands, so a headless launch can be
        // sampled mid-run (`-TurmitesAutoPlay YES`).
        if UserDefaults.standard.bool(forKey: "TurmitesAutoPlay") {
            Task { @MainActor [lab] in
                await lab.settleRebuild()
                lab.playPause()
            }
        }
    }

    func noteRecentDocument(_ url: URL) {
        NSDocumentController.shared.noteNewRecentDocumentURL(url)
        recentDocuments = NSDocumentController.shared.recentDocumentURLs
    }

    func clearRecentDocuments() {
        NSDocumentController.shared.clearRecentDocuments(nil)
        recentDocuments = []
    }

    /// Opens a declared document (§7, M8): .turmite experiments land in the
    /// Lab, .turmitesurvey results in the Survey — double-click, Open
    /// Recent and the URL handler all come here.
    func openFile(_ url: URL) {
        let accessing = url.startAccessingSecurityScopedResource()
        defer { if accessing { url.stopAccessingSecurityScopedResource() } }
        // Switch to the target section FIRST — before the read, too (review
        // F183): the Survey presents its own alert only while it is up, and
        // the Lab's now shows from every section.
        let isSurvey = url.pathExtension.lowercased() == "turmitesurvey"
        selectedSection = isSurvey ? .survey : .lab
        guard let data = try? Data(contentsOf: url) else {
            let message = String(localized: "\(url.lastPathComponent) could not be read.")
            if isSurvey {
                survey.alertMessage = message
            } else {
                lab.alertMessage = message
            }
            return
        }
        openData(data, url: url)
    }

    nonisolated static func isSurvey(_ data: Data, extension suffix: String) -> Bool {
        if suffix.lowercased() == "turmitesurvey" { return true }
        guard suffix.lowercased() == "json" else { return false }
        struct SurveyHeader: Decodable { let scope: SurveyScope }
        return (try? JSONDecoder().decode(SurveyHeader.self, from: data)) != nil
    }

    func openData(_ data: Data, url: URL) {
        if Self.isSurvey(data, extension: url.pathExtension) {
            selectedSection = .survey
            survey.load(documentData: data, url: url)
        } else {
            selectedSection = .lab
            openExperiment(data: data, url: url)
        }
    }

    /// A `.turmite` document's bytes into the Lab: load it, note the recent
    /// (when it came from a file), then finish — its saved state installs
    /// at once, or the Lab re-runs to the saved step under the budget (Q29).
    func openExperiment(data: Data, url: URL?) {
        do {
            let document = try ExperimentDocument.decode(from: data)
            guard lab.load(document: document) else { return }
            if let url { noteRecentDocument(url) }
            lab.finishOpening(
                step: document.step, hasState: document.state != nil,
                expectedDigest: document.digestValue,
                budgetSeconds: Self.documentReplayBudgetSeconds, source: .document)
        } catch {
            lab.alertMessage = String(localized: "Not a readable .turmite document: \(String(describing: error))")
        }
    }
}
