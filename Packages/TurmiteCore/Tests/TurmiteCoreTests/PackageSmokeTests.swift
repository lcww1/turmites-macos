import Testing
@testable import TurmiteCore

@Suite struct PackageSmokeTests {
    @Test func packageLinksAndRuns() {
        #expect(TurmiteCoreInfo.version.hasPrefix("0."))
    }
}
