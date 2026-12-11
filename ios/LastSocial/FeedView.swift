import SwiftUI

/// Family and Friends posts with comments and reactions. Pull to refresh asks
/// the relay which databases changed and reloads only those.
struct FeedView: View {
    @State private var feed: FeedNode?
    @State private var posts: [String: [FeedPost]] = [:]
    @State private var drafts: [String: String] = [:]
    @State private var busy = false
    @State private var errorText: String?

    var body: some View {
        List {
            if let errorText {
                Section {
                    Text(errorText).accessibilityIdentifier("feed-error")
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
        .refreshable { await refresh() }
        .overlay {
            if busy && posts.isEmpty { ProgressView("Syncing") }
        }
        .task { await open() }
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
            await refresh()
        } catch {
            errorText = PhoneSession.redact(error.localizedDescription)
        }
    }

    private func refresh() async {
        guard let feed else { return }
        let snapshot = posts
        do {
            posts = try await Task.detached {
                try PhoneSession.onCoreStack { () throws -> [String: [FeedPost]] in
                    var next = snapshot
                    // Open what contacts posted first, so a database joined now loads this turn.
                    _ = try? Sharing(node: feed.node, stateURL: Sharing.stateURL(for: feed.nodeKey)).poll()
                    _ = try feed.refresh(&next)
                    return next
                }
            }.value
            errorText = nil
        } catch {
            errorText = PhoneSession.redact(error.localizedDescription)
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
