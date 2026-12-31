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

/// What one refresh of the feed found.
struct FeedTurn: Sendable {
    let posts: [String: [FeedPost]]
    /// Writes of this phone that wait for an owner's decision.
    let waiting: Int
    /// Writes that an owner did not accept, and the person has not read about yet.
    let declined: Int
    /// What to tell the person about the sync, or nil when every database synced.
    let trouble: String?
    /// How long to wait before the next refresh.
    let pause: Duration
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
    /// Writes the owner of the database has yet to decide on: mutation id to database id.
    /// Kept beside the app's settings, because a decision can take longer than one visit.
    private var proposed: [String: String] {
        didSet { UserDefaults.standard.set(proposed, forKey: proposedKey) }
    }
    private let proposedKey: String
    /// How many writes an owner did not accept, until the person has read it.
    private var declined: Int {
        didSet { UserDefaults.standard.set(declined, forKey: declinedKey) }
    }
    private let declinedKey: String
    private let proposals = NSLock()
    /// One refresh at a time, so an older one never replaces what a newer one read.
    private let turn = NSLock()
    private var posts: [String: [FeedPost]] = [:]
    /// How far this feed has read each database's change list.
    private var heard: [String: (list: String, through: UInt64)] = [:]

    init(node: Node) throws {
        self.node = node
        nodeKey = try PhoneSession.redacted { try node.nodeKey() }
        proposedKey = "proposed-writes-\(nodeKey.prefix(16))"
        proposed = UserDefaults.standard.dictionary(forKey: proposedKey) as? [String: String] ?? [:]
        declinedKey = "declined-writes-\(nodeKey.prefix(16))"
        declined = UserDefaults.standard.integer(forKey: declinedKey)
        try loadDatabases()
    }

    /// The paired node when this phone is paired, else this phone's own node,
    /// else nil.
    static func openCurrent() throws -> FeedNode? {
        if let stored = try PairedSeedStore.load() {
            PhoneSession.enablePairing()
            let node = try PhoneSession.redacted {
                try Node.openWithSeed(
                    dataDir: PhoneSession.pairedHomeURL().path,
                    relayUrl: PhoneSession.relayURL(),
                    seed: stored.seed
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
        // A database that a restore brought back can have no name here, so its id finds it.
        let ids = (try? PhoneSession.databaseIds(from: PhoneSession.supportRoot())) ?? []
        databases = [PhoneSession.familyName, PhoneSession.friendsName].enumerated().compactMap { place, name in
            let found = listed.first(where: { ids.indices.contains(place) && $0.id == ids[place] })
                ?? listed.first(where: { $0.name == name })
            return found.map { DatabaseInfo(id: $0.id, name: name) }
        } + listed.filter { $0.name.hasSuffix(Sharing.receivedSuffix) }
    }

    /// Send what this phone wrote and read what others wrote, then reload the
    /// databases whose records changed. A sync that fails never hides what is on this phone.
    func refresh() throws -> FeedTurn {
        turn.lock()
        defer { turn.unlock() }
        let report = Result { try PhoneSession.redacted { try node.sync(budgetMs: 5000) } }
        try loadDatabases()
        for database in databases {
            let news = try PhoneSession.redacted {
                try node.changes(database: database.id, after: heard[database.id]?.through ?? 0)
            }
            let same = heard[database.id]?.list == news.id
            if !same || news.gap || !news.changes.isEmpty || posts[database.id] == nil {
                posts[database.id] = try load(database)
            }
            heard[database.id] = (news.id, news.head)
        }
        settleProposals()
        let counts = proposals.withLock { (proposed.count, declined) }
        var pause = Duration.seconds(5)
        if case let .success(done) = report { pause = min(.milliseconds(done.nextInMs), pause) }
        return FeedTurn(
            posts: posts, waiting: counts.0, declined: counts.1,
            trouble: PhoneSession.trouble(in: report, for: databases), pause: pause
        )
    }

    /// Ask what became of each proposal. One in a database that left this phone gets no answer.
    private func settleProposals() {
        for (mutation, database) in proposals.withLock({ proposed }) {
            guard databases.contains(where: { $0.id == database }) else {
                proposals.withLock { proposed[mutation] = nil }
                continue
            }
            let state = try? PhoneSession.redacted { try node.writeStatus(database: database, mutationId: mutation) }
            guard let state, state != .pending else { continue }
            proposals.withLock {
                proposed[mutation] = nil
                if state == .notAccepted { declined += 1 }
            }
        }
    }

    /// The person has read that some writes were not accepted.
    func forgetDeclined() { proposals.withLock { declined = 0 } }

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

    /// The owner's delete of one comment. One that is already gone is no error.
    func deleteComment(_ comment: FeedComment, on post: FeedPost) throws {
        let result = try PhoneSession.redacted {
            try node.deleteRecord(
                database: post.database,
                schema: Self.commentSchema,
                hash: Self.targetHash(post.postId),
                range: comment.range
            )
        }
        if case let .pending(mutation) = result { proposals.withLock { proposed[mutation] = post.database } }
    }

    private func get(_ database: String, _ schema: String, _ hash: String, _ range: String?) throws -> StoredRecord? {
        try PhoneSession.redacted {
            try node.getRecord(database: database, schema: schema, hash: hash, range: range)
        }
    }

    private func put(_ database: String, _ schema: String, _ hash: String, _ range: String, _ fields: [String: Any]) throws {
        let json = try PhoneSession.jsonObject(fields)
        let result = try PhoneSession.redacted {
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
        if case let .pending(mutation) = result { proposals.withLock { proposed[mutation] = database } }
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
