import Foundation
import Testing
import TurmiteCore

@Suite struct SymbolColourTests {
    private let blue = SymbolColour(index: 1, red: 0, green: 114, blue: 178)
    private let paper = SymbolColour(index: 0, red: 230, green: 250, blue: 255)

    @Test func colourlessDocumentsStillWriteV3() throws {
        let doc = ExperimentDocument(name: "Auto", rule: "RL", createdAt: .distantPast)
        let data = try doc.encoded()
        #expect(doc.formatVersion == 3)
        #expect(!String(decoding: data, as: UTF8.self).contains("symbolColours"))
        #expect(try ExperimentDocument.decode(from: data).symbolColours == nil)
    }

    @Test func portablePaletteLeavesMachineAndNotesIntact() throws {
        let date = Date(timeIntervalSince1970: 1_750_000_000)
        let auto = ExperimentDocument(name: "Test", rule: "RL", palette: "Terminal", notes: "abc",
            step: 10, digest: "0123456789abcdef", state: Data([1, 2, 3]), createdAt: date)
        let custom = ExperimentDocument(name: auto.name, rule: auto.rule, palette: auto.palette,
            symbolColours: [blue, paper], notes: auto.notes, step: auto.step,
            digest: auto.digest, state: auto.state, createdAt: date)
        let opened = try ExperimentDocument.decode(from: custom.encoded())
        #expect(opened == custom)
        #expect(opened.formatVersion == 4)
        #expect(opened.symbolColours == [paper, blue])
        #expect(opened.automaticPaletteCopy() == auto)
        #expect(try opened.machineRule() == auto.machineRule())
    }

    @Test func malformedColoursAreIsolated() throws {
        let doc = ExperimentDocument(name: "RL", rule: "RL", symbolColours: [blue],
            notes: "preserve", step: 42, createdAt: Date())
        var object = try #require(JSONSerialization.jsonObject(with: doc.encoded()) as? [String: Any])
        let list = try #require(object["symbolColours"] as? [[String: Int]])
        let invalid: [Any] = [list[0], "red", list[0], ["index": 0, "red": 300, "green": 0, "blue": 1],
            ["index": 2, "red": 1, "green": 2, "blue": 3], NSNull()]
        object["symbolColours"] = invalid
        let recovered = try ExperimentDocument.decode(from: JSONSerialization.data(withJSONObject: object))
        #expect(recovered.symbolColours == [blue] && recovered.ignoredInvalidColours)
        #expect(recovered.notes == doc.notes && recovered.step == 42)
        object["symbolColours"] = Array(repeating: list[0], count: 257)
        let capped = try ExperimentDocument.decode(from: JSONSerialization.data(withJSONObject: object))
        #expect(capped.ignoredInvalidColours && capped.symbolColours == nil)
    }

    @Test(arguments: [1, 2, 4, 52, 53, 256])
    func everyIndexRoundTrips(count: Int) throws {
        let word = String(repeating: "R", count: count)
        let colours = (0..<count).map { SymbolColour(index: UInt8($0), red: UInt8($0), green: 0, blue: 255) }
        let doc = ExperimentDocument(name: "All", rule: word, symbolColours: colours, createdAt: Date())
        #expect(try ExperimentDocument.decode(from: doc.encoded()).symbolColours == colours)
    }
}
