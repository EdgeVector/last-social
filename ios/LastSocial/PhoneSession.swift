import Darwin
import Foundation

struct PhoneError: Error, LocalizedError, Sendable {
    var message: String
    var errorDescription: String? { message }
    init(_ message: String) { self.message = message }
}

/// What one fresh phone could prove. The recovery phrase is not a field.
struct PhoneReport: Codable, Sendable {
    var nodeOpened: Bool
    var deviceId: String
    var deviceIdExcludedFromBackup: Bool
    var identityKeyBytes: Int
    var phraseFromFFI: Bool
    var familyDatabase: Bool
    var friendsDatabase: Bool
    var photoSHA256: String
    var thumbnailBytes: Int
    var thumbnailExif: Bool
    var photoRecordOmitsGPS: Bool
    var photoWritten: Bool
    var itemRoundTrip: Bool
    var restoreAvailable: Bool
    var gaps: [String]

    enum CodingKeys: String, CodingKey {
        case nodeOpened = "node_opened"
        case deviceId = "device_id"
        case deviceIdExcludedFromBackup = "device_id_excluded_from_backup"
        case identityKeyBytes = "identity_key_bytes"
        case phraseFromFFI = "phrase_from_ffi"
        case familyDatabase = "family_database"
        case friendsDatabase = "friends_database"
        case photoSHA256 = "photo_sha256"
        case thumbnailBytes = "thumbnail_bytes"
        case thumbnailExif = "thumbnail_exif"
        case photoRecordOmitsGPS = "photo_record_omits_gps"
        case photoWritten = "photo_written"
        case itemRoundTrip = "item_roundtrip"
        case restoreAvailable = "restore_available"
        case gaps
    }
}

struct PhoneSetup: Sendable {
    var report: PhoneReport
    var imageJPEG: Data
}

/// The phone's node, in Application Support. The seed stays in the core.
struct PhoneSession {
    static let gaps = [
        "Node.open does not return a recovery phrase. The seed stays in the core's identity file. Swift does not read it and does not copy it to the Keychain.",
        "There is no FFI call to create a database. Family and Friends, both from People setup last-social-v1, are not created.",
        "There is no FFI call to write social/Photo or social/Post. put only stores a string on {namespace}/Item.",
        "There is no FFI call to restore a node from a recovery phrase.",
        "The device id is not an FFI return. When the core has written log-sync/device-id, this phone marks that file excluded from backup and does not mint an id.",
    ]

    static func suppressRecoveryPhraseLogging() {
        setenv("LASTDB_SUPPRESS_RECOVERY_PHRASE", "1", 1)
    }

    static func supportRoot() throws -> URL {
        let base = try FileManager.default.url(
            for: .applicationSupportDirectory,
            in: .userDomainMask,
            appropriateFor: nil,
            create: true
        )
        let root = base.appendingPathComponent("LastSocial", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        return root
    }

    static func proofURL() throws -> URL {
        try supportRoot().appendingPathComponent("proof-result.json")
    }

    /// Open a new node, or the node already in this app container.
    func createPhone() throws -> PhoneSetup {
        Self.suppressRecoveryPhraseLogging()
        let root = try Self.supportRoot()
        let home = root.appendingPathComponent("node", isDirectory: true)
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: home.path)

        let node = try Node.open(dataDir: home.path, relayUrl: nil)
        let roundTrip: Bool
        do {
            try node.put(namespace: "lastsocial", key: "opened", body: "1")
            let stored = try node.get(namespace: "lastsocial", key: "opened")
            roundTrip = stored == "1"
        } catch {
            throw PhoneError("the node opened but a record did not round-trip (\(error))")
        }
        let device = try Self.markDeviceID(home: home)
        _ = node

        let identity = home.appendingPathComponent("identity.key")
        let identityBytes = try Self.fileSize(identity)
        guard identityBytes == 32 else {
            throw PhoneError("the core did not leave a 32-byte identity file")
        }

        let photo = try PhotoDraft.make()
        let fields = photo.recordFields(takenAt: Self.timestamp())
        let omitsGPS = !fields.keys.contains("geographic_latitude_degrees")
            && !fields.keys.contains("geographic_longitude_degrees")

        let report = PhoneReport(
            nodeOpened: true,
            deviceId: device.id,
            deviceIdExcludedFromBackup: device.excluded,
            identityKeyBytes: identityBytes,
            phraseFromFFI: false,
            familyDatabase: false,
            friendsDatabase: false,
            photoSHA256: photo.sha256,
            thumbnailBytes: photo.jpeg.count,
            thumbnailExif: false,
            photoRecordOmitsGPS: omitsGPS,
            photoWritten: false,
            itemRoundTrip: roundTrip,
            restoreAvailable: false,
            gaps: Self.gaps
        )
        try Self.writeProof(report)
        return PhoneSetup(report: report, imageJPEG: photo.jpeg)
    }

    /// The phrase is discarded here. It is not logged, stored, or sent.
    static func restore(phrase: String) -> String {
        var held = phrase
        held.removeAll(keepingCapacity: false)
        return "The core cannot restore a node from a recovery phrase."
    }

    private static func writeProof(_ report: PhoneReport) throws {
        let url = try proofURL()
        let data = try JSONEncoder().encode(report)
        try data.write(to: url, options: .atomic)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
    }

    private static func fileSize(_ url: URL) throws -> Int {
        let values = try url.resourceValues(forKeys: [.fileSizeKey, .isRegularFileKey])
        guard values.isRegularFile == true, let size = values.fileSize else {
            throw PhoneError("the core did not leave an identity file")
        }
        return size
    }

    private struct DeviceMark {
        var id: String
        var excluded: Bool
    }

    /// Read log-sync/device-id when the core has written it, and mark that file
    /// excluded from backup. This does not mint an id.
    private static func markDeviceID(home: URL) throws -> DeviceMark {
        let url = home
            .appendingPathComponent("log-sync", isDirectory: true)
            .appendingPathComponent("device-id")
        guard FileManager.default.fileExists(atPath: url.path) else {
            return DeviceMark(id: "", excluded: false)
        }
        let text = try String(contentsOf: url, encoding: .utf8).trimmingCharacters(in: .whitespacesAndNewlines)
        let excluded = excludeFromBackup(url)
        return DeviceMark(id: text, excluded: excluded)
    }

    private static func excludeFromBackup(_ url: URL) -> Bool {
        var item = url
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        do {
            try item.setResourceValues(values)
            let read = try url.resourceValues(forKeys: [.isExcludedFromBackupKey])
            return read.isExcludedFromBackup == true
        } catch {
            return false
        }
    }

    private static func timestamp() -> String {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return formatter.string(from: Date())
    }
}
