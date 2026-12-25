import Testing
@testable import QuillaCore

@Test @MainActor func shortcutWaitsForUnlockAndSetupAndNeverAutoStarts() {
    let request = RecordingRequest()
    request.request()
    #expect(request.take(active: false, ready: true, busy: false, hasKey: true) == nil)
    #expect(request.take(active: true, ready: false, busy: false, hasKey: false) == nil)
    #expect(request.take(active: true, ready: true, busy: false, hasKey: true) == .confirm)
    #expect(request.take(active: true, ready: true, busy: false, hasKey: true) == nil)
    request.request()
    #expect(request.take(active: true, ready: true, busy: false, hasKey: false) == .setup)
    #expect(request.take(active: true, ready: true, busy: false, hasKey: true) == nil)
}

@Test @MainActor func staleOrBusyRecordingRequestsDoNotFireLater() {
    let request = RecordingRequest()
    let start = ContinuousClock.now
    request.request(now: start)
    #expect(request.take(active: true, ready: true, busy: true, hasKey: true, now: start) == nil)
    #expect(request.issuedAt == nil)
    request.request(now: start)
    #expect(request.take(active: true, ready: true, busy: false, hasKey: true,
                         now: start.advanced(by: .seconds(15))) == nil)
    #expect(request.issuedAt == nil)
}
