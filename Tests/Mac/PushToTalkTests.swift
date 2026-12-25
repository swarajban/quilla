import Foundation
import Testing
@testable import quill

private let right = PushToTalkKey.anyOption | PushToTalkKey.rightOption
private let left = PushToTalkKey.anyOption | PushToTalkKey.leftOption
private let both = right | PushToTalkKey.leftOption
private let none: UInt64 = 0x100
private let unsided = PushToTalkKey.anyOption

@Test func rightOptionNeverEndsRecordingWithNoKeyHeld() {
    typealias Edge = PushToTalkKey.Edge
    func run(_ steps: [UInt64?]) -> (edges: [Edge], down: Bool) {
        var key = PushToTalkKey()
        let edges = steps.compactMap { $0.map { key.flagsChanged($0) } ?? key.forceUp() }
        return (edges, key.down)
    }
    // Ordinary hold.
    #expect(run([right, none]).edges == [.press, .release])
    // The tap times out mid-hold (nil = forced up), then the real release arrives.
    var result = run([right, nil, none])
    #expect(result.edges == [.press, .release] && !result.down)
    // The release is lost; the next press and release must still end released.
    result = run([right, right, none])
    #expect(result.edges == [.press, .release] && !result.down)
    // The press is lost: a bare release starts nothing.
    result = run([none])
    #expect(result.edges.isEmpty && !result.down)
    // Left option held throughout does not hide right option's release.
    result = run([left, both, left, none])
    #expect(result.edges == [.press, .release] && !result.down)
    // Left option alone never starts dictation.
    #expect(run([left]).edges.isEmpty)
    // A forced release with nothing held is silent.
    #expect(run([nil, nil]).edges.isEmpty)
    // Keyboards that report no per-side bit keep working: one event per edge,
    // and "no option key at all" is always a release.
    result = run([unsided, none, unsided, nil, none])
    #expect(result.edges == [.press, .release, .press, .release] && !result.down)
    result = run([unsided, unsided, none])
    #expect(result.edges == [.press, .release] && !result.down)
}
