/// The rule table packed for the inner loop (SPEC.md §10: flat packed table,
/// no ARC or witness lookups). One UInt64 per (state, symbol) entry:
///
///     bits 0–1   turn delta (t of §2.5)
///     bit  2     halt
///     bit  3     undefined
///     bits 8–15  write symbol
///     bits 16–23 next state (1-based)
///     bit  24    has spawn
///     bits 25–26 spawn turn delta
///     bits 32–39 spawn state (1-based)
struct CompiledRule {
    static let haltBit: UInt64 = 1 << 2
    static let undefinedBit: UInt64 = 1 << 3
    static let spawnBit: UInt64 = 1 << 24
    /// Any bit that forces the general path / halts: halt, undefined, spawn.
    static let specialMask: UInt64 = haltBit | undefinedBit | spawnBit

    let stateCount: Int
    let symbolCount: Int
    let entries: [UInt64]

    init(_ rule: MachineRule) {
        stateCount = rule.stateCount
        symbolCount = rule.symbolCount
        entries = rule.table.map { entry in
            switch entry.action {
            case .halt:
                return Self.haltBit
            case .undefined:
                return Self.undefinedBit
            case .turn(let turn):
                var packed = UInt64(turn.rawValue)
                packed |= UInt64(entry.writeSymbol) << 8
                packed |= UInt64(entry.nextState) << 16
                if let spawn = entry.spawn {
                    packed |= Self.spawnBit
                    packed |= UInt64(spawn.turn.rawValue) << 25
                    packed |= UInt64(spawn.state) << 32
                }
                return packed
            }
        }
    }

    @inline(__always)
    func entry(stateBase: Int, symbol: UInt8) -> UInt64 {
        entries[stateBase + Int(symbol)]
    }

    @inline(__always)
    static func turnDelta(_ e: UInt64) -> UInt8 { UInt8(e & 3) }
    @inline(__always)
    static func writeSymbol(_ e: UInt64) -> UInt8 { UInt8((e >> 8) & 0xFF) }
    @inline(__always)
    static func nextState(_ e: UInt64) -> UInt8 { UInt8((e >> 16) & 0xFF) }
    @inline(__always)
    static func spawnTurnDelta(_ e: UInt64) -> UInt8 { UInt8((e >> 25) & 3) }
    @inline(__always)
    static func spawnState(_ e: UInt64) -> UInt8 { UInt8((e >> 32) & 0xFF) }
}
