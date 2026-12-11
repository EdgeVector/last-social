import CoreImage.CIFilterBuiltins
import SwiftUI

/// Contacts and invites. Your contact code is your node key: show it as a QR code, scan
/// or paste a friend's, then invite them to Friends or Family. They get access for 7 days
/// after they accept; access ends by itself.
struct PeopleView: View {
    @State private var feed: FeedNode?
    @State private var sharing: Sharing?
    @State private var state = SharingState()
    @State private var newCode = ""
    @State private var newName = ""
    @State private var scanning = false
    @State private var busy = false
    @State private var errorText: String?

    var body: some View {
        List {
            if let errorText {
                Section { Text(errorText).accessibilityIdentifier("people-error") }
            }
            if let sharing {
                Section("Your contact code") {
                    if let image = Self.qr(sharing.code) {
                        Image(uiImage: image)
                            .interpolation(.none)
                            .resizable()
                            .scaledToFit()
                            .frame(maxWidth: 220)
                            .frame(maxWidth: .infinity)
                    }
                    Text(sharing.code)
                        .font(.caption.monospaced())
                        .textSelection(.enabled)
                        .accessibilityIdentifier("contact-code")
                }
            }
            Section("Add a contact") {
                TextField("Their contact code", text: $newCode)
                    .font(.caption.monospaced())
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .accessibilityIdentifier("contact-code-field")
                TextField("Name", text: $newName)
                if QRScannerView.available {
                    Button(scanning ? "Stop scanning" : "Scan their code") { scanning.toggle() }
                    if scanning {
                        QRScannerView { text in
                            newCode = text
                            scanning = false
                        }
                        .frame(height: 240)
                    }
                }
                Button("Add") {
                    let code = newCode
                    let name = newName
                    act { try $0.addContact(code: code, name: name) }
                    newCode = ""
                    newName = ""
                }
                .disabled(newCode.trimmingCharacters(in: .whitespaces).isEmpty)
            }
            Section("Contacts") {
                if state.contacts.isEmpty { Text("No contacts yet.") }
                ForEach(state.contacts) { contact in
                    VStack(alignment: .leading, spacing: 6) {
                        Text(contact.name).font(.headline)
                        Text(contact.nodeKey.prefix(16) + "…").font(.caption.monospaced())
                        HStack {
                            ForEach(feed?.databases.filter { !$0.name.hasSuffix(Sharing.receivedSuffix) } ?? [],
                                    id: \.id) { database in
                                Button("Invite to \(database.name)") {
                                    act { try $0.invite(contact.nodeKey, to: database) }
                                }
                                .buttonStyle(.bordered)
                            }
                        }
                    }
                }
            }
            Section("Invites for you") {
                let open = state.received.filter { $0.state != "joined" }
                if open.isEmpty { Text("No invites.") }
                ForEach(open) { invite in
                    HStack {
                        VStack(alignment: .leading) {
                            Text("From \(name(of: invite.contact))")
                            Text(status(invite)).font(.caption)
                        }
                        Spacer()
                        if invite.state == "pending" {
                            Button("Accept") { act { try $0.accept(invite.inviteId) } }
                                .buttonStyle(.borderedProminent)
                        }
                    }
                }
            }
            Section("Invites you sent") {
                if state.sent.isEmpty { Text("None sent.") }
                ForEach(state.sent) { invite in
                    VStack(alignment: .leading) {
                        Text("\(name(of: invite.contact)) · \(invite.databaseName)")
                        Text(status(invite)).font(.caption)
                    }
                }
            }
        }
        .navigationTitle("People")
        .refreshable { await poll() }
        .overlay { if busy && sharing == nil { ProgressView() } }
        .task { await open() }
        .onDisappear {
            feed?.close()
            feed = nil
            sharing = nil
        }
    }

    private func name(of key: String) -> String {
        state.contacts.first { $0.nodeKey == key }?.name ?? String(key.prefix(12))
    }

    private func status(_ invite: ReceivedInvite) -> String {
        switch invite.state {
        case "pending": return "Expires \(Self.date(invite.expiresAt))"
        case "accepted": return "Accepted; waiting for access"
        case "cancelled": return "Cancelled"
        default: return invite.state
        }
    }

    private func status(_ invite: SentInvite) -> String {
        switch invite.state {
        case "accepted": return "Access until \(Self.date(invite.grantUntilMs ?? invite.expiresAt))"
        case "expired": return "Expired"
        default: return "Waiting; expires \(Self.date(invite.expiresAt))"
        }
    }

    private static func date(_ ms: UInt64) -> String {
        Date(timeIntervalSince1970: Double(ms) / 1000).formatted(date: .abbreviated, time: .shortened)
    }

    private static func qr(_ text: String) -> UIImage? {
        let filter = CIFilter.qrCodeGenerator()
        filter.message = Data(text.utf8)
        guard let output = filter.outputImage?.transformed(by: CGAffineTransform(scaleX: 8, y: 8)),
              let image = CIContext().createCGImage(output, from: output.extent) else { return nil }
        return UIImage(cgImage: image)
    }

    private func open() async {
        busy = true
        defer { busy = false }
        do {
            let opened = try await Task.detached { () -> (FeedNode, Sharing)? in
                try PhoneSession.onCoreStack { () -> (FeedNode, Sharing)? in
                    guard let feed = try FeedNode.openCurrent() else { return nil }
                    return (feed, try Sharing(node: feed.node, stateURL: Sharing.stateURL(for: feed.nodeKey)))
                }
            }.value
            guard let opened else {
                errorText = "Set up, restore, or pair this phone first."
                return
            }
            (feed, sharing) = opened
            state = opened.1.state
            await poll()
        } catch {
            errorText = PhoneSession.redact(error.localizedDescription)
        }
    }

    private func poll() async {
        act { try $0.poll() }
    }

    private func act(_ work: @escaping @Sendable (Sharing) throws -> Void) {
        guard let sharing else { return }
        Task {
            do {
                let next = try await Task.detached { () -> SharingState in
                    try PhoneSession.onCoreStack { () throws -> SharingState in
                        try work(sharing)
                        return sharing.state
                    }
                }.value
                state = next
                errorText = nil
            } catch {
                state = sharing.state
                errorText = PhoneSession.redact(error.localizedDescription)
            }
        }
    }
}
