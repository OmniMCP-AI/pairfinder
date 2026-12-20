import NetFS
import PaneNavigation
import SwiftUI

struct SMBConnectSheet: View {
    let target: String
    let open: (String, String?) -> Bool

    @Environment(\.dismiss) private var dismiss
    @State private var address = ""
    @State private var connectingHost: String?
    @State private var mountID: AsyncRequestID?
    @State private var attempt: UUID?
    @State private var message: String?
    @State private var canBrowseVolumes = false

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Connect to SMB Share").font(.headline)
            TextField("smb://server/share", text: $address)
                .accessibilityLabel("SMB share address")
                .disabled(attempt != nil)
                .onSubmit(connect)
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
                    Button("Browse Volumes") { openInPane("/Volumes", host: nil) }
                }
                Button("Cancel") {
                    cancel()
                    dismiss()
                }
                .keyboardShortcut(.cancelAction)
                Button("Connect", action: connect)
                    .disabled(attempt != nil || address.isEmpty)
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
        guard let share = SMBShareAddress(address) else {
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
            finish(SMBMountOutcome(status: status, paths: paths as? [String] ?? []), host: share.host)
        }
        if status == 0 {
            mountID = request
        } else {
            finish(SMBMountOutcome(status: status, paths: []), host: share.host)
        }
    }

    private func cancel() {
        attempt = nil
        connectingHost = nil
        if let mountID { _ = NetFSMountURLCancel(mountID) }
        mountID = nil
    }

    private func finish(_ outcome: SMBMountOutcome, host: String) {
        attempt = nil
        mountID = nil
        connectingHost = nil
        switch outcome {
        case .mounted(let path): openInPane(path, host: host)
        case .cancelled: message = "Connection to \(host) was cancelled."
        case .permissionDenied: message = "Access to the share on \(host) was denied. Check your sign-in and share permissions."
        case .unreachable: message = "Couldn’t reach \(host). Check the server address and your network connection."
        case .browseVolumes:
            message = "Check Volumes for the share on \(host). It may already be mounted."
            canBrowseVolumes = true
        case .failed(let status): message = "macOS couldn’t mount the share on \(host) (error \(status))."
        }
    }

    private func openInPane(_ path: String, host: String?) {
        if open(path, host) {
            dismiss()
        } else {
            canBrowseVolumes = false
            message = "The \(target) pane changed. Close this dialog and use Volumes to find the share."
        }
    }
}
