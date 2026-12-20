/// A live machine head — SPEC.md §4.1.
public struct Head: Hashable, Codable, Sendable {
    /// Creation-ordered, stable. Initial heads take 0, 1, … in list order;
    /// spawned heads continue the sequence in deterministic parent order.
    public var id: UInt32
    public var position: CellCoord
    public var direction: Direction
    /// 1-based head state.
    public var state: UInt8

    public init(id: UInt32, position: CellCoord, direction: Direction, state: UInt8) {
        self.id = id
        self.position = position
        self.direction = direction
        self.state = state
    }

    /// The default initial head (SPEC.md §2.5): at (0,0), facing North, state 1.
    public static let initial = Head(
        id: 0, position: CellCoord(x: 0, y: 0), direction: .north, state: 1)
}
