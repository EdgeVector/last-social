import CryptoKit
import Foundation

/// One person this phone can invite: their node key is their contact code.
struct Contact: Codable, Equatable, Identifiable, Sendable {
    var id: String { nodeKey }
    var nodeKey: String
    var name: String
    /// The next slot this phone posts to them (the inviter's counter).
    var slot: UInt64 = 0
    /// The highest slot of theirs this phone opened; -1 before the first.
    var cursor: Int64 = -1
    /// The last catch-up probe of their checkpoints, milliseconds.
    var lastCatchUpMs: UInt64?
}

/// An invite this phone sent. `state`: open, accepted, expired.
struct SentInvite: Codable, Equatable, Identifiable, Sendable {
    var id: String { inviteId }
    var inviteId: String
    var contact: String
    var databaseId: String
    var databaseName: String
    var secret: String
    var issuedAt: UInt64
    var expiresAt: UInt64
    var lastPostMs: UInt64
    var state: String
    /// When the friend's access ends, after acceptance.
    var grantUntilMs: UInt64?
}

/// An invite this phone received. `state`: pending, accepted, joined, cancelled.
struct ReceivedInvite: Codable, Equatable, Identifiable, Sendable {
    var id: String { inviteId }
    var inviteId: String
    var contact: String
    var databaseId: String
    var secret: String
    var expiresAt: UInt64
    var state: String
}

struct SharingState: Codable, Equatable, Sendable {
    var contacts: [Contact] = []
    var sent: [SentInvite] = []
    var received: [ReceivedInvite] = []
}

/// Contact-first mailbox invites (People's `last-social-mailbox-invites` spec, version 1).
///
/// The node signs, seals, opens and computes the pairwise addresses; this class keeps the
/// slot counter, the read cursor and the invites, in a file beside the node's home. Access
/// is the 7-day `submit` grant the owner's node signs after acceptance. There is no revoke:
/// the grant ends by itself.
final class Sharing: @unchecked Sendable {
    static let app = "people"
    static let invitePurpose = "last-social-invite-v1"
    static let acceptPurpose = "last-social-accept-v1"
    static let joinPurpose = "last-social-join-v1"
    static let weekMs: UInt64 = 7 * 24 * 60 * 60 * 1000
    static let dayMs: UInt64 = 24 * 60 * 60 * 1000
    /// The suffix of a database a contact shared with this phone.
    static let receivedSuffix = "-shared"
    private static let window: Int64 = 8
    private static let checkpoints: [Int64] = [16, 32, 64, 128, 256, 512, 1024]

    let node: Node
    let code: String
    private let stateURL: URL
    private(set) var state: SharingState
    /// Overridable clock for the proof; milliseconds.
    var now: () -> UInt64 = { UInt64(Date().timeIntervalSince1970 * 1000) }

    init(node: Node, stateURL: URL) throws {
        self.node = node
        self.stateURL = stateURL
        code = try PhoneSession.redacted { try node.mailboxIdentity().nodeKey }
        if let data = try? Data(contentsOf: stateURL) {
            state = try JSONDecoder().decode(SharingState.self, from: data)
        } else {
            state = SharingState()
        }
    }

    static func stateURL(for code: String) throws -> URL {
        try PhoneSession.supportRoot().appendingPathComponent("sharing-\(code.prefix(16)).json")
    }

    // MARK: Contacts

    @discardableResult
    func addContact(code raw: String, name: String) throws -> Contact {
        let key = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard key.count == 64, key.allSatisfy({ $0.isHexDigit }) else {
            throw PhoneError("a contact code is 64 hex characters")
        }
        guard key != code else { throw PhoneError("that is this phone's own code") }
        _ = try PhoneSession.redacted { try node.contactAddress(contactNodeKey: key, slot: 0) }
        let label = name.trimmingCharacters(in: .whitespacesAndNewlines)
        if let index = state.contacts.firstIndex(where: { $0.nodeKey == key }) {
            if !label.isEmpty { state.contacts[index].name = label }
            try save()
            return state.contacts[index]
        }
        let contact = Contact(nodeKey: key, name: label.isEmpty ? "Contact \(state.contacts.count + 1)" : label)
        state.contacts.append(contact)
        try save()
        return contact
    }

    func contact(_ key: String) -> Contact? {
        state.contacts.first { $0.nodeKey == key }
    }

    // MARK: Inviter

    /// Invite a contact to `database`. The invite lasts 7 days and is re-posted daily.
    @discardableResult
    func invite(_ contactKey: String, to database: DatabaseInfo) throws -> SentInvite {
        guard contact(contactKey) != nil else { throw PhoneError("add the contact first") }
        let issued = now()
        var invite = SentInvite(
            inviteId: Self.randomHex(), contact: contactKey, databaseId: database.id,
            databaseName: database.name, secret: Self.randomHex(), issuedAt: issued,
            expiresAt: issued + Self.weekMs, lastPostMs: issued, state: "open"
        )
        try postInvite(invite)
        invite.lastPostMs = now()
        state.sent.append(invite)
        try save()
        return invite
    }

    private func postInvite(_ invite: SentInvite) throws {
        let me = try PhoneSession.redacted { try node.mailboxIdentity() }
        try post(to: invite.contact, purpose: Self.invitePurpose) { slot in
            [
                "version": 1, "inviteId": invite.inviteId, "databaseId": invite.databaseId,
                "relay": PhoneSession.relayURL() ?? "", "role": "submit",
                "issuedAt": invite.issuedAt, "expiresAt": invite.expiresAt,
                "inviter": me.nodeKey, "encryptionKey": me.encryptionKey,
                "secret": invite.secret, "slot": slot, "status": "open",
            ]
        }
    }

    /// Seal the payload for the contact's next slot and upload it. A write-once refusal
    /// moves to the next slot; a transport failure retries the same bytes once.
    @discardableResult
    private func post(to contactKey: String, purpose: String, payload: (UInt64) -> [String: Any]) throws -> UInt64 {
        guard let index = state.contacts.firstIndex(where: { $0.nodeKey == contactKey }) else {
            throw PhoneError("no such contact")
        }
        var slot = state.contacts[index].slot
        for _ in 0..<16 {
            let address = try PhoneSession.redacted { try node.contactAddress(contactNodeKey: contactKey, slot: slot) }
            let json = try PhoneSession.jsonObject(payload(slot))
            let object = try PhoneSession.redacted {
                try node.mailboxSeal(app: Self.app, purpose: purpose, payloadJson: json,
                                     recipientNodeKey: contactKey, address: address)
            }
            do {
                try putOnce(object)
                state.contacts[index].slot = slot + 1
                try save()
                return slot
            } catch let error where Self.alreadyExists(error) {
                slot += 1
            }
        }
        throw PhoneError("no free slot for this contact")
    }

    /// Upload one object. A transport failure retries the same bytes once; a write-once
    /// refusal is thrown for the caller to read with `alreadyExists`.
    private func putOnce(_ object: Data) throws {
        do {
            try node.mailboxPut(object: object)
        } catch let error where !Self.alreadyExists(error) {
            try node.mailboxPut(object: object)
        }
    }

    /// The relay already holds other bytes at that address (409/412).
    static func alreadyExists(_ error: Error) -> Bool {
        if case let FfiError.Node(message: message) = error { return message.contains("already_exists") }
        if let error = error as? PhoneError { return error.message.contains("already_exists") }
        return "\(error)".contains("already_exists")
    }

    // MARK: Invitee

    /// Accept a received invite: seal the acceptance to the inviter at the response address.
    func accept(_ inviteId: String) throws {
        guard let index = state.received.firstIndex(where: { $0.inviteId == inviteId }) else {
            throw PhoneError("no such invite")
        }
        let invite = state.received[index]
        guard invite.state == "pending" else { return }
        guard now() < invite.expiresAt else { throw PhoneError("the invite has expired") }
        let address = Self.responseAddress(secret: invite.secret)
        let json = try PhoneSession.jsonObject(["version": 1, "inviteId": invite.inviteId, "invitee": code])
        let object = try PhoneSession.redacted {
            try node.mailboxSeal(app: Self.app, purpose: Self.acceptPurpose, payloadJson: json,
                                 recipientNodeKey: invite.contact, address: address)
        }
        do {
            try putOnce(object)
        } catch let error where Self.alreadyExists(error) {
            // An earlier acceptance of this invite is already there.
        }
        state.received[index].state = "accepted"
        try save()
    }

    // MARK: Poll

    /// One pass: open what contacts posted, answer acceptances, re-post open invites.
    /// Returns the ids of databases this pass joined.
    @discardableResult
    func poll() throws -> [String] {
        var joined: [String] = []
        for contact in state.contacts {
            joined += try readContact(contact.nodeKey)
        }
        try answerAcceptances()
        try save()
        return joined
    }

    private func answerAcceptances() throws {
        for index in state.sent.indices where state.sent[index].state == "open" {
            let invite = state.sent[index]
            let address = Self.responseAddress(secret: invite.secret)
            if let object = try PhoneSession.redacted({ try node.mailboxGet(address: address) }),
               let opened = try? PhoneSession.redacted({ try node.mailboxOpen(app: Self.app, object: object) }),
               opened.signer == invite.contact, opened.purpose == Self.acceptPurpose,
               Self.object(opened.payloadJson)["inviteId"] as? String == invite.inviteId {
                let grant = try PhoneSession.redacted {
                    try node.grant(database: invite.databaseId, granteeNodeKey: invite.contact,
                                   role: "submit", periodMs: Self.weekMs)
                }
                let link = try PhoneSession.redacted { try node.shareLink(database: invite.databaseId) }
                try post(to: invite.contact, purpose: Self.joinPurpose) { _ in
                    ["version": 1, "inviteId": invite.inviteId, "link": link]
                }
                state.sent[index].state = "accepted"
                state.sent[index].grantUntilMs = grant.untilMs
            } else if now() >= invite.expiresAt {
                state.sent[index].state = "expired"
            } else if now() >= invite.lastPostMs + Self.dayMs {
                try postInvite(invite)
                state.sent[index].lastPostMs = now()
            }
        }
    }

    /// Probe the contact's window, then the catch-up checkpoints after a day of empty
    /// windows, and open what is there in slot order.
    private func readContact(_ key: String) throws -> [String] {
        guard let index = state.contacts.firstIndex(where: { $0.nodeKey == key }) else { return [] }
        let cursor = state.contacts[index].cursor
        var present: [(Int64, Data)] = []
        for slot in (cursor + 1)...(cursor + Self.window) {
            if let object = try fetch(key, slot) { present.append((slot, object)) }
        }
        let lastCatchUp = state.contacts[index].lastCatchUpMs
        if present.isEmpty, lastCatchUp.map({ now() >= $0 + Self.dayMs }) ?? true {
            state.contacts[index].lastCatchUpMs = now()
            for step in Self.checkpoints {
                guard let found = try fetch(key, cursor + step) else { continue }
                var low = cursor + 1
                var high = cursor + step
                var lowest = (cursor + step, found)
                while low < high {
                    let middle = low + (high - low) / 2
                    if let object = try fetch(key, middle) {
                        lowest = (middle, object)
                        high = middle
                    } else {
                        low = middle + 1
                    }
                }
                present.append(lowest)
                if lowest.0 < cursor + step {
                    for slot in (lowest.0 + 1)...(cursor + step) {
                        if let object = try fetch(key, slot) { present.append((slot, object)) }
                    }
                }
                break
            }
        }
        var joined: [String] = []
        for (slot, object) in present.sorted(by: { $0.0 < $1.0 }) {
            guard let opened = try? PhoneSession.redacted({ try node.mailboxOpen(app: Self.app, object: object) }),
                  opened.signer == key else {
                break // An object that does not verify keeps the cursor before it.
            }
            if let id = try handle(opened, from: key) { joined.append(id) }
            state.contacts[index].cursor = slot
        }
        return joined
    }

    private func fetch(_ key: String, _ slot: Int64) throws -> Data? {
        guard slot >= 0 else { return nil }
        let address = try PhoneSession.redacted { try node.contactAddress(contactNodeKey: key, slot: UInt64(slot)) }
        return try PhoneSession.redacted { try node.mailboxGet(address: address) }
    }

    private func handle(_ opened: OpenedMailbox, from key: String) throws -> String? {
        let payload = Self.object(opened.payloadJson)
        guard let inviteId = payload["inviteId"] as? String else { return nil }
        let existing = state.received.firstIndex { $0.inviteId == inviteId }
        switch opened.purpose {
        case Self.invitePurpose:
            if payload["status"] as? String == "cancelled" {
                if let existing, state.received[existing].state == "pending" {
                    state.received[existing].state = "cancelled"
                }
                return nil
            }
            guard existing == nil, let database = payload["databaseId"] as? String,
                  let secret = payload["secret"] as? String,
                  let expires = (payload["expiresAt"] as? NSNumber)?.uint64Value else { return nil }
            state.received.append(ReceivedInvite(
                inviteId: inviteId, contact: key, databaseId: database, secret: secret,
                expiresAt: expires, state: "pending"
            ))
            return nil
        case Self.joinPurpose:
            guard let existing, state.received[existing].state == "accepted",
                  let link = payload["link"] as? String, link.hasPrefix("lastdb-read-v1.") else { return nil }
            let name = Self.databaseName(for: contact(key)?.name ?? "")
            let added = try PhoneSession.redacted { try node.acceptLink(link: link, name: name) }
            state.received[existing].state = "joined"
            return added.id
        default:
            return nil
        }
    }

    // MARK: Helpers

    /// A received database's name: letters, digits, `-` and `_`, as LastDB requires.
    static func databaseName(for contactName: String) -> String {
        let cleaned = contactName.unicodeScalars.map { scalar -> Character in
            CharacterSet.alphanumerics.contains(scalar) && scalar.isASCII ? Character(scalar) : "-"
        }
        let base = String(cleaned).trimmingCharacters(in: CharacterSet(charactersIn: "-"))
        return String((base.isEmpty ? "Contact" : base).prefix(57)) + receivedSuffix
    }

    /// `SHA-256("people-invite-response-v1" ‖ 0x00 ‖ secret bytes)`.
    static func responseAddress(secret: String) -> String {
        var data = Data("people-invite-response-v1".utf8)
        data.append(0)
        data.append(Self.bytes(hex: secret))
        return SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    static func randomHex() -> String {
        SymmetricKey(size: .bits256).withUnsafeBytes { Data($0) }.map { String(format: "%02x", $0) }.joined()
    }

    private static func bytes(hex: String) -> Data {
        var data = Data()
        var index = hex.startIndex
        while index < hex.endIndex, let next = hex.index(index, offsetBy: 2, limitedBy: hex.endIndex),
              let byte = UInt8(hex[index..<next], radix: 16) {
            data.append(byte)
            index = next
        }
        return data
    }

    static func object(_ json: String) -> [String: Any] {
        guard let data = json.data(using: .utf8),
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return [:] }
        return object
    }

    private func save() throws {
        let data = try JSONEncoder().encode(state)
        try data.write(to: stateURL, options: [.atomic, .completeFileProtection])
    }
}
