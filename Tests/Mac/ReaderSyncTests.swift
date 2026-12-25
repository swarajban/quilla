import Foundation
import Testing
@testable import quill

@Test func readerSyncStatusComesFromTheReceiptAndNothingElse() throws {
    let fixture = try Fixtures()
    defer { fixture.clean() }
    let dir = try fixture.add("Courtyard cinema planning")
    let receipt = dir.appendingPathComponent("library-sync.json")
    func write(_ json: String) throws { try Data(json.utf8).write(to: receipt) }
    #expect(ReaderSync.read(dir) == nil)
    try write(#"{"revision":"5B0C6C63-5F0B-4E0E-9A39-0B8A2B6C7D10","state":"synced"}"#)
    #expect(ReaderSync.read(dir) == .synced)
    try write(#"{"revision":"5B0C6C63-5F0B-4E0E-9A39-0B8A2B6C7D10","state":"pending"}"#)
    #expect(ReaderSync.read(dir) == .pending)
    try write(#"{"state":"pending","failure":"library returned HTTP 503\n"}"#)
    #expect(ReaderSync.read(dir) == .waiting("library returned HTTP 503"))
    #expect(ReaderSync.read(dir)?.detail == "library returned HTTP 503. The meeting is safe on this Mac.")
    #expect(ReaderSync.Status.pending.detail == "This meeting hasn’t synced to your Quilla library yet.")
    try write(#"{"state":"pending","failure":"  "}"#)
    #expect(ReaderSync.read(dir) == .pending)
    for quiet in [#"{"state":"empty"}"#, #"{"state":"uploading"}"#, #"{"state":7}"#, "[]", "not json", ""] {
        try write(quiet)
        #expect(ReaderSync.read(dir) == nil)
    }
    let before = try FileManager.default.contentsOfDirectory(atPath: dir.path).sorted()
    _ = ReaderSync.read(dir)
    let after = try FileManager.default.contentsOfDirectory(atPath: dir.path).sorted()
    #expect(after == before)
}
