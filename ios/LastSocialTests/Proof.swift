import Foundation
import XCTest
@testable import LastSocial

/// Simulator proof. The recovery phrase is written to one file and never printed.
final class ProofTests: XCTestCase {
    func testSetupPhone() throws {
        let session = PhoneSession()
        var words = try session.openNewPhone()
        try writeHandoff(words)
        words.removeAll(keepingCapacity: false)
        let setup = try session.confirmAndFinish()
        let report = setup.report
        XCTAssertEqual(report.role, "setup")
        XCTAssertTrue(report.nodeOpened)
        XCTAssertTrue(report.phraseConfirmed)
        XCTAssertEqual(report.phraseWordCount, 24)
        XCTAssertTrue(report.familyDatabase)
        XCTAssertTrue(report.friendsDatabase)
        XCTAssertTrue(report.photoWritten)
        XCTAssertFalse(report.thumbnailExif)
        XCTAssertTrue(report.photoRecordOmitsGPS)
        XCTAssertEqual(report.photoKey, report.photoSHA256)
        XCTAssertEqual(report.originalSHA256, report.photoSHA256)
        XCTAssertEqual(report.photoSHA256.count, 64)
        XCTAssertGreaterThan(report.thumbnailBytes, 0)
        XCTAssertLessThanOrEqual(report.thumbnailBytes, 64 * 1024)
        XCTAssertEqual(report.deviceId.count, 64)
        XCTAssertTrue(report.deviceIdExcludedFromBackup)
        XCTAssertEqual(report.identityKeyBytes, 32)
        XCTAssertEqual(report.feed.count, 1)
        XCTAssertEqual(report.feed.first?.postId, report.postId)
        XCTAssertEqual(setup.imageJPEG.count, report.thumbnailBytes)
        let decoded = try readProof()
        XCTAssertEqual(decoded.familyId, report.familyId)
        XCTAssertEqual(decoded.deviceId, report.deviceId)
        XCTAssertEqual(decoded.photoSHA256, report.photoSHA256)
        print("LAST_SOCIAL_PROOF setup")
    }

    func testRestoredPhone() throws {
        let words = try loadPhrase()
        var held = words
        defer { held.removeAll(keepingCapacity: false) }
        print("LAST_SOCIAL_PROOF restore-start")
        let setup = try PhoneSession().restore(phrase: held)
        held.removeAll(keepingCapacity: false)
        let report = setup.report
        XCTAssertEqual(report.role, "restore")
        XCTAssertTrue(report.nodeOpened)
        XCTAssertEqual(report.phraseWordCount, 0)
        XCTAssertFalse(report.phraseConfirmed)
        XCTAssertTrue(report.familyDatabase)
        XCTAssertTrue(report.friendsDatabase)
        XCTAssertTrue(report.photoWritten)
        XCTAssertFalse(report.thumbnailExif)
        XCTAssertTrue(report.photoRecordOmitsGPS)
        XCTAssertEqual(report.originalSHA256, report.photoKey)
        XCTAssertEqual(report.photoKey.count, 64)
        XCTAssertGreaterThan(report.thumbnailBytes, 0)
        XCTAssertLessThanOrEqual(report.thumbnailBytes, 64 * 1024)
        XCTAssertEqual(report.deviceId.count, 64)
        XCTAssertTrue(report.deviceIdExcludedFromBackup)
        XCTAssertEqual(report.feed.count, 1)
        XCTAssertEqual(setup.imageJPEG.count, report.thumbnailBytes)
        let decoded = try readProof()
        XCTAssertEqual(decoded.deviceId, report.deviceId)
        XCTAssertEqual(decoded.originalSHA256, report.originalSHA256)
        print("LAST_SOCIAL_PROOF restore")
    }

    /// Scan the code `lastdb pair qr` printed on the host. The code is a
    /// secret: it arrives in one file, which this test wipes as it reads it.
    func testPairedPhone() throws {
        let url = try PhoneSession.supportRoot().appendingPathComponent("pair-qr-handoff")
        let data = try Data(contentsOf: url)
        try wipe(url, count: data.count)
        guard var code = String(data: data, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines),
              !code.isEmpty else {
            throw PhoneError("the pairing code was empty")
        }
        defer { code.removeAll(keepingCapacity: false) }
        print("LAST_SOCIAL_PROOF pair-start")
        let setup = try PhoneSession().pair(qr: code)
        code.removeAll(keepingCapacity: false)
        let report = setup.report
        XCTAssertEqual(report.role, "paired")
        XCTAssertTrue(report.familyDatabase)
        XCTAssertTrue(report.friendsDatabase)
        XCTAssertEqual(report.originalSHA256, report.photoKey)
        XCTAssertEqual(report.identityKeyBytes, 0)
        XCTAssertEqual(report.feed.count, 1)
        XCTAssertNotNil(report.pairingExpiresMs)

        // A second open reads the Keychain seed, as a relaunch does.
        let reopened = try PhoneSession().openStoredPairing()
        XCTAssertEqual(reopened?.report.feed, report.feed)

        // The feed: changed databases from the relay, a comment and a reaction,
        // and the owner's delete.
        let feed = try PhoneSession.proveFeed()
        print("LAST_SOCIAL_FEED turns=\(feed.afterCommentTurns)")
        XCTAssertTrue(feed.firstChangedFamily)
        XCTAssertTrue(feed.quietTurnSkippedAll)
        XCTAssertTrue(feed.changedAfterComment)
        XCTAssertTrue(feed.commentRead)
        XCTAssertTrue(feed.reactionRead)
        XCTAssertTrue(feed.commentDeleted)
        XCTAssertFalse(feed.secondDeleteFound)
        print("LAST_SOCIAL_PROOF feed")

        // Sharing: a contact-first mailbox invite to Friends, a 7-day submit grant, the
        // friend's comment accepted by this node, and the owner's delete reaching the friend.
        let shared = try PhoneSession.proveSharing()
        print("LAST_SOCIAL_SHARING turns=\(shared.turns) slots=\(shared.slotsPosted)")
        XCTAssertEqual(shared.slotsPosted, 3)
        XCTAssertEqual(shared.invitesReceived, 1)
        XCTAssertEqual(shared.grantDays, 7, accuracy: 0.01)
        XCTAssertEqual(shared.role, "submit")
        XCTAssertTrue(shared.commentWasProposal)
        XCTAssertTrue(shared.commentAccepted)
        XCTAssertTrue(shared.ownerDeleteReached)
        print("LAST_SOCIAL_PROOF sharing")

        // The end: the core deletes the paired home and the app deletes the seed.
        let ended = try PhoneSession.proveEnded()
        XCTAssertTrue(ended.homeDeleted)
        XCTAssertTrue(ended.keychainCleared)
        XCTAssertNil(try PhoneSession().openStoredPairing())

        let decoded = try readProof()
        XCTAssertEqual(decoded.deviceId, report.deviceId)
        let marks = ["paired_home_deleted": ended.homeDeleted, "paired_seed_deleted": ended.keychainCleared]
        let markURL = try PhoneSession.supportRoot().appendingPathComponent("pair-ended.json")
        try JSONSerialization.data(withJSONObject: marks, options: [.sortedKeys]).write(to: markURL, options: .atomic)
        print("LAST_SOCIAL_PROOF paired")
    }

    private func writeHandoff(_ phrase: String) throws {
        let url = try PhoneSession.phraseHandoffURL()
        guard let data = phrase.data(using: .utf8), !data.isEmpty else {
            throw PhoneError("the recovery phrase was empty or not 24 words")
        }
        try data.write(to: url, options: .atomic)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
    }

    private func loadPhrase() throws -> String {
        let file = try PhoneSession.phraseHandoffURL()
        if FileManager.default.fileExists(atPath: file.path) {
            let data = try Data(contentsOf: file)
            try wipe(file, count: data.count)
            guard let text = String(data: data, encoding: .utf8) else {
                throw PhoneError("the recovery phrase was empty or not 24 words")
            }
            return text.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        let port = ProcessInfo.processInfo.environment["LAST_SOCIAL_PHRASE_PORT"]?
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        guard !port.isEmpty, let url = URL(string: "http://127.0.0.1:\(port)/") else {
            throw PhoneError("this phone has no recovery phrase to restore")
        }
        let data = try fetch(url)
        guard let text = String(data: data, encoding: .utf8) else {
            throw PhoneError("the recovery phrase was empty or not 24 words")
        }
        return text.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private func fetch(_ url: URL) throws -> Data {
        let request = URLRequest(url: url, timeoutInterval: 10)
        let waiter = DispatchSemaphore(value: 0)
        var body = Data()
        var failure: Error?
        let task = URLSession.shared.dataTask(with: request) { data, _, error in
            body = data ?? Data()
            failure = error
            waiter.signal()
        }
        task.resume()
        waiter.wait()
        if let failure {
            throw PhoneError(PhoneSession.redact(failure.localizedDescription))
        }
        guard !body.isEmpty else {
            throw PhoneError("this phone has no recovery phrase to restore")
        }
        return body
    }

    private func wipe(_ url: URL, count: Int) throws {
        try Data(repeating: 0, count: count).write(to: url, options: .atomic)
        try FileManager.default.removeItem(at: url)
    }

    private func readProof() throws -> PhoneReport {
        let data = try Data(contentsOf: try PhoneSession.proofURL())
        return try JSONDecoder().decode(PhoneReport.self, from: data)
    }
}
