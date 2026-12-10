import SwiftUI
import UIKit

struct RootView: View {
    @State private var session: PhoneSession?
    @State private var setup: PhoneSetup?
    @State private var phrase = ""
    @State private var busy = false
    @State private var errorText: String?
    @State private var showRestore = false

    var body: some View {
        NavigationStack {
            List {
                Section {
                    Button("Set up on this phone") {
                        startSetup()
                    }
                    .disabled(busy || setup != nil || session != nil || !phrase.isEmpty)
                    .accessibilityIdentifier("setup-button")

                    Button("Restore on this phone") {
                        showRestore = true
                    }
                    .disabled(busy || setup != nil)
                    .accessibilityIdentifier("restore-button")
                } footer: {
                    Text("A new phone makes its own node. It does not log in.")
                }

                if busy {
                    Section {
                        ProgressView(phrase.isEmpty ? "Setting up" : "Saving this phone")
                    }
                }

                if let errorText {
                    Section {
                        Text(errorText)
                            .accessibilityIdentifier("setup-error")
                    }
                }

                if !phrase.isEmpty {
                    phraseSection
                }

                if let setup {
                    nodeSection(setup.report)
                    feedSection(setup)
                }
            }
            .navigationTitle("Last Social")
            .sheet(isPresented: $showRestore) {
                RestoreView { restored in
                    setup = restored
                    showRestore = false
                }
            }
        }
    }

    private var phraseSection: some View {
        Section("Recovery phrase") {
            Text("Write these words down. They stay on this screen until you confirm them.")
            Text(phrase)
                .font(.body.monospaced())
                .textSelection(.enabled)
                .accessibilityIdentifier("recovery-phrase")
            Button("I saved this phrase") {
                confirmPhrase()
            }
            .disabled(busy)
            .accessibilityIdentifier("confirm-phrase")
        }
    }

    @ViewBuilder
    private func nodeSection(_ report: PhoneReport) -> some View {
        Section("This phone") {
            Text(report.role == "restore"
                 ? "This phone restored Family and Friends. The seed stayed in the core."
                 : "The node is in Application Support. The seed stays in the core.")
            LabeledContent("Family") {
                Text(report.familyDatabase ? "Created" : "Missing")
            }
            LabeledContent("Friends") {
                Text(report.friendsDatabase ? "Created" : "Missing")
            }
            Text(report.deviceIdExcludedFromBackup
                 ? "The device id file is excluded from backup."
                 : "The device id file could not be excluded from backup.")
                .accessibilityIdentifier("device-id-backup")
        }
    }

    @ViewBuilder
    private func feedSection(_ setup: PhoneSetup) -> some View {
        Section("Feed") {
            if let image = UIImage(data: setup.imageJPEG) {
                Image(uiImage: image)
                    .resizable()
                    .scaledToFit()
                    .frame(maxHeight: 160)
                    .accessibilityIdentifier("photo-preview")
            }
            Text(setup.report.photoSHA256)
                .font(.caption.monospaced())
                .textSelection(.enabled)
                .accessibilityIdentifier("photo-sha")
            Text(postBody(setup.report))
                .accessibilityIdentifier("feed-post")
            Text("The photo key is the SHA-256 of the original. The thumbnail has no GPS.")
        }
    }

    private func startSetup() {
        busy = true
        errorText = nil
        DispatchQueue.global(qos: .userInitiated).async {
            do {
                let phone = PhoneSession()
                let words = try phone.openNewPhone()
                DispatchQueue.main.async {
                    session = phone
                    phrase = words
                    busy = false
                }
            } catch {
                DispatchQueue.main.async {
                    errorText = PhoneSession.redact(error.localizedDescription)
                    busy = false
                }
            }
        }
    }

    private func confirmPhrase() {
        guard let session else { return }
        busy = true
        errorText = nil
        phrase.removeAll(keepingCapacity: false)
        DispatchQueue.global(qos: .userInitiated).async {
            do {
                let created = try session.confirmAndFinish()
                DispatchQueue.main.async {
                    setup = created
                    self.session = nil
                    busy = false
                }
            } catch {
                DispatchQueue.main.async {
                    errorText = PhoneSession.redact(error.localizedDescription)
                    busy = false
                    if phrase.isEmpty, let again = session.currentPhrase() {
                        phrase = again
                    }
                }
            }
        }
    }

    private func postBody(_ report: PhoneReport) -> String {
        guard let data = report.postRecordJSON.data(using: .utf8),
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let body = object["body"] as? String else {
            return "The post is in Family."
        }
        return body
    }
}

private struct RestoreView: View {
    @Environment(\.dismiss) private var dismiss
    var onRestored: (PhoneSetup) -> Void
    @State private var phrase = ""
    @State private var message: String?
    @State private var busy = false

    var body: some View {
        NavigationStack {
            Form {
                SecureField("Recovery phrase", text: $phrase)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .accessibilityIdentifier("restore-phrase")
                Button("Restore") {
                    restore()
                }
                .disabled(busy || phrase.split(whereSeparator: { $0.isWhitespace }).count != 24)
                .accessibilityIdentifier("restore-submit")
                if busy {
                    ProgressView("Restoring")
                }
                if let message {
                    Text(message)
                        .accessibilityIdentifier("restore-message")
                }
            }
            .navigationTitle("Restore")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Close") { dismiss() }
                }
            }
        }
    }

    private func restore() {
        let entered = phrase
        phrase.removeAll(keepingCapacity: false)
        busy = true
        message = nil
        DispatchQueue.global(qos: .userInitiated).async {
            var held = entered
            defer { held.removeAll(keepingCapacity: false) }
            do {
                let restored = try PhoneSession().restore(phrase: held)
                DispatchQueue.main.async {
                    busy = false
                    onRestored(restored)
                }
            } catch {
                DispatchQueue.main.async {
                    busy = false
                    message = PhoneSession.redact(error.localizedDescription)
                }
            }
        }
    }
}
