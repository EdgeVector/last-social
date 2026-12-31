import CryptoKit
import Darwin
import Foundation

private final class CoreStackBox<T>: @unchecked Sendable {
    var result: Result<T, Error>?
}

struct PhoneError: Error, LocalizedError, Sendable {
    var message: String
    var errorDescription: String? { message }
    init(_ message: String) { self.message = message }
}

struct FeedEntry: Codable, Equatable, Sendable {
    var postId: String
    var recordJSON: String

    enum CodingKeys: String, CodingKey {
        case postId = "post_id"
        case recordJSON = "record_json"
    }
}

/// What one phone proved. The recovery phrase is not a field.
struct PhoneReport: Codable, Sendable {
    var role: String
    var nodeOpened: Bool
    var deviceId: String
    var deviceIdExcludedFromBackup: Bool
    var identityKeyBytes: Int
    var phraseWordCount: Int
    var phraseConfirmed: Bool
    var familyDatabase: Bool
    var friendsDatabase: Bool
    var familyId: String
    var friendsId: String
    var photoSHA256: String
    var photoKey: String
    var originalSHA256: String
    var thumbnailBytes: Int
    var thumbnailExif: Bool
    var photoRecordOmitsGPS: Bool
    var photoWritten: Bool
    var postId: String
    var photoRecordJSON: String
    var postRecordJSON: String
    var feed: [FeedEntry]
    var pairingCleanupPending: Bool? = nil

    enum CodingKeys: String, CodingKey {
        case role
        case nodeOpened = "node_opened"
        case deviceId = "device_id"
        case deviceIdExcludedFromBackup = "device_id_excluded_from_backup"
        case identityKeyBytes = "identity_key_bytes"
        case phraseWordCount = "phrase_word_count"
        case phraseConfirmed = "phrase_confirmed"
        case familyDatabase = "family_database"
        case friendsDatabase = "friends_database"
        case familyId = "family_id"
        case friendsId = "friends_id"
        case photoSHA256 = "photo_sha256"
        case photoKey = "photo_key"
        case originalSHA256 = "original_sha256"
        case thumbnailBytes = "thumbnail_bytes"
        case thumbnailExif = "thumbnail_exif"
        case photoRecordOmitsGPS = "photo_record_omits_gps"
        case photoWritten = "photo_written"
        case postId = "post_id"
        case photoRecordJSON = "photo_record_json"
        case postRecordJSON = "post_record_json"
        case feed
        case pairingCleanupPending = "pairing_cleanup_pending"
    }
}

struct PhoneSetup: Sendable {
    var report: PhoneReport
    var imageJPEG: Data
}

/// The phone's node, in Application Support. The seed stays in the core.
final class PhoneSession: @unchecked Sendable {
    static let familyName = "Family"
    static let friendsName = "Friends"
    static let photoSchema = "social/Photo"
    static let postSchema = "social/Post"
    private static let syncTurns = 40
    fileprivate static let pairedSyncTurns = 40

    private var node: Node?
    private var phraseAccepted = false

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

    static func relayURL() -> String? {
        let env = ProcessInfo.processInfo.environment["LAST_SOCIAL_RELAY_URL"]?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        if let env, !env.isEmpty {
            return env
        }
        guard let root = try? supportRoot() else { return nil }
        let url = root.appendingPathComponent("relay-url")
        guard let text = try? String(contentsOf: url, encoding: .utf8) else { return nil }
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }

    /// Open a new node and return its phrase for the confirmation screen.
    func openNewPhone() throws -> String {
        Self.suppressRecoveryPhraseLogging()
        let home = try Self.homeURL(create: true)
        let opened = try Self.redacted {
            try Node.open(dataDir: home.path, relayUrl: Self.relayURL())
        }
        node = opened
        let phrase = try Self.redacted { try opened.recoveryPhrase() }
        guard Self.phraseIs24Words(phrase) else {
            throw PhoneError("the recovery phrase was empty or not 24 words")
        }
        phraseAccepted = true
        return phrase
    }

    /// The words still waiting for confirmation, for a redraw of the same screen.
    func currentPhrase() -> String? {
        guard let node, phraseAccepted else { return nil }
        return try? Self.redacted { try node.recoveryPhrase() }
    }

    /// Confirm the phrase, then create Family and Friends and post the photo.
    func confirmAndFinish() throws -> PhoneSetup {
        guard let node, phraseAccepted else {
            throw PhoneError("this phone has no phrase to confirm")
        }
        try Self.redacted { try node.confirmRecoveryPhrase() }
        let setup = try Self.finish(node)
        self.node = nil
        return setup
    }

    /// Make what a new phone starts with. A setup that was cut short goes on with the databases
    /// it already made.
    private static func finish(_ node: Node) throws -> PhoneSetup {
        let when = Self.timestamp()
        let setup = try Self.setupDocument()
        let held = try Self.redacted { try node.listDatabases() }
        func database(_ name: String) throws -> DatabaseInfo {
            if let made = held.first(where: { $0.name == name }) { return made }
            return try Self.redacted { try node.createDatabase(name: name, setup: setup) }
        }
        let family = try database(Self.familyName)
        let friends = try database(Self.friendsName)
        guard family.name == Self.familyName, friends.name == Self.friendsName else {
            throw PhoneError("Family or Friends was not created")
        }
        let photo = try PhotoDraft.make()
        let photoJSON = try Self.jsonObject(photo.recordFields(takenAt: when))
        let postId = Self.uuid7()
        let postFields: [String: Any] = [
            "title": "Synthetic",
            "body": "A synthetic photo.",
            "kind": "photos",
            "album_id": "",
            "created_at": when,
            "updated_at": when,
        ]
        let postJSON = try Self.jsonObject(postFields)
        let attachment = AttachedBytes(name: "photo.jpg", mediaType: "image/jpeg", bytes: photo.jpeg)
        let thumbnail = AttachedBytes(name: "thumb.jpg", mediaType: "image/jpeg", bytes: photo.jpeg)
        _ = try Self.redacted {
            try node.putRecord(write: RecordWrite(
                database: family.id,
                schema: Self.photoSchema,
                hash: photo.sha256,
                range: nil,
                recordJson: photoJSON,
                file: attachment,
                inlineFile: thumbnail
            ))
        }
        _ = try Self.redacted {
            try node.putRecord(write: RecordWrite(
                database: family.id,
                schema: Self.postSchema,
                hash: postId,
                range: nil,
                recordJson: postJSON,
                file: nil,
                inlineFile: nil
            ))
        }
        // Everything is on this phone already. The feed sends the rest, and says what stops it.
        for _ in 0..<Self.syncTurns {
            guard let report = try? node.sync(budgetMs: 1000),
                  report.databases.contains(where: { $0.outcome == .ok && ($0.more || $0.unsent > 0) }) else { break }
        }
        let readBack = try Self.readFeed(node: node, database: family.id, photoKey: photo.sha256)
        guard readBack.originalSHA256 == photo.sha256 else {
            throw PhoneError("the stored original does not match the Photo key")
        }
        guard let posted = readBack.feed.first(where: { $0.postId == postId }) else {
            throw PhoneError("the post is not in the feed")
        }
        try Self.writeDatabaseIds(family: family.id, friends: friends.id)
        let device = try Self.deviceMark(node)
        let identityBytes = try Self.fileSize(Self.homeURL(create: false).appendingPathComponent("identity.key"))
        guard identityBytes == 32 else {
            throw PhoneError("the core did not leave a 32-byte identity file")
        }
        let listed = try Self.redacted { try node.listDatabases() }
        guard listed.contains(where: { $0.id == family.id && $0.name == Self.familyName }) else {
            throw PhoneError("Family was not listed")
        }
        guard listed.contains(where: { $0.id == friends.id && $0.name == Self.friendsName }) else {
            throw PhoneError("Friends was not listed")
        }
        let report = PhoneReport(
            role: "setup",
            nodeOpened: true,
            deviceId: device.id,
            deviceIdExcludedFromBackup: device.excluded,
            identityKeyBytes: identityBytes,
            phraseWordCount: 24,
            phraseConfirmed: true,
            familyDatabase: true,
            friendsDatabase: true,
            familyId: family.id,
            friendsId: friends.id,
            photoSHA256: photo.sha256,
            photoKey: photo.sha256,
            originalSHA256: readBack.originalSHA256,
            thumbnailBytes: readBack.thumbnail.count,
            thumbnailExif: Self.hasExif(readBack.thumbnail),
            photoRecordOmitsGPS: Self.omitsGPS(readBack.photoJSON),
            photoWritten: true,
            postId: postId,
            photoRecordJSON: readBack.photoJSON,
            postRecordJSON: posted.recordJSON,
            feed: readBack.feed
        )
        return PhoneSetup(report: report, imageJPEG: photo.jpeg)
    }

    /// Restore Family and Friends into a fresh home. The phrase is wiped here.
    func restore(phrase: String) throws -> PhoneSetup {
        var held = phrase
        defer { held.removeAll(keepingCapacity: false) }
        Self.suppressRecoveryPhraseLogging()
        guard Self.phraseIs24Words(held) else {
            throw PhoneError("the recovery phrase was empty or not 24 words")
        }
        guard let relay = Self.relayURL() else {
            throw PhoneError("a restore needs the loopback relay")
        }
        let root = try Self.supportRoot()
        let home = root.appendingPathComponent("node", isDirectory: true)
        if FileManager.default.fileExists(atPath: home.path) {
            throw PhoneError("a restore needs a fresh home")
        }
        let ids = try Self.databaseIdsForRestore(root: root)
        func runRestore() throws {
            let entered = held
            try Self.onCoreStack {
                try Self.redacted {
                    try restoreFromRecoveryPhrase(
                        phrase: entered,
                        destination: home.path,
                        relayUrl: relay,
                        databaseIds: ids
                    )
                }
            }
        }
        try runRestore()
        held.removeAll(keepingCapacity: false)
        // The next launch finds the databases by these ids: a restored name can be empty.
        try Self.writeDatabaseIds(family: ids[0], friends: ids[1])
        let node = try Self.redacted { try Node.open(dataDir: home.path, relayUrl: relay) }
        self.node = node
        let listed = try Self.redacted { try node.listDatabases() }
        // A restore brings each database back by id. The registry name is
        // local, so it may come back empty: match the restored ids first.
        guard let family = listed.first(where: { $0.id == ids[0] })
                ?? listed.first(where: { $0.name == Self.familyName }) else {
            throw PhoneError("the restored phone is missing Family")
        }
        guard let friends = listed.first(where: { $0.id == ids[1] })
                ?? listed.first(where: { $0.name == Self.friendsName }) else {
            throw PhoneError("the restored phone is missing Friends")
        }
        let photos = try Self.redacted { try node.listRecords(database: family.id, schema: Self.photoSchema) }
        guard photos.count == 1, let photoKey = photos.first?.hash, photos.first?.range == nil else {
            throw PhoneError("the restored phone does not have one photo")
        }
        let readBack = try Self.readFeed(node: node, database: family.id, photoKey: photoKey)
        guard readBack.originalSHA256 == photoKey else {
            throw PhoneError("the restored original does not match the Photo key")
        }
        let friendPosts = try Self.redacted { try node.listRecords(database: friends.id, schema: Self.postSchema) }
        guard friendPosts.isEmpty else {
            throw PhoneError("Friends holds a post that was written to Family")
        }
        let device = try Self.deviceMark(node)
        let identityBytes = try Self.fileSize(home.appendingPathComponent("identity.key"))
        guard identityBytes == 32 else {
            throw PhoneError("the restored home did not leave a 32-byte identity file")
        }
        guard readBack.feed.count == 1, let post = readBack.feed.first else {
            throw PhoneError("the restored feed does not have one post")
        }
        let report = PhoneReport(
            role: "restore",
            nodeOpened: true,
            deviceId: device.id,
            deviceIdExcludedFromBackup: device.excluded,
            identityKeyBytes: identityBytes,
            phraseWordCount: 0,
            phraseConfirmed: false,
            familyDatabase: true,
            friendsDatabase: true,
            familyId: family.id,
            friendsId: friends.id,
            photoSHA256: photoKey,
            photoKey: photoKey,
            originalSHA256: readBack.originalSHA256,
            thumbnailBytes: readBack.thumbnail.count,
            thumbnailExif: Self.hasExif(readBack.thumbnail),
            photoRecordOmitsGPS: Self.omitsGPS(readBack.photoJSON),
            photoWritten: true,
            postId: post.postId,
            photoRecordJSON: readBack.photoJSON,
            postRecordJSON: readBack.postJSON,
            feed: readBack.feed
        )
        self.node = nil
        return PhoneSetup(report: report, imageJPEG: readBack.thumbnail)
    }

    /// Database ids the setup phone left beside the phrase handoff.
    static func writeDatabaseIds(family: String, friends: String) throws {
        let payload = try JSONSerialization.data(withJSONObject: ["family": family, "friends": friends], options: [.sortedKeys])
        let url = try supportRoot().appendingPathComponent("database-ids.json")
        try payload.write(to: url, options: .atomic)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
    }

    private static func databaseIdsForRestore(root: URL) throws -> [String] {
        if let env = ProcessInfo.processInfo.environment["LAST_SOCIAL_DATABASE_IDS"] {
            let parts = env.split(separator: ",").map {
                $0.trimmingCharacters(in: .whitespacesAndNewlines)
            }
            if parts.count == 2, parts.allSatisfy({ !$0.isEmpty }) {
                return parts
            }
        }
        return try databaseIds(from: root)
    }

    /// Family, then Friends.
    static func databaseIds(from root: URL) throws -> [String] {
        let url = root.appendingPathComponent("database-ids.json")
        let data = try Data(contentsOf: url)
        let object = try JSONSerialization.jsonObject(with: data) as? [String: String]
        guard let family = object?["family"], let friends = object?["friends"], !family.isEmpty, !friends.isEmpty else {
            throw PhoneError("the restore does not know which databases to bring back")
        }
        return [family, friends]
    }

    private struct ReadBack {
        var photoJSON: String
        var postJSON: String
        var feed: [FeedEntry]
        var originalSHA256: String
        var thumbnail: Data
    }

    private static func readFeed(node: Node, database: String, photoKey: String) throws -> ReadBack {
        guard let photo = try redacted({
            try node.getRecord(database: database, schema: photoSchema, hash: photoKey, range: nil)
        }) else {
            throw PhoneError("the photo record is not in Family")
        }
        let original = try redacted {
            try node.readOriginal(database: database, schema: photoSchema, hash: photoKey, range: nil)
        }
        guard let thumbnail = try redacted({
            try node.readInline(database: database, schema: photoSchema, hash: photoKey, range: nil)
        }) else {
            throw PhoneError("the photo has no thumbnail")
        }
        guard thumbnail.count <= PhotoDraft.thumbnailLimit else {
            throw PhoneError("the thumbnail is larger than 64 KiB")
        }
        let posts = try redacted { try node.listRecords(database: database, schema: postSchema) }
        var feed: [FeedEntry] = []
        for key in posts {
            guard let row = try redacted({
                try node.getRecord(database: database, schema: postSchema, hash: key.hash, range: key.range)
            }) else { continue }
            feed.append(FeedEntry(postId: row.hash, recordJSON: row.recordJson))
        }
        feed.sort { $0.postId < $1.postId }
        guard let postJSON = feed.first?.recordJSON else {
            throw PhoneError("Family has no post")
        }
        return ReadBack(
            photoJSON: photo.recordJson,
            postJSON: postJSON,
            feed: feed,
            originalSHA256: sha256(original),
            thumbnail: thumbnail
        )
    }

    static func homeURL(create: Bool) throws -> URL {
        let home = try supportRoot().appendingPathComponent("node", isDirectory: true)
        if create {
            try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
            try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: home.path)
        }
        return home
    }

    private static func setupDocument() throws -> Data {
        guard let url = Bundle.main.url(forResource: "last-social-v1", withExtension: "json") else {
            throw PhoneError("the last-social-v1 setup document is not in the app")
        }
        let data = try Data(contentsOf: url)
        guard !data.isEmpty else {
            throw PhoneError("the last-social-v1 setup document is empty")
        }
        return data
    }

    private struct DeviceMark {
        var id: String
        var excluded: Bool
    }

    private static func deviceMark(_ node: Node, home: URL? = nil) throws -> DeviceMark {
        let id = try redacted { try node.deviceId() }
        guard id.count == 64, id.allSatisfy({ $0.isHexDigit && !$0.isUppercase }) else {
            throw PhoneError("deviceId is not 64 lowercase hex characters")
        }
        let url = try (home ?? homeURL(create: false))
            .appendingPathComponent("log-sync", isDirectory: true)
            .appendingPathComponent("device-id")
        let stored = try String(contentsOf: url, encoding: .utf8).trimmingCharacters(in: .whitespacesAndNewlines)
        guard stored == id else {
            throw PhoneError("the device id file does not match deviceId")
        }
        guard excludeFromBackup(url) else {
            throw PhoneError("the device id file could not be excluded from backup")
        }
        return DeviceMark(id: id, excluded: true)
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

    private static func fileSize(_ url: URL) throws -> Int {
        let values = try url.resourceValues(forKeys: [.fileSizeKey, .isRegularFileKey])
        guard values.isRegularFile == true, let size = values.fileSize else {
            throw PhoneError("the core did not leave an identity file")
        }
        return size
    }

    static func jsonObject(_ fields: [String: Any]) throws -> String {
        let data = try JSONSerialization.data(withJSONObject: fields, options: [.sortedKeys])
        guard let text = String(data: data, encoding: .utf8) else {
            throw PhoneError("a record could not be encoded")
        }
        return text
    }

    private static func omitsGPS(_ json: String) -> Bool {
        guard let data = json.data(using: .utf8),
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return false
        }
        return object["geographic_latitude_degrees"] == nil && object["geographic_longitude_degrees"] == nil
    }

    private static func hasExif(_ data: Data) -> Bool {
        data.range(of: Data("Exif\u{0}\u{0}".utf8)) != nil
    }

    private static func sha256(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    private static func phraseIs24Words(_ phrase: String) -> Bool {
        let words = phrase.split(whereSeparator: { $0.isWhitespace })
        return words.count == 24 && words.allSatisfy { word in
            !word.isEmpty && word.allSatisfy { $0.isASCII && $0.isLetter }
        }
    }

    static func timestamp() -> String {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime]
        return formatter.string(from: Date())
    }

    static func uuid7() -> String {
        var bytes = (0..<16).map { _ in UInt8.random(in: .min ... .max) }
        let ms = UInt64(Date().timeIntervalSince1970 * 1000)
        bytes[0] = UInt8((ms >> 40) & 0xff)
        bytes[1] = UInt8((ms >> 32) & 0xff)
        bytes[2] = UInt8((ms >> 24) & 0xff)
        bytes[3] = UInt8((ms >> 16) & 0xff)
        bytes[4] = UInt8((ms >> 8) & 0xff)
        bytes[5] = UInt8(ms & 0xff)
        bytes[6] = (bytes[6] & 0x0F) | 0x70
        bytes[8] = (bytes[8] & 0x3F) | 0x80
        let hex = bytes.map { String(format: "%02x", $0) }.joined()
        let chars = Array(hex)
        return "\(String(chars[0..<8]))-\(String(chars[8..<12]))-\(String(chars[12..<16]))-\(String(chars[16..<20]))-\(String(chars[20..<32]))"
    }

    /// The main thread keeps its run loop alive until the core thread finishes.
    /// Run core work on a thread with a 64 MiB stack. Opening a node, a grant and a sync
    /// turn need more stack than a default thread or a Swift task has.
    static func onCoreStack<T>(_ work: @escaping () throws -> T) throws -> T {
        let slot = CoreStackBox<T>()
        let finished = DispatchSemaphore(value: 0)
        let thread = Thread {
            slot.result = Result(catching: work)
            finished.signal()
            // Wake the main run loop so it sees the signal at once.
            DispatchQueue.main.async {}
        }
        thread.stackSize = 64 * 1024 * 1024
        thread.start()
        if Thread.isMainThread {
            // Keep the main run loop serviced in the default mode until the
            // core thread signals. `.common` is not a mode a run loop can run
            // in: CFRunLoopRunSpecific returns at once, and the loop spins.
            while finished.wait(timeout: .now()) == .timedOut {
                _ = RunLoop.current.run(mode: .default, before: Date(timeIntervalSinceNow: 1))
            }
        } else {
            finished.wait()
        }
        switch slot.result {
        case .success(let value):
            return value
        case .failure(let error):
            throw error
        case nil:
            throw PhoneError("the core thread stopped")
        }
    }

    static func redacted<T>(_ body: () throws -> T) throws -> T {
        do {
            return try body()
        } catch let error as PhoneError {
            throw error
        } catch {
            throw PhoneError(redact(error.localizedDescription))
        }
    }

    /// Drop an error that looks like recovery-phrase words.
    static func redact(_ text: String) -> String {
        let words = text.split(whereSeparator: { $0.isWhitespace })
        var phraseLike = false
        if words.count >= 12 {
            for start in 0...(words.count - 12) {
                let window = words[start..<(start + 12)]
                if window.allSatisfy({ word in
                    word.count > 2 && word.allSatisfy { $0.isASCII && $0.isLetter }
                }) {
                    phraseLike = true
                    break
                }
            }
        }
        if phraseLike {
            return "an error included recovery-phrase words and was redacted"
        }
        return text
    }
}

// MARK: - Pairing with the owner's node

/// New pairings persist on this device. Never reinterpret an expiring seed
/// as a permanent credential, even when its end time is in the future.
enum PairedSeedStore {
    private static let service = "com.edgevector.lastsocial.paired-node"
    private static let account = "node-seed"

    struct Stored: Codable {
        var seed: Data
        var format: Int?
        var expiresMs: UInt64?
        var mailboxCleanupPending: Bool?
    }

    static func save(_ stored: Stored) throws {
        let data = try JSONEncoder().encode(stored)
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecAttrAccessible as String: kSecAttrAccessibleWhenUnlockedThisDeviceOnly,
            kSecValueData as String: data,
        ]
        let status = SecItemAdd(query as CFDictionary, nil)
        guard status == errSecSuccess else {
            throw PhoneError("the paired seed could not be stored in the Keychain (\(status))")
        }
    }

    static func load() throws -> Stored? {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne,
        ]
        var item: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &item)
        if status == errSecItemNotFound {
            return nil
        }
        guard status == errSecSuccess, let data = item as? Data else {
            throw PhoneError("the paired seed could not be read from the Keychain (\(status))")
        }
        let stored = try JSONDecoder().decode(Stored.self, from: data)
        guard stored.format == 2, stored.expiresMs == nil, stored.seed.count == 32 else {
            throw PhoneError("This device has an earlier pairing. Use the original app to finish it before pairing again.")
        }
        return stored
    }
}

extension PhoneSession {
    static func pairedHomeURL() throws -> URL {
        try supportRoot().appendingPathComponent("paired", isDirectory: true)
    }

    /// Use the configured loopback mailbox for local development.
    static func enablePairing() {
        suppressRecoveryPhraseLogging()
        setenv("LASTDB_PAIRING", "1", 1)
        var mailbox = ProcessInfo.processInfo.environment["LAST_SOCIAL_MAILBOX_URL"]?
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if mailbox.isEmpty, let root = try? supportRoot(),
           let text = try? String(contentsOf: root.appendingPathComponent("mailbox-url"), encoding: .utf8) {
            mailbox = text.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        if !mailbox.isEmpty {
            setenv("LASTDB_DEV_LOCAL_MAILBOX", mailbox, 1)
        }
    }

    /// Scan text from `lastdb pair qr`: copy the node identity onto this phone,
    /// store the seed in the device Keychain, then sync Family and
    /// Friends from the relay and read the feed.
    func pair(qr: String) throws -> PhoneSetup {
        var code = qr
        defer { code.removeAll(keepingCapacity: false) }
        Self.enablePairing()
        let home = try Self.pairedHomeURL()
        if try PairedSeedStore.load() != nil ||
            FileManager.default.fileExists(atPath: home.appendingPathComponent("log-sync").path) {
            throw PhoneError("this phone is already paired")
        }
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: home.path)
        let entered = code
        let imported = try Self.onCoreStack { () throws -> PairingImported in
            let scanned = try Self.redacted { try pairingScan(dataDir: home.path, qr: entered) }
            guard let preview = try Self.redacted({
                try pairingPoll(dataDir: home.path, payload: scanned.payload)
            }) else {
                try? pairingCancel(dataDir: home.path)
                throw PhoneError("this code was already used. Run `lastdb pair qr` again and scan the new code")
            }
            guard preview.fingerprint == scanned.fingerprint else {
                try? pairingCancel(dataDir: home.path)
                throw PhoneError("the code and the node it opened do not match")
            }
            return try Self.redacted {
                try pairingCommit(dataDir: home.path, payload: scanned.payload, fingerprint: scanned.fingerprint)
            }
        }
        let stored = PairedSeedStore.Stored(
            seed: imported.seed, format: 2, expiresMs: nil, mailboxCleanupPending: imported.mailboxCleanup != nil
        )
        try PairedSeedStore.save(stored)
        return try Self.onCoreStack { try self.openPairedAndRead(stored) }
    }

    func openStoredPairing() throws -> PhoneSetup? {
        guard let stored = try PairedSeedStore.load() else { return nil }
        Self.enablePairing()
        return try Self.onCoreStack { try self.openPairedAndRead(stored) }
    }

    /// What to tell the person about a sync, or nil when every one of `databases` synced. A
    /// database that is missing from the report does not sync at all.
    static func trouble(in result: Result<SyncReport, Error>, for databases: [DatabaseInfo]) -> String? {
        let apart = "This phone is not connected to LastDB Cloud. What you write stays on this phone."
        guard relayURL() != nil else { return apart }
        let report: SyncReport
        switch result {
        case let .success(done): report = done
        case let .failure(error): return redact(error.localizedDescription)
        }
        guard let held = report.databases.first(where: { $0.outcome != .ok }) else {
            let synced = Set(report.databases.map(\.id))
            return databases.allSatisfy { synced.contains($0.id) } ? nil : apart
        }
        switch held.outcome {
        case .ok: return nil
        case .offline: return "Offline. What you write is sent when this phone is online again."
        case .noAccess: return "This phone no longer has access to one of the databases."
        case .paymentRequired: return "LastDB Cloud needs a plan before this can sync."
        case .linkOutdated: return "A database moved. Ask its owner for a new link."
        case .failed: return redact(held.reason ?? "The sync failed.")
        }
    }

    private func openPairedAndRead(_ stored: PairedSeedStore.Stored) throws -> PhoneSetup {
        let home = try Self.pairedHomeURL()
        let node = try Self.redacted {
            try Node.openWithSeed(dataDir: home.path, relayUrl: Self.relayURL(), seed: stored.seed)
        }
        defer { try? node.close() }
        var family: DatabaseInfo?
        var friends: DatabaseInfo?
        var photoKey: String?
        var trouble: String?
        for turn in 0..<Self.pairedSyncTurns {
            // What is on this phone is enough to open it. The first sync may meet a bad moment.
            if turn > 0, trouble != nil { Thread.sleep(forTimeInterval: 0.5) }
            let report = Result { try Self.redacted { try node.sync(budgetMs: 1000) } }
            let listed = try Self.redacted { try node.listDatabases() }
            family = listed.first(where: { $0.name == Self.familyName })
            friends = listed.first(where: { $0.name == Self.friendsName })
            if let family {
                let photos = try Self.redacted { try node.listRecords(database: family.id, schema: Self.photoSchema) }
                photoKey = photos.first?.hash
                if photoKey != nil { break }
            }
            trouble = Self.trouble(in: report, for: listed)
        }
        guard let family, let friends else {
            throw PhoneError(trouble ?? "the paired phone does not have Family and Friends")
        }
        guard let photoKey else {
            throw PhoneError(trouble ?? "the paired phone did not sync a photo from Family")
        }
        return try Self.read(
            node, home: home, role: "paired", family: family, friends: friends, photoKey: photoKey,
            pairingCleanupPending: stored.mailboxCleanupPending
        )
    }

    /// Open the node that this phone made for itself, or restored, in an earlier run. Nil when
    /// there is none. It needs no network: the feed syncs.
    func openOwn() throws -> PhoneSetup? {
        let home = try Self.homeURL(create: false)
        guard FileManager.default.fileExists(atPath: home.appendingPathComponent("identity.key").path) else {
            return nil
        }
        Self.suppressRecoveryPhraseLogging()
        let node = try Self.redacted { try Node.open(dataDir: home.path, relayUrl: Self.relayURL()) }
        defer { try? node.close() }
        let listed = try Self.redacted { try node.listDatabases() }
        // The ids are there once setup or a restore ended. A restored name can be empty.
        let root = try Self.supportRoot()
        if FileManager.default.fileExists(atPath: root.appendingPathComponent("database-ids.json").path) {
            let ids = try Self.databaseIds(from: root)
            guard let family = listed.first(where: { $0.id == ids[0] }),
                  let friends = listed.first(where: { $0.id == ids[1] }) else {
                throw PhoneError("this phone is missing Family or Friends")
            }
            let photos = try Self.redacted { try node.listRecords(database: family.id, schema: Self.photoSchema) }
            guard let photoKey = photos.first?.hash else {
                throw PhoneError("Family on this phone has no photo")
            }
            return try Self.read(node, home: home, role: "setup", family: family, friends: friends, photoKey: photoKey)
        }
        if listed.contains(where: { $0.name == Self.familyName || $0.name == Self.friendsName }) {
            // The databases are made after the words are confirmed, so the person has them.
            return try Self.finish(node)
        }
        // The app ended before the words were confirmed, and LastDB shows them only once.
        // Nothing was written to this node: put it aside, so that setup or restore can start again.
        try? node.close()
        let aside = home.deletingLastPathComponent().appendingPathComponent("node-unfinished-\(UUID().uuidString)")
        try FileManager.default.moveItem(at: home, to: aside)
        return nil
    }

    private static func read(
        _ node: Node, home: URL, role: String, family: DatabaseInfo, friends: DatabaseInfo,
        photoKey: String, pairingCleanupPending: Bool? = nil
    ) throws -> PhoneSetup {
        let readBack = try Self.readFeed(node: node, database: family.id, photoKey: photoKey)
        let device = try Self.deviceMark(node, home: home)
        guard let post = readBack.feed.first else {
            throw PhoneError("the feed on this phone is empty")
        }
        let report = PhoneReport(
            role: role,
            nodeOpened: true,
            deviceId: device.id,
            deviceIdExcludedFromBackup: device.excluded,
            identityKeyBytes: FileManager.default.fileExists(atPath: home.appendingPathComponent("identity.key").path) ? 32 : 0,
            phraseWordCount: 0,
            phraseConfirmed: false,
            familyDatabase: true,
            friendsDatabase: true,
            familyId: family.id,
            friendsId: friends.id,
            photoSHA256: photoKey,
            photoKey: photoKey,
            originalSHA256: readBack.originalSHA256,
            thumbnailBytes: readBack.thumbnail.count,
            thumbnailExif: Self.hasExif(readBack.thumbnail),
            photoRecordOmitsGPS: Self.omitsGPS(readBack.photoJSON),
            photoWritten: true,
            postId: post.postId,
            photoRecordJSON: readBack.photoJSON,
            postRecordJSON: post.recordJSON,
            feed: readBack.feed,
            pairingCleanupPending: pairingCleanupPending
        )
        return PhoneSetup(report: report, imageJPEG: readBack.thumbnail)
    }
}
