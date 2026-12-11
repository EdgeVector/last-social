import Foundation

/// What the sharing proof checked. No secret is a field.
struct SharingProof: Codable, Equatable, Sendable {
    var slotsPosted: Int
    var invitesReceived: Int
    var grantDays: Double
    var joined: Bool
    var postRead: Bool
    var role: String
    var commentWasProposal: Bool
    var commentAccepted: Bool
    var ownerDeleteReached: Bool
    var turns: Int

    enum CodingKeys: String, CodingKey {
        case slotsPosted = "slots_posted"
        case invitesReceived = "invites_received"
        case grantDays = "grant_days"
        case joined
        case postRead = "post_read"
        case role
        case commentWasProposal = "comment_was_proposal"
        case commentAccepted = "comment_accepted"
        case ownerDeleteReached = "owner_delete_reached"
        case turns
    }
}

extension PhoneSession {
    static func sharingProofURL() throws -> URL {
        try supportRoot().appendingPathComponent("sharing-proof.json")
    }

    /// The sharing proof: this phone's node invites a second node (a friend's phone, in its
    /// own home on this device) to Friends. The invite is re-posted on day 2 and day 3 and
    /// picked up once; the friend accepts; this node grants `submit` for 7 days and sends
    /// the read link; the friend joins, reads the post and comments; this node accepts the
    /// comment and then deletes it, and the friend sees it gone.
    static func proveSharing() throws -> SharingProof {
        try onCoreStack { try proveSharingOnCoreStack() }
    }

    private static func proveSharingOnCoreStack() throws -> SharingProof {
        guard let owner = try FeedNode.openCurrent() else {
            throw PhoneError("this phone has no node to share from")
        }
        defer { owner.close() }
        guard let friends = owner.databases.first(where: { $0.name == friendsName }) else {
            throw PhoneError("this phone has no Friends")
        }
        let friendHome = try supportRoot().appendingPathComponent("sharing-friend-home")
        try? FileManager.default.removeItem(at: friendHome)
        try FileManager.default.createDirectory(at: friendHome, withIntermediateDirectories: true)
        let friendNode = try redacted { try Node.open(dataDir: friendHome.path, relayUrl: relayURL()) }
        var urls: [URL] = []
        defer {
            try? friendNode.close()
            try? FileManager.default.removeItem(at: friendHome)
            urls.forEach { try? FileManager.default.removeItem(at: $0) }
        }
        let ownerSide = try Sharing(node: owner.node, stateURL: Sharing.stateURL(for: owner.nodeKey))
        let friendCode = try redacted { try friendNode.mailboxIdentity().nodeKey }
        let friendSide = try Sharing(node: friendNode, stateURL: Sharing.stateURL(for: friendCode))
        urls = [try Sharing.stateURL(for: owner.nodeKey), try Sharing.stateURL(for: friendCode)]

        // Contact-first: each phone adds the other's code.
        try ownerSide.addContact(code: friendSide.code, name: "Friend")
        try friendSide.addContact(code: ownerSide.code, name: "Owner")

        let postId = "share-\(uuid7())"
        let post = try jsonObject([
            "album_id": "", "body": "For friends.", "created_at": timestamp(),
            "kind": "text", "title": "shared", "updated_at": timestamp(),
        ])
        _ = try redacted {
            try owner.node.putRecord(write: RecordWrite(
                database: friends.id, schema: postSchema, hash: postId, range: nil,
                recordJson: post, file: nil, inlineFile: nil
            ))
        }

        // Day 1: invite. Day 2 and day 3: the owner's pass re-posts it at the next slot.
        let start = ownerSide.now()
        let invite = try ownerSide.invite(friendSide.code, to: friends)
        ownerSide.now = { start + Sharing.dayMs + 60_000 }
        try ownerSide.poll()
        ownerSide.now = { start + 2 * Sharing.dayMs + 120_000 }
        try ownerSide.poll()
        ownerSide.now = { UInt64(Date().timeIntervalSince1970 * 1000) }
        let slotsPosted = Int(ownerSide.contact(friendSide.code)?.slot ?? 0)

        // The friend's pass opens the invite once and accepts it.
        try friendSide.poll()
        let received = friendSide.state.received.filter { $0.inviteId == invite.inviteId }
        guard received.count == 1 else { throw PhoneError("the friend did not receive the invite once") }
        try friendSide.accept(invite.inviteId)

        // The owner's pass grants 7 days and posts the read link; the friend's pass joins.
        try ownerSide.poll()
        guard let sent = ownerSide.state.sent.first(where: { $0.inviteId == invite.inviteId }),
              sent.state == "accepted", let until = sent.grantUntilMs else {
            throw PhoneError("the owner did not answer the acceptance")
        }
        let grantDays = Double(until - start) / Double(Sharing.dayMs)
        var turns = 0
        func turn(_ node: Node) throws {
            turns += 1
            _ = try redacted { try node.syncChanged() }
        }
        try turn(owner.node)
        let joinedIds = try friendSide.poll()
        guard joinedIds == [friends.id] else { throw PhoneError("the friend did not join Friends") }

        let friendFeed = try FeedNode(node: friendNode)
        var shared: FeedPost?
        for _ in 0..<40 where shared == nil {
            try turn(owner.node)
            try turn(friendNode)
            shared = friendFeed.loadAll().first { $0.database == friends.id && $0.postId == postId }
        }
        guard let shared else { throw PhoneError("the friend did not read the shared post") }
        let role = try redacted { try friendNode.databaseRole(database: friends.id) } ?? "none"

        // The friend's comment is a proposal; the owner's node accepts it.
        let range = try friendFeed.comment(on: shared, text: "Lovely.")
        let pending = friendFeed.lastWrite.hasPrefix("pending:")
        var accepted = false
        for _ in 0..<40 where !accepted {
            try turn(friendNode)
            try turn(owner.node)
            accepted = try owner.load(friends).first { $0.postId == postId }?
                .comments.contains { $0.range == range } ?? false
        }
        var seen = false
        for _ in 0..<40 where accepted && !seen {
            try turn(owner.node)
            try turn(friendNode)
            seen = friendFeed.loadAll().first { $0.postId == postId }?
                .comments.contains { $0.range == range } ?? false
        }

        // The owner deletes it; the friend sees it gone.
        var gone = false
        if seen, let ownerPost = try owner.load(friends).first(where: { $0.postId == postId }),
           let comment = ownerPost.comments.first(where: { $0.range == range }),
           try owner.deleteComment(comment, on: ownerPost) {
            for _ in 0..<40 where !gone {
                try turn(owner.node)
                try turn(friendNode)
                gone = !(friendFeed.loadAll().first { $0.postId == postId }?
                    .comments.contains { $0.range == range } ?? true)
            }
        }
        let proof = SharingProof(
            slotsPosted: slotsPosted, invitesReceived: received.count, grantDays: grantDays,
            joined: true, postRead: true, role: role, commentWasProposal: pending,
            commentAccepted: accepted && seen, ownerDeleteReached: gone, turns: turns
        )
        try JSONEncoder().encode(proof).write(to: sharingProofURL(), options: .atomic)
        return proof
    }
}
