import Foundation

/// One comment on a post. Its key is the post's hash and a time-ordered range.
struct FeedComment: Identifiable, Equatable, Sendable {
    var id: String { range }
    var range: String
    var author: String
    var text: String
    var createdAt: String
}

/// One post in Family or Friends, with its comments and reaction counts.
struct FeedPost: Identifiable, Equatable, Sendable {
    var id: String { database + "/" + postId }
    var database: String
    var databaseName: String
    var postId: String
    var title: String
    var body: String
    var comments: [FeedComment]
    var reactions: [String: Int]
    /// This node's own reaction, if it reacted.
    var mine: String?
}

/// What the feed proof checked on the paired phone. No secret is a field.
struct FeedProof: Codable, Equatable, Sendable {
    var firstChangedFamily: Bool
    var quietTurnSkippedAll: Bool
    var changedAfterComment: Bool
    var commentRead: Bool
    var reactionRead: Bool
    var commentDeleted: Bool
    var secondDeleteFound: Bool
    /// Diagnostics: what the turns after the comment returned.
    var afterCommentTurns: [String]

    enum CodingKeys: String, CodingKey {
        case firstChangedFamily = "first_changed_family"
        case quietTurnSkippedAll = "quiet_turn_skipped_all"
        case changedAfterComment = "changed_after_comment"
        case commentRead = "comment_read"
        case reactionRead = "reaction_read"
        case commentDeleted = "comment_deleted"
        case secondDeleteFound = "second_delete_found"
        case afterCommentTurns = "after_comment_turns"
    }
}

/// Family and Friends on an open node. Comments and reactions are records in
/// the post's own database; a member's comment arrives as a proposal that
/// the owner's node accepts, and the owner can delete any of them. A refresh
/// asks the relay which databases changed and reloads only those.
final class FeedNode: @unchecked Sendable {
    static let commentSchema = "social/Comment"
    static let reactionSchema = "social/Reaction"
    static let reactionKinds = ["like", "love", "laugh", "wow", "sad", "care"]

    let node: Node
    let nodeKey: String
    private(set) var databases: [DatabaseInfo] = []
    /// What the last write returned: a revision, or `pending:<id>` for a member's proposal.
    private(set) var lastWrite = ""

    init(node: Node) throws {
        self.node = node
        nodeKey = try PhoneSession.redacted { try node.nodeKey() }
        try loadDatabases()
    }

    /// The paired node when this phone is paired, else this phone's own node,
    /// else nil.
    static func openCurrent() throws -> FeedNode? {
        if let stored = try PairedSeedStore.load() {
            PhoneSession.enablePairing()
            let node = try PhoneSession.redacted {
                try Node.openPaired(
                    dataDir: PhoneSession.pairedHomeURL().path,
                    relayUrl: PhoneSession.relayURL(),
                    seed: stored.seed,
                    expiresMs: stored.expiresMs
                )
            }
            return try FeedNode(node: node)
        }
        let home = try PhoneSession.homeURL(create: false)
        guard FileManager.default.fileExists(atPath: home.appendingPathComponent("identity.key").path) else {
            return nil
        }
        PhoneSession.suppressRecoveryPhraseLogging()
        let node = try PhoneSession.redacted { try Node.open(dataDir: home.path, relayUrl: PhoneSession.relayURL()) }
        return try FeedNode(node: node)
    }

    func close() {
        try? node.close()
    }

    /// Family, Friends, then the databases contacts shared with this phone.
    private func loadDatabases() throws {
        let listed = try PhoneSession.redacted { try node.listDatabases() }
        databases = [PhoneSession.familyName, PhoneSession.friendsName].compactMap { name in
            listed.first(where: { $0.name == name })
        } + listed.filter { $0.name.hasSuffix(Sharing.receivedSuffix) }
    }

    /// One sync turn. Returns the ids of the databases whose turn ran, the
    /// ones that may have changed; a relay that does not report changes
    /// returns every database.
    func sync() throws -> [String] {
        let changed = try PhoneSession.redacted { try node.syncChanged() }
        try loadDatabases()
        return changed
    }

    /// Refresh `posts`: one sync turn, then reload only the databases it named.
    func refresh(_ posts: inout [String: [FeedPost]]) throws -> [String] {
        let changed = try sync()
        for database in databases where changed.contains(database.id) || posts[database.id] == nil {
            posts[database.id] = try load(database)
        }
        return changed
    }

    /// Every post this phone can read. A database still restoring is skipped.
    func loadAll() -> [FeedPost] {
        databases.flatMap { (try? load($0)) ?? [] }
    }

    func load(_ database: DatabaseInfo) throws -> [FeedPost] {
        let keys = try PhoneSession.redacted {
            try node.listRecords(database: database.id, schema: PhoneSession.postSchema)
        }
        let commentKeys = try PhoneSession.redacted {
            try node.listRecords(database: database.id, schema: Self.commentSchema)
        }
        let reactionKeys = try PhoneSession.redacted {
            try node.listRecords(database: database.id, schema: Self.reactionSchema)
        }
        var posts: [FeedPost] = []
        for key in keys {
            guard let row = try get(database.id, PhoneSession.postSchema, key.hash, key.range) else { continue }
            let fields = Self.object(row.recordJson)
            let target = Self.targetHash(key.hash)
            var post = FeedPost(
                database: database.id,
                databaseName: database.name,
                postId: key.hash,
                title: fields["title"] as? String ?? "",
                body: fields["body"] as? String ?? "",
                comments: [],
                reactions: [:]
            )
            for comment in commentKeys where comment.hash == target {
                guard let range = comment.range,
                      let row = try get(database.id, Self.commentSchema, comment.hash, range) else { continue }
                let fields = Self.object(row.recordJson)
                post.comments.append(FeedComment(
                    range: range,
                    author: fields["author_id"] as? String ?? "",
                    text: fields["social_comment_text"] as? String ?? "",
                    createdAt: fields["created_at"] as? String ?? ""
                ))
            }
            post.comments.sort { $0.range < $1.range }
            for reaction in reactionKeys where reaction.hash == target {
                guard let range = reaction.range,
                      let row = try get(database.id, Self.reactionSchema, reaction.hash, range),
                      let kind = Self.object(row.recordJson)["kind"] as? String else { continue }
                post.reactions[kind, default: 0] += 1
                if range == nodeKey { post.mine = kind }
            }
            posts.append(post)
        }
        return posts.sorted { $0.postId > $1.postId }
    }

    /// Write a comment on `post`. Returns its range key.
    @discardableResult
    func comment(on post: FeedPost, text: String) throws -> String {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { throw PhoneError("a comment has text") }
        let range = PhoneSession.uuid7()
        let fields: [String: Any] = [
            "target": Self.target(post),
            "author_id": nodeKey,
            "social_comment_text": trimmed,
            "created_at": PhoneSession.timestamp(),
        ]
        try put(post.database, Self.commentSchema, Self.targetHash(post.postId), range, fields)
        return range
    }

    /// Set this node's reaction to `post`. One reaction per person: a new kind replaces the old.
    func react(to post: FeedPost, kind: String) throws {
        guard Self.reactionKinds.contains(kind) else { throw PhoneError("unknown reaction") }
        let fields: [String: Any] = [
            "target": Self.target(post),
            "kind": kind,
            "created_at": PhoneSession.timestamp(),
        ]
        try put(post.database, Self.reactionSchema, Self.targetHash(post.postId), nodeKey, fields)
    }

    /// The owner's delete of one comment. False when it is already gone.
    @discardableResult
    func deleteComment(_ comment: FeedComment, on post: FeedPost) throws -> Bool {
        try PhoneSession.redacted {
            try node.deleteRecord(
                database: post.database,
                schema: Self.commentSchema,
                hash: Self.targetHash(post.postId),
                range: comment.range
            )
        }
    }

    private func get(_ database: String, _ schema: String, _ hash: String, _ range: String?) throws -> StoredRecord? {
        try PhoneSession.redacted {
            try node.getRecord(database: database, schema: schema, hash: hash, range: range)
        }
    }

    private func put(_ database: String, _ schema: String, _ hash: String, _ range: String, _ fields: [String: Any]) throws {
        let json = try PhoneSession.jsonObject(fields)
        lastWrite = try PhoneSession.redacted {
            try node.putRecord(write: RecordWrite(
                database: database,
                schema: schema,
                hash: hash,
                range: range,
                recordJson: json,
                file: nil,
                inlineFile: nil
            ))
        }
    }

    static func targetHash(_ postId: String) -> String {
        PhoneSession.postSchema + ":" + postId
    }

    private static func target(_ post: FeedPost) -> [String: String] {
        ["database": post.database, "schema": PhoneSession.postSchema, "key": post.postId]
    }

    private static func object(_ json: String) -> [String: Any] {
        guard let data = json.data(using: .utf8),
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return [:]
        }
        return object
    }
}

extension PhoneSession {
    static func feedProofURL() throws -> URL {
        try supportRoot().appendingPathComponent("feed-proof.json")
    }

    /// The feed proof on the paired phone: the relay reports Family changed on
    /// the first turn, a quiet turn skips every database, a comment and a
    /// reaction read back, the comment's database is reported changed, and
    /// the owner's delete removes the comment.
    static func proveFeed() throws -> FeedProof {
        guard let feed = try FeedNode.openCurrent() else {
            throw PhoneError("this phone has no node for the feed")
        }
        defer { feed.close() }
        guard let family = feed.databases.first(where: { $0.name == familyName }) else {
            throw PhoneError("the feed has no Family")
        }
        let first = try feed.sync()
        // The first turn learns the relay revision and the second the versions;
        // a later quiet turn skips every database.
        var quiet = false
        let label: (String) -> String = { id in
            feed.databases.first(where: { $0.id == id }).map { $0.name == familyName ? "family" : "friends" } ?? "other"
        }
        var lastRan = ""
        var quietAfter = 0
        for _ in 0..<20 where !quiet {
            quietAfter += 1
            let ran = try feed.sync()
            quiet = ran.isEmpty
            lastRan = ran.map(label).joined(separator: ",")
        }
        guard var post = try feed.load(family).first else {
            throw PhoneError("Family has no post for the feed proof")
        }
        let range = try feed.comment(on: post, text: "A synthetic comment.")
        try feed.react(to: post, kind: "love")
        var turns: [String] = []
        var afterComment: [String] = []
        for _ in 0..<3 where !afterComment.contains(family.id) {
            afterComment = try feed.sync()
            turns.append(afterComment.map(label).joined(separator: ","))
        }
        post = try feed.load(family).first(where: { $0.postId == post.postId }) ?? post
        let commentRead = post.comments.contains { $0.range == range && $0.text == "A synthetic comment." }
        let reactionRead = post.reactions["love"] == 1 && post.mine == "love"
        guard let written = post.comments.first(where: { $0.range == range }) else {
            throw PhoneError("the comment did not read back")
        }
        let deleted = try feed.deleteComment(written, on: post)
        _ = try feed.sync()
        let after = try feed.load(family).first(where: { $0.postId == post.postId })
        let gone = deleted && !(after?.comments.contains { $0.range == range } ?? true)
        let again = try feed.deleteComment(written, on: post)
        let proof = FeedProof(
            firstChangedFamily: first.contains(family.id),
            quietTurnSkippedAll: quiet,
            changedAfterComment: afterComment.contains(family.id),
            commentRead: commentRead,
            reactionRead: reactionRead,
            commentDeleted: gone,
            secondDeleteFound: again,
            afterCommentTurns: turns + ["quiet after \(quietAfter) turns, last ran: \(lastRan)"]
        )
        let data = try JSONEncoder().encode(proof)
        try data.write(to: feedProofURL(), options: .atomic)
        return proof
    }
}
