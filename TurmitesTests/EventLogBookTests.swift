import Testing
import TurmiteCore
@testable import TurmitesLogic

/// The Lab's event log book (fix phase Batch 4, review F290): key-set dedup,
/// a bounded ring trimmed per batch, notes never deduplicated and carried
/// as `LogNote`s.
@Suite struct EventLogBookTests {
    private func event(_ step: UInt64, _ text: String = "A highway detected") -> EventLogBook.Described {
        EventLogBook.Described(step: step, icon: "road.lanes", text: text)
    }

    @Test func duplicateEventsLogOnce() {
        var book = EventLogBook()
        book.append([event(10), event(10), event(11)], fromTwin: false)
        book.append([event(10)], fromTwin: false)
        book.append([event(10)], fromTwin: true)  // the twin's own row
        #expect(book.entries.map(\.step) == [10, 11, 10])
        #expect(book.entries.map(\.fromTwin) == [false, false, true])
        #expect(book.entries.map(\.id) == [0, 1, 2], "ids are session-global and never reused")
    }

    @Test func notesAreNeverDeduplicated() {
        var book = EventLogBook()
        book.addNote(step: 5, text: "here")
        book.addNote(step: 5, text: "here")
        #expect(book.entries.count == 2)
        #expect(book.entries.allSatisfy { $0.isNote })
        #expect(book.notes == [LogNote(step: 5, text: "here"), LogNote(step: 5, text: "here")])
    }

    @Test func ringTrimsPerBatchAndForgetsTrimmedKeys() {
        var book = EventLogBook()
        book.append((0..<3_000).map { event(UInt64($0)) }, fromTwin: false)
        #expect(book.entries.count == 3_000 && book.trimmed == 0)
        book.append((3_000..<5_000).map { event(UInt64($0)) }, fromTwin: false)
        #expect(book.entries.count == EventLogBook.capacity)
        #expect(book.trimmed == 5_000 - EventLogBook.capacity)
        #expect(book.entries.first?.step == UInt64(5_000 - EventLogBook.capacity))
        // A trimmed event is no longer "already logged": it may return.
        book.append([event(0)], fromTwin: false)
        #expect(book.entries.last?.step == 0)
        #expect(book.trimmed == 5_000 - EventLogBook.capacity + 1)
    }

    @Test func oversizedBatchKeepsItsNewestRows() {
        var book = EventLogBook()
        book.addNote(step: 1, text: "old note")
        book.append((0..<100_000).map { event(UInt64($0)) }, fromTwin: false)
        #expect(book.entries.count == EventLogBook.capacity + 1)
        #expect(book.entries[1].step == UInt64(100_000 - EventLogBook.capacity))
        #expect(book.entries.last?.step == 99_999)
        #expect(book.trimmed == 100_000 - EventLogBook.capacity)
        #expect(book.notes == [LogNote(step: 1, text: "old note")])
    }

    @Test func notesSeedAndClear() {
        var book = EventLogBook()
        book.seed(notes: [LogNote(step: 11_264, text: "highway starts here"), LogNote(step: 0, text: "start")])
        #expect(book.notes.map(\.step) == [11_264, 0])
        book.append([event(3)], fromTwin: false)
        #expect(book.entries.count == 3)
        book.removeAll()
        #expect(book.entries.isEmpty && book.trimmed == 0)
        book.append([event(3)], fromTwin: false)
        #expect(book.entries.count == 1, "removeAll forgets the keys too")
    }
}
