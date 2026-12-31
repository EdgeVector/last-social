import SwiftUI

/// Family and Friends posts with comments and reactions. While it is on screen it
/// syncs every few seconds, and it reloads only the databases that changed.
struct FeedView: View {
    @State private var feed: FeedNode?
    @State private var posts: [String: [FeedPost]] = [:]
    @State private var drafts: [String: String] = [:]
    @State private var busy = false
    @State private var errorText: String?
    @State private var proposed = 0
    @State private var declined = 0
    @Environment(\.scenePhase) private var phase

    var body: some View {
        List {
            if let errorText {
                Section {
                    Text(errorText).accessibilityIdentifier("feed-error")
                }
            }
            if proposed > 0 {
                Section {
                    Text("Waiting for the owner to accept \(proposed) of your changes.")
                        .accessibilityIdentifier("feed-proposed")
                }
            }
            if declined > 0 {
                Section {
                    Text("The owner did not accept \(declined) of your changes.")
                        .accessibilityIdentifier("feed-declined")
                    Button("OK") {
                        feed?.forgetDeclined()
                        declined = 0
                    }
                }
            }
            ForEach(feed?.databases ?? [], id: \.id) { database in
                Section(database.name) {
                    let list = posts[database.id] ?? []
                    if list.isEmpty {
                        Text("No posts yet.")
                    }
                    ForEach(list) { post in
                        postView(post)
                    }
                }
            }
        }
        .navigationTitle("Feed")
        .refreshable { _ = await refresh() }
        .overlay {
            if busy && posts.isEmpty { ProgressView("Syncing") }
        }
        .task(id: phase) {
            guard phase == .active else { return }
            if feed == nil { await open() }
            while feed != nil {
                let pause = await refresh()
                try? await Task.sleep(for: pause)
                if Task.isCancelled { return }
            }
        }
        .onDisappear {
            feed?.close()
            feed = nil
        }
    }

    @ViewBuilder
    private func postView(_ post: FeedPost) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            if !post.title.isEmpty {
                Text(post.title).font(.headline)
            }
            Text(post.body)
            HStack {
                ForEach(["like", "love", "laugh"], id: \.self) { kind in
                    Button {
                        act { try $0.react(to: post, kind: kind) }
                    } label: {
                        Text("\(Self.symbol(kind)) \(post.reactions[kind] ?? 0)")
                            .fontWeight(post.mine == kind ? .bold : .regular)
                    }
                    .buttonStyle(.bordered)
                    .accessibilityIdentifier("react-\(kind)")
                }
            }
            ForEach(post.comments) { comment in
                Text(comment.text)
                    .font(.callout)
                    .swipeActions {
                        Button("Delete", role: .destructive) {
                            act { try $0.deleteComment(comment, on: post) }
                        }
                    }
            }
            HStack {
                TextField("Comment", text: Binding(
                    get: { drafts[post.id] ?? "" },
                    set: { drafts[post.id] = $0 }
                ))
                .accessibilityIdentifier("comment-field")
                Button("Send") {
                    let text = drafts[post.id] ?? ""
                    drafts[post.id] = ""
                    act { try $0.comment(on: post, text: text) }
                }
                .disabled((drafts[post.id] ?? "").trimmingCharacters(in: .whitespaces).isEmpty)
            }
        }
        .padding(.vertical, 4)
    }

    private static func symbol(_ kind: String) -> String {
        ["like": "👍", "love": "❤️", "laugh": "😂"][kind] ?? kind
    }

    private func open() async {
        busy = true
        defer { busy = false }
        do {
            let opened = try await Task.detached { try PhoneSession.onCoreStack { try FeedNode.openCurrent() } }.value
            guard let opened else {
                errorText = "Set up, restore, or pair this phone first."
                return
            }
            feed = opened
        } catch {
            errorText = PhoneSession.redact(error.localizedDescription)
        }
    }

    /// One sync and reload. Returns how long to wait before the next.
    @discardableResult
    private func refresh() async -> Duration {
        guard let feed else { return .seconds(5) }
        do {
            let next = try await Task.detached {
                try PhoneSession.onCoreStack { () throws -> FeedTurn in
                    // Open what contacts posted first, so a database joined now loads this turn.
                    _ = try? Sharing(node: feed.node, stateURL: Sharing.stateURL(for: feed.nodeKey)).poll()
                    return try feed.refresh()
                }
            }.value
            posts = next.posts
            proposed = next.waiting
            declined = next.declined
            errorText = next.trouble
            return next.pause
        } catch {
            errorText = PhoneSession.redact(error.localizedDescription)
            return .seconds(5)
        }
    }

    /// Write, then refresh: the write's own database is reported changed.
    private func act(_ work: @escaping @Sendable (FeedNode) throws -> Void) {
        guard let feed else { return }
        Task {
            do {
                try await Task.detached { try PhoneSession.onCoreStack { try work(feed) } }.value
                await refresh()
            } catch {
                errorText = PhoneSession.redact(error.localizedDescription)
            }
        }
    }
}
