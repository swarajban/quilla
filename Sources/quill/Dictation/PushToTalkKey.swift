import Foundation

/// Whether right option is held, decided from each key event's own modifier
/// flags instead of counting edges. A counted toggle inverts after one lost
/// or doubled event (the event tap timing out mid-hold, Secure Input eating
/// the release) and then records with no key held.
struct PushToTalkKey: Equatable, Sendable {
    enum Edge: Equatable, Sendable { case press, release }

    /// `CGEventFlags.maskAlternate`: either option key.
    static let anyOption: UInt64 = 0x80000
    /// Device-specific bits (NX_DEVICELALTKEYMASK, NX_DEVICERALTKEYMASK).
    static let leftOption: UInt64 = 0x20
    static let rightOption: UInt64 = 0x40

    private(set) var down = false

    /// A flagsChanged event for the right option key arrived with `flags`.
    mutating func flagsChanged(_ flags: UInt64) -> Edge? {
        let held: Bool
        if flags & Self.anyOption == 0 {
            held = false
        } else if flags & Self.rightOption != 0 {
            held = true
        } else if flags & Self.leftOption != 0 {
            // Only left option is down: this event was right option's release.
            held = false
        } else {
            // A keyboard that reports no per-side bits: one event per edge.
            held = !down
        }
        return set(held)
    }

    /// The key is treated as released without a physical release: the tap
    /// died, the capture hit its time limit, or dictation is shutting down.
    mutating func forceUp() -> Edge? {
        set(false)
    }

    private mutating func set(_ held: Bool) -> Edge? {
        guard held != down else { return nil }
        down = held
        return held ? .press : .release
    }
}
