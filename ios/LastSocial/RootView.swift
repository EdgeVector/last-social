import AVFoundation
import SwiftUI
import UIKit

struct RootView: View {
    @State private var session: PhoneSession?
    @State private var setup: PhoneSetup?
    @State private var phrase = ""
    @State private var busy = false
    @State private var errorText: String?
    @State private var showRestore = false
    @State private var showPair = false
    @State private var checkedStored = false

    var body: some View {
        NavigationStack {
            List {
                Section {
                    Button("Pair with my node") {
                        showPair = true
                    }
                    .disabled(busy || setup != nil || session != nil)
                    .accessibilityIdentifier("pair-button")
                } footer: {
                    Text("Run `lastdb pair qr` on your node and scan the code. This grants ongoing access to your node. Only pair a device you control.")
                }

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
            .task {
                openStored()
            }
            .sheet(isPresented: $showPair) {
                PairView { paired in
                    setup = paired
                    showPair = false
                }
            }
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
            Text(nodeText(report))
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
            NavigationLink("Open Family and Friends") {
                FeedView()
            }
            .accessibilityIdentifier("open-feed")
            NavigationLink("People and invites") {
                PeopleView()
            }
            .accessibilityIdentifier("open-people")
        }
    }

    /// Open what an earlier run left on this phone: a pairing, else the phone's own node.
    private func openStored() {
        guard !checkedStored else { return }
        checkedStored = true
        busy = true
        DispatchQueue.global(qos: .userInitiated).async {
            do {
                let phone = PhoneSession()
                let stored = try phone.openStoredPairing() ?? PhoneSession.onCoreStack { try phone.openOwn() }
                DispatchQueue.main.async {
                    setup = stored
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

    private func startSetup() {
        busy = true
        errorText = nil
        DispatchQueue.global(qos: .userInitiated).async {
            do {
                let phone = PhoneSession()
                let words = try PhoneSession.onCoreStack { try phone.openNewPhone() }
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
                let created = try PhoneSession.onCoreStack { try session.confirmAndFinish() }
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

    private func nodeText(_ report: PhoneReport) -> String {
        switch report.role {
        case "restore":
            return "This phone restored Family and Friends. The seed stayed in the core."
        case "paired":
            let warning = report.pairingCleanupPending == true
                ? " LastDB reported incomplete cleanup of the one-time pairing material." : ""
            return "This phone stays paired with your node and syncs through the relay." + warning
        default:
            return "The node is in Application Support. The seed stays in the core."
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
                let restored = try PhoneSession.onCoreStack { [held] in try PhoneSession().restore(phrase: held) }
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

/// Scan the code `lastdb pair qr` shows, or paste its text.
private struct PairView: View {
    @Environment(\.dismiss) private var dismiss
    var onPaired: (PhoneSetup) -> Void
    @State private var pasted = ""
    @State private var message: String?
    @State private var busy = false
    @State private var scanned = false

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    if QRScannerView.available {
                        QRScannerView { text in
                            guard !scanned else { return }
                            scanned = true
                            pair(text)
                        }
                        .frame(height: 280)
                        .accessibilityIdentifier("pair-scanner")
                    } else {
                        Text("This device has no camera. Paste the code text instead.")
                    }
                } footer: {
                    Text("On your node, run `lastdb pair qr`. The code works once. Pairing gives this phone ongoing access. Protect the code like your recovery phrase.")
                }
                Section("Or paste the code") {
                    SecureField("Pairing code", text: $pasted)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .accessibilityIdentifier("pair-code")
                    Button("Pair") {
                        let text = pasted
                        pasted.removeAll(keepingCapacity: false)
                        pair(text)
                    }
                    .disabled(busy || pasted.isEmpty)
                    .accessibilityIdentifier("pair-submit")
                }
                if busy {
                    ProgressView("Pairing")
                }
                if let message {
                    Text(message)
                        .accessibilityIdentifier("pair-message")
                }
            }
            .navigationTitle("Pair with my node")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Close") { dismiss() }
                }
            }
        }
    }

    private func pair(_ text: String) {
        busy = true
        message = nil
        DispatchQueue.global(qos: .userInitiated).async {
            do {
                let paired = try PhoneSession().pair(qr: text)
                DispatchQueue.main.async {
                    busy = false
                    onPaired(paired)
                }
            } catch {
                DispatchQueue.main.async {
                    busy = false
                    scanned = false
                    message = PhoneSession.redact(error.localizedDescription)
                }
            }
        }
    }
}

/// A camera preview that reports the first QR code it reads.
struct QRScannerView: UIViewControllerRepresentable {
    static var available: Bool {
        AVCaptureDevice.default(for: .video) != nil
    }

    var onCode: (String) -> Void

    func makeUIViewController(context: Context) -> ScannerController {
        let controller = ScannerController()
        controller.onCode = onCode
        return controller
    }

    func updateUIViewController(_ controller: ScannerController, context: Context) {}

    final class ScannerController: UIViewController, AVCaptureMetadataOutputObjectsDelegate {
        var onCode: ((String) -> Void)?
        private let session = AVCaptureSession()
        private var preview: AVCaptureVideoPreviewLayer?

        override func viewDidLoad() {
            super.viewDidLoad()
            AVCaptureDevice.requestAccess(for: .video) { granted in
                guard granted else { return }
                DispatchQueue.main.async { self.configure() }
            }
        }

        override func viewDidLayoutSubviews() {
            super.viewDidLayoutSubviews()
            preview?.frame = view.bounds
        }

        override func viewWillDisappear(_ animated: Bool) {
            super.viewWillDisappear(animated)
            let session = session
            DispatchQueue.global(qos: .userInitiated).async { session.stopRunning() }
        }

        private func configure() {
            guard let camera = AVCaptureDevice.default(for: .video),
                  let input = try? AVCaptureDeviceInput(device: camera),
                  session.canAddInput(input) else { return }
            session.addInput(input)
            let output = AVCaptureMetadataOutput()
            guard session.canAddOutput(output) else { return }
            session.addOutput(output)
            output.setMetadataObjectsDelegate(self, queue: .main)
            output.metadataObjectTypes = [.qr]
            let layer = AVCaptureVideoPreviewLayer(session: session)
            layer.videoGravity = .resizeAspectFill
            layer.frame = view.bounds
            view.layer.addSublayer(layer)
            preview = layer
            let session = session
            DispatchQueue.global(qos: .userInitiated).async { session.startRunning() }
        }

        func metadataOutput(
            _ output: AVCaptureMetadataOutput,
            didOutput metadataObjects: [AVMetadataObject],
            from connection: AVCaptureConnection
        ) {
            guard let code = metadataObjects.compactMap({ $0 as? AVMetadataMachineReadableCodeObject })
                .first(where: { $0.type == .qr })?.stringValue else { return }
            let session = session
            DispatchQueue.global(qos: .userInitiated).async { session.stopRunning() }
            onCode?(code)
        }
    }
}
