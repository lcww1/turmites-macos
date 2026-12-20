import Testing

@testable import TurmiteCore

/// White-box pins on detector internals that the black-box suites cannot
/// reach (adversarial review, session 5).
struct DetectorInternalsTests {
    /// A pooled ring taken by a new head (after a halt, a spawn, or a
    /// rewind) must not inherit another head's — or the pre-rewind —
    /// Q20 retraction history. `reset` is the only clearing point.
    @Test func ringResetClearsRetractionHistory() {
        let ring = DetectorSuite.HeadRing(capacity: 64)
        ring.append(DetectorSuite.Pose(x: 1, y: 2, direction: 0, state: 1))
        ring.retractions[4] = 3
        ring.retractions[58] = 1
        ring.detection = HighwayReadout(period: 4, drift: CellCoord(x: 2, y: 0), detectedAtStep: 10)
        ring.announcedHead = 7
        ring.reset(owner: 9, afterStep: 100)
        #expect(ring.retractions.isEmpty)
        #expect(ring.detection == nil)
        #expect(ring.announcedHead == nil)
        #expect(ring.ownerID == 9)
        #expect(ring.count == 0)
        #expect(ring.nextScanStep == 128, "scans stay aligned to the absolute cadence")
    }
}
