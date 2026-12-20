/// SplitMix64 — the engine's only randomness source (SPEC.md §4.3:
/// "Random initial conditions take an explicit SplitMix64 seed stored in the
/// experiment file"; determinism is absolute).
/// See Sebastiano Vigna's 2015 public-domain reference implementation
/// at https://prng.di.unimi.it/splitmix.c
public struct SplitMix64: RandomNumberGenerator, Sendable, Hashable, Codable {
    public private(set) var state: UInt64

    public init(seed: UInt64) {
        state = seed
    }

    public mutating func next() -> UInt64 {
        state &+= 0x9E37_79B9_7F4A_7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
        z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
        return z ^ (z >> 31)
    }
}
