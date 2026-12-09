import SwiftUI
import UIKit

struct RootView: View {
    @State private var setup: PhoneSetup?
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
                    .disabled(busy || setup != nil)
                    .accessibilityIdentifier("setup-button")

                    Button("Restore on this phone") {
                        showRestore = true
                    }
                    .disabled(busy)
                    .accessibilityIdentifier("restore-button")
                } footer: {
                    Text("A new phone makes its own node. It does not log in.")
                }

                if busy {
                    Section {
                        ProgressView("Setting up")
                    }
                }

                if let errorText {
                    Section {
                        Text(errorText)
                            .accessibilityIdentifier("setup-error")
                    }
                }

                if let setup {
                    nodeSection(setup.report)
                    photoSection(setup)
                }
            }
            .navigationTitle("Last Social")
            .sheet(isPresented: $showRestore) {
                RestoreView()
            }
        }
    }

    private func startSetup() {
        busy = true
        errorText = nil
        Task {
            do {
                let created = try await Task.detached {
                    try PhoneSession().createPhone()
                }.value
                setup = created
            } catch {
                errorText = error.localizedDescription
            }
            busy = false
        }
    }

    @ViewBuilder
    private func nodeSection(_ report: PhoneReport) -> some View {
        Section("This phone") {
            Text("The node is in Application Support. The seed stays in the core.")
            Text("The core did not return a recovery phrase, so there is nothing to confirm.")
                .accessibilityIdentifier("phrase-gap")
            LabeledContent("Family") {
                Text(report.familyDatabase ? "Created" : "Not created")
            }
            LabeledContent("Friends") {
                Text(report.friendsDatabase ? "Created" : "Not created")
            }
            if report.deviceId.isEmpty {
                Text("The core has not written a device id.")
            } else {
                Text(report.deviceIdExcludedFromBackup
                     ? "The device id file is excluded from backup."
                     : "The device id file could not be excluded from backup.")
                    .accessibilityIdentifier("device-id-backup")
            }
        }
    }

    @ViewBuilder
    private func photoSection(_ setup: PhoneSetup) -> some View {
        Section("Photo") {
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
            Text("Not in the feed yet. This JPEG is the original and the thumbnail. It has no GPS. The core cannot write a social/Photo record.")
                .accessibilityIdentifier("photo-gap")
        }
        Section("Not available from the core yet") {
            ForEach(setup.report.gaps, id: \.self) { gap in
                Text(gap)
            }
        }
    }
}

private struct RestoreView: View {
    @Environment(\.dismiss) private var dismiss
    @State private var phrase = ""
    @State private var message: String?

    var body: some View {
        NavigationStack {
            Form {
                SecureField("Recovery phrase", text: $phrase)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .accessibilityIdentifier("restore-phrase")
                Button("Restore") {
                    let entered = phrase
                    phrase = ""
                    message = PhoneSession.restore(phrase: entered)
                }
                .disabled(phrase.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                .accessibilityIdentifier("restore-submit")
                if let message {
                    Text(message)
                        .accessibilityIdentifier("restore-gap")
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
}
