import TurmiteCore

/// The Lab's event log (SPEC.md §6.4): engine and detector events, twin
/// events and user notes in arrival order. One row per distinct (step,
/// text, twin) event however often a time-reversal round trip re-fires it
/// — the dedup is a key set, O(1) per event — and the book is bounded to
/// its newest `capacity` rows at every append, so one pull delivering 10⁵
/// events costs O(N), never O(N²) on the main actor (review F290: the old
/// per-event linear scan over a 4,096-row array made a cap-event flood
/// fatal). User notes are never deduplicated and travel with the document
/// (F194/F293).
struct EventLogBook: Equatable {
    struct Entry: Identifiable, Equatable, Sendable {
        let id: Int
        let step: UInt64
        let icon: String
        let text: String
        let fromTwin: Bool
        let isNote: Bool
    }

    /// One event the engine described, before dedup.
    struct Described {
        let step: UInt64
        let icon: String
        let text: String
    }

    static let capacity = 4_096

    private var events: [Entry] = []
    private var authored: [Entry] = []
    /// Limit new notes explicitly. Never lose an imported note or let
    /// detector traffic evict a note from the document.
    static let noteLimit = 4_096
    var canAddNote: Bool { authored.count < Self.noteLimit }
    var entries: [Entry] {
        if authored.isEmpty { return events }
        if events.isEmpty { return authored }
        // IDs preserve arrival order, even across rewinds to earlier steps.
        var combined: [Entry] = []
        combined.reserveCapacity(events.count + authored.count)
        var i = 0
        for event in events {
            while i < authored.count, authored[i].id < event.id {
                combined.append(authored[i])
                i += 1
            }
            combined.append(event)
        }
        combined.append(contentsOf: authored[i...])
        return combined
    }
    /// Rows the ring actually dropped (the export's honesty line; ids are
    /// session-global, so `entries.first?.id` is not a trim count).
    private(set) var trimmed = 0
    private var nextID = 0
    private var keys: Set<Key> = []

    private struct Key: Hashable {
        let step: UInt64
        let text: String
        let fromTwin: Bool
    }

    /// Appends a pull's events, skipping ones already logged, and trims once.
    mutating func append(_ batch: [Described], fromTwin: Bool) {
        guard !batch.isEmpty else { return }
        var fresh: [Entry] = []
        fresh.reserveCapacity(min(batch.count, Self.capacity))
        for event in batch {
            let key = Key(step: event.step, text: event.text, fromTwin: fromTwin)
            guard keys.insert(key).inserted else { continue }
            fresh.append(
                Entry(
                    id: nextID, step: event.step, icon: event.icon, text: event.text,
                    fromTwin: fromTwin, isNote: false))
            nextID += 1
        }
        guard !fresh.isEmpty else { return }
        if fresh.count >= Self.capacity {
            // The batch alone fills the book: everything older goes.
            let dropped = events.count + fresh.count - Self.capacity
            forget(events)
            forget(fresh.prefix(fresh.count - Self.capacity))
            events = Array(fresh.suffix(Self.capacity))
            trimmed += dropped
            return
        }
        events.append(contentsOf: fresh)
        trim()
    }

    /// §6.4: a user note at `step` (never deduplicated).
    mutating func addNote(step: UInt64, text: String) {
        authored.append(
            Entry(id: nextID, step: step, icon: "note.text", text: text, fromTwin: false, isNote: true))
        nextID += 1
    }

    /// The notes as they travel in an experiment document, in log order.
    var notes: [LogNote] {
        authored.map { LogNote(step: $0.step, text: $0.text) }
    }

    /// Re-seeds notes from a document or an autosave (after a rebuild
    /// cleared the book), in their recorded order.
    mutating func seed(notes: [LogNote]) {
        for note in notes {
            addNote(step: note.step, text: note.text)
        }
    }

    mutating func removeAll() {
        events.removeAll()
        authored.removeAll()
        keys.removeAll()
        trimmed = 0
    }

    private mutating func trim() {
        let excess = events.count - Self.capacity
        guard excess > 0 else { return }
        forget(events.prefix(excess))
        events.removeFirst(excess)
        trimmed += excess
    }

    private mutating func forget<S: Sequence>(_ dropped: S) where S.Element == Entry {
        for entry in dropped where !entry.isNote {
            keys.remove(Key(step: entry.step, text: entry.text, fromTwin: entry.fromTwin))
        }
    }
}
