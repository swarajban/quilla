import Foundation
import Observation

@MainActor @Observable
final class RecordingRequest {
    enum Destination { case confirm, setup }

    static let shared = RecordingRequest()
    private(set) var issuedAt: ContinuousClock.Instant?

    func request(now: ContinuousClock.Instant = .now) {
        issuedAt = now
    }

    func take(active: Bool, ready: Bool, busy: Bool, hasKey: Bool,
              now: ContinuousClock.Instant = .now) -> Destination? {
        guard let issuedAt, active, ready else { return nil }
        self.issuedAt = nil
        guard !busy, issuedAt.duration(to: now) < .seconds(15) else { return nil }
        return hasKey ? .confirm : .setup
    }
}
