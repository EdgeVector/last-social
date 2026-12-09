import XCTest
@testable import LastSocial

/// The simulator proof. One fresh app container, one node, no phrase in the log.
final class ProofTests: XCTestCase {
    func testFreshPhone() throws {
        let setup = try PhoneSession().createPhone()
        let report = setup.report
        XCTAssertTrue(report.nodeOpened)
        XCTAssertEqual(report.identityKeyBytes, 32)
        XCTAssertFalse(report.phraseFromFFI)
        XCTAssertFalse(report.thumbnailExif)
        XCTAssertGreaterThan(report.thumbnailBytes, 0)
        XCTAssertLessThanOrEqual(report.thumbnailBytes, 64 * 1024)
        XCTAssertEqual(report.photoSHA256.count, 64)
        XCTAssertTrue(report.photoRecordOmitsGPS)
        XCTAssertFalse(report.photoWritten)
        XCTAssertFalse(report.familyDatabase)
        XCTAssertFalse(report.friendsDatabase)
        XCTAssertFalse(report.restoreAvailable)
        XCTAssertTrue(report.itemRoundTrip)
        XCTAssertEqual(setup.imageJPEG.count, report.thumbnailBytes)
        if !report.deviceId.isEmpty {
            XCTAssertEqual(report.deviceId.count, 64)
            XCTAssertTrue(report.deviceIdExcludedFromBackup)
        }
        let url = try PhoneSession.proofURL()
        let written = try Data(contentsOf: url)
        let decoded = try JSONDecoder().decode(PhoneReport.self, from: written)
        XCTAssertEqual(decoded.photoSHA256, report.photoSHA256)
        XCTAssertEqual(decoded.deviceId, report.deviceId)
        print("LAST_SOCIAL_PROOF node_opened")
    }
}
