import Foundation
import Synchronization

/// The loudest recent sample on one audio track, shared between the realtime
/// capture callback (which only raises one atomic) and the interface.
final class AudioLevel: Sendable {
    private let peak = Atomic<UInt32>(0)

    /// Called from the capture callback: no locks, no allocation.
    func note(peak value: Float) {
        guard value > 0, value.isFinite else { return }
        // Bit patterns of non-negative floats order like the floats themselves.
        peak.max(min(value, 1).bitPattern, ordering: .relaxed)
    }

    /// The loudest sample since the last call, 0…1, then starts over.
    func take() -> Float {
        Float(bitPattern: peak.exchange(0, ordering: .relaxed))
    }
}

/// Turns raw peaks into a steady meter: decibels mapped to 0…1, rising at
/// once and falling back gradually so brief sounds stay visible.
struct LevelMeter: Equatable, Sendable {
    static let floor: Float = -54
    private(set) var value: Float = 0

    static func fraction(peak: Float) -> Float {
        guard peak > 0 else { return 0 }
        return max(0, min(1, 1 - 20 * log10(peak) / floor))
    }

    mutating func update(peak: Float, falling: Float = 0.12) {
        value = max(Self.fraction(peak: peak), value - falling)
    }
}
