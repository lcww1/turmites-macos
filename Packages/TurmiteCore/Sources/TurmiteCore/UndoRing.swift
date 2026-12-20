/// A fixed-order deque that evicts from the front, stored as a chain of
/// fixed-size blocks so that growth never copies: the previous doubling
/// buffer re-copied the whole ring at 1M, 2M, 4M, 8M and 16M records —
/// 20, 30, 50, 95 and ~200 ms stalls at Max for every non-reversible rule
/// (all of M6's table turmites; author report). Blocks are 64K entries;
/// a block emptied from the front is kept for reuse, so a full ring at
/// steady state allocates nothing.
struct CircularBuffer<Element> {
    private static var blockSize: Int { 1 << 16 }
    private var blocks: [[Element?]] = []
    private var spare: [Element?]?
    /// Index of the first live element within `blocks[0]`.
    private var start = 0
    private(set) var count = 0

    init() {}

    var isEmpty: Bool { count == 0 }

    private func locate(_ logical: Int) -> (block: Int, slot: Int) {
        let absolute = start + logical
        return (absolute / Self.blockSize, absolute % Self.blockSize)
    }

    mutating func append(_ element: Element) {
        let (block, slot) = locate(count)
        if block == blocks.count {
            if let reused = spare {
                blocks.append(reused)
                spare = nil
            } else {
                blocks.append([Element?](repeating: nil, count: Self.blockSize))
            }
        }
        blocks[block][slot] = element
        count += 1
    }

    mutating func removeFirst() -> Element {
        precondition(count > 0)
        let element = blocks[0][start]!
        blocks[0][start] = nil
        start += 1
        count -= 1
        if start == Self.blockSize {
            // The front block is spent: recycle it (its slots are all nil).
            spare = blocks.removeFirst()
            start = 0
        } else if count == 0 {
            start = 0
        }
        return element
    }

    mutating func removeLast() -> Element {
        precondition(count > 0)
        let (block, slot) = locate(count - 1)
        let element = blocks[block][slot]!
        blocks[block][slot] = nil
        count -= 1
        if count == 0 { start = 0 }
        return element
    }

    var last: Element? {
        guard count > 0 else { return nil }
        let (block, slot) = locate(count - 1)
        return blocks[block][slot]
    }
}

/// The undo record of one general-path step (§4.4: "per step record the write
/// set (≤ heads) + head deltas + spawn/halt events").
final class GeneralStepRecord {
    /// Heads removed this step, in creation order, with their full pre-step
    /// pose.
    var haltedHeads: [Head] = []
    /// (direction, state) before the step for each surviving head, in the
    /// post-step heads order (spawns excluded). Positions are recovered by
    /// un-moving one cell against the post-step direction.
    var survivorPrev: [(direction: UInt8, state: UInt8)] = []
    /// Applied writes with the symbol they replaced.
    var writes: [(cell: CellCoord, oldSymbol: UInt8)] = []
    /// Track bits newly set this step.
    var trackMarks: [CellCoord] = []
    /// Heads appended at the tail by spawns this step.
    var spawnedCount = 0
    /// The head-cap episode latch before this step (restored by undo so a
    /// replay announces exactly what the first pass announced — F001).
    var capAnnouncedBefore = false
    /// Approximate heap bytes of this record, fixed when it is appended
    /// (review F013): the object plus each non-empty array's header and
    /// malloc-rounded payload — a 2-head colony record measures ~230 B.
    private(set) var bytes = 0

    var cost: Int { max(1, survivorPrev.count + haltedHeads.count + spawnedCount) }

    func measure() {
        func array(_ count: Int, _ stride: Int) -> Int {
            count == 0 ? 0 : 32 + ((count * stride + 15) & ~15)
        }
        bytes = 64 + array(haltedHeads.count, 16) + array(survivorPrev.count, 2)
            + array(writes.count, 12) + array(trackMarks.count, 8)
    }
}

/// One recorded step: a packed fast-path record or a general record.
enum StepRecord {
    /// Packed single-head record:
    /// bits 0–1 previous direction, 2–9 previous state, 10–17 old symbol,
    /// bit 18 wrote, bit 19 newly marked track.
    case fast(UInt32)
    case general(GeneralStepRecord)

    var cost: Int {
        switch self {
        case .fast: 1
        case .general(let record): record.cost
        }
    }

    /// Bytes this record holds: its 8-byte ring slot plus, for a general
    /// record, the object measured at append time.
    var bytes: Int {
        switch self {
        case .fast: 8
        case .general(let record): 8 + record.bytes
        }
    }
}

/// The undo ring (§4.4): bounded history of step records, evicting oldest.
/// Capacity is counted in single-head-equivalent entries (default 2²⁴) AND
/// in bytes (default 512 MB, review F013): general-path records are
/// hundreds of bytes each, so a cost-only cap let a 2-head colony hide
/// ~2 GB of history from the §7.8 policy. Step-back beyond the retained
/// history politely refuses.
struct UndoRing {
    private var records = CircularBuffer<StepRecord>()
    private(set) var totalCost = 0
    private(set) var totalBytes = 0
    let capacity: Int
    let byteBudget: Int

    init(capacity: Int, byteBudget: Int = 512 << 20) {
        self.capacity = max(1, capacity)
        self.byteBudget = max(1, byteBudget)
    }

    var stepsHeld: Int { records.count }

    mutating func append(_ record: StepRecord) {
        records.append(record)
        totalCost += record.cost
        totalBytes += record.bytes
        while totalCost > capacity || totalBytes > byteBudget, records.count > 1 {
            let evicted = records.removeFirst()
            totalCost -= evicted.cost
            totalBytes -= evicted.bytes
        }
    }

    mutating func popLast() -> StepRecord? {
        guard !records.isEmpty else { return nil }
        let record = records.removeLast()
        totalCost -= record.cost
        totalBytes -= record.bytes
        return record
    }

    static func packFast(
        previousDirection: UInt8, previousState: UInt8, oldSymbol: UInt8,
        wrote: Bool, newlyMarked: Bool
    ) -> UInt32 {
        var packed = UInt32(previousDirection & 3)
        packed |= UInt32(previousState) << 2
        packed |= UInt32(oldSymbol) << 10
        if wrote { packed |= 1 << 18 }
        if newlyMarked { packed |= 1 << 19 }
        return packed
    }
}
