import NetFS
import PaneNavigation
import SwiftUI

struct SMBConnectRequest: Identifiable {
    let id = UUID()
    let pane: PreviewPaneFocus.Pane
    let reconnecting: SMBShareAddress?
    private let tabID: UUID
    private let folder: Data

    init(pane: PreviewPaneFocus.Pane, model: PaneModel, reconnecting: SMBShareAddress?) {
        self.pane = pane
        self.reconnecting = reconnecting
        tabID = model.tabState.activeTabID
        folder = model.navigation.rawPath
    }

    func open(_ path: String, address: SMBShareAddress?, in model: PaneModel, currentRequestID: UUID?) -> Bool {
        guard currentRequestID == id, model.tabState.activeTabID == tabID,
              model.navigation.rawPath == folder else { return false }
        if let address { model.openSMBMount(path, address: address) }
        else { model.open(path) }
        return true
    }
}

struct SMBConnectSheet: View {
    let target: String
    let reconnecting: SMBShareAddress?
    let open: (String, SMBShareAddress?) -> Bool

    @Environment(\.dismiss) private var dismiss
    @State private var address = ""
    @State private var connectingHost: String?
    @State private var mountID: AsyncRequestID?
    @State private var attempt: UUID?
    @State private var message: String?
    @State private var canBrowseVolumes = false

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(reconnecting == nil ? "Connect to SMB Share" : "Reconnect to SMB Share").font(.headline)
            if let reconnecting {
                Text(reconnecting.url.absoluteString).textSelection(.enabled)
            } else {
                TextField("smb://server/share", text: $address)
                    .accessibilityLabel("SMB share address")
                    .disabled(attempt != nil)
                    .onSubmit(connect)
            }
            Text("macOS handles sign-in. The \(target) pane can browse and preview files and copy them to the other pane.")
                .foregroundStyle(.secondary)
            if let connectingHost {
                ProgressView("Connecting to \(connectingHost)…")
            }
            if let message {
                Text(message).textSelection(.enabled)
            }
            HStack {
                Spacer()
                if canBrowseVolumes {
                    Button("Browse Volumes") { openInPane("/Volumes", address: nil) }
                }
                Button("Cancel") {
                    cancel()
                    dismiss()
                }
                .keyboardShortcut(.cancelAction)
                Button(reconnecting == nil ? "Connect" : "Reconnect", action: connect)
                    .disabled(attempt != nil || (reconnecting == nil && address.isEmpty))
                    .keyboardShortcut(.defaultAction)
            }
        }
        .padding(16)
        .frame(width: 460)
        .onDisappear(perform: cancel)
    }

    private func connect() {
        guard attempt == nil else { return }
        canBrowseVolumes = false
        guard let share = reconnecting ?? SMBShareAddress(address) else {
            message = "Enter a direct share address like smb://server/share. Type your sign-in details in the macOS prompt."
            return
        }

        message = nil
        let token = UUID()
        attempt = token
        connectingHost = share.host

        var request: AsyncRequestID?
        let status = NetFSMountURLAsync(share.url as CFURL, nil, nil, nil, nil, nil, &request, .main) { status, _, paths in
            guard attempt == token else { return }
            finish(SMBMountOutcome(status: status, paths: paths as? [String] ?? []), address: share)
        }
        if status == 0 {
            mountID = request
        } else {
            finish(SMBMountOutcome(status: status, paths: []), address: share)
        }
    }

    private func cancel() {
        attempt = nil
        connectingHost = nil
        if let mountID { _ = NetFSMountURLCancel(mountID) }
        mountID = nil
    }

    private func finish(_ outcome: SMBMountOutcome, address: SMBShareAddress) {
        attempt = nil
        mountID = nil
        connectingHost = nil
        let host = address.host
        switch outcome {
        case .mounted(let path): openInPane(path, address: address)
        case .cancelled: message = "Connection to \(host) was cancelled."
        case .permissionDenied: message = "Access to the share on \(host) was denied. Check your sign-in and share permissions."
        case .unreachable: message = "Couldn’t reach \(host). Check the server address and your network connection."
        case .browseVolumes:
            message = "Check Volumes for the share on \(host). It may already be mounted."
            canBrowseVolumes = true
        case .failed(let status): message = "macOS couldn’t mount the share on \(host) (error \(status))."
        }
    }

    private func openInPane(_ path: String, address: SMBShareAddress?) {
        if open(path, address) {
            dismiss()
        } else {
            canBrowseVolumes = false
            message = "The \(target) pane changed. Close this dialog and use Volumes to find the share."
        }
    }
}
