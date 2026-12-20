import Foundation
import SwiftUI

struct ProviderRelayRequest: Identifiable {
    let id = UUID()
    let source: String
    let destination: SendToDestination.Drive

    var arguments: [String] {
        [destination.remote, destination.folder, destination.folderID, source,
         id.uuidString.replacingOccurrences(of: "-", with: "").lowercased()]
    }
}

struct ProviderRelaySheet: View {
    let request: ProviderRelayRequest
    @Environment(\.dismiss) private var dismiss
    @StateObject private var browser = CloudBrowser()
    @State private var approval: Approval?
    @State private var result: String?
    @State private var sending = false
    @State private var stopping = false

    private struct Approval {
        let name: String
        let sourceIdentity: String
        let size: UInt64
        let maximum: UInt64
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Review SMB Copy to Google Drive").font(.headline)
            LabeledContent("Source") { Text(verbatim: request.source).textSelection(.enabled) }
            LabeledContent("rclone account") { Text(verbatim: request.destination.remote).textSelection(.enabled) }
            LabeledContent("Destination folder") {
                Text(verbatim: request.destination.folder).textSelection(.enabled)
            }
            if let approval {
                LabeledContent("New copy name") { Text(verbatim: approval.name).textSelection(.enabled) }
                LabeledContent("Transfer size") { Text("\(approval.size) bytes") }
                LabeledContent("File limit") { Text("\(approval.maximum / 1_048_576) MiB") }
                LabeledContent("Time limit") { Text("5 minutes each for staging and upload") }
                Text("Route: SMB share → private temporary storage on this Mac → Google Drive over rclone.")
                Text("The copy uses up to the file size in temporary local storage and counts toward applicable network and Drive quotas. Provider and data-plan charges may apply.")
                Text("PairFinder checks the folder and copy name before uploading. If a same-named file appears during upload, Drive can keep both files or rclone can overwrite the other file’s contents. A moved destination folder can receive the copy at its new location.")
                Text("The original stays on the SMB share. Interrupted copies can’t be resumed or undone in PairFinder. Check the reviewed name in Drive after a failure or cancellation. Your Drive permissions govern manual cleanup.")
            }
            if let message = browser.message { Text(message).textSelection(.enabled) }
            if let result { Text(result).textSelection(.enabled) }
            HStack {
                if let activity = browser.activity {
                    ProgressView().controlSize(.small)
                    Text(activity)
                }
                Spacer()
                if sending && browser.activity != nil {
                    Button("Stop Upload") {
                        stopping = true
                        browser.stopRelay()
                    }
                    .disabled(stopping)
                } else {
                    Button("Close") { dismiss() }.keyboardShortcut(.cancelAction)
                    if let approval, !sending {
                        Button("Copy to Google Drive") { upload(approval) }
                            .keyboardShortcut(.defaultAction)
                            .disabled(browser.activity != nil)
                    }
                }
            }
        }
        .padding(18)
        .frame(width: 590)
        .fixedSize(horizontal: false, vertical: true)
        .interactiveDismissDisabled(sending && browser.activity != nil)
        .onAppear(perform: review)
        .onDisappear { browser.cancel() }
    }

    private func review() {
        browser.run(["relay-review"] + request.arguments, activity: "Checking the file and destination…") { reply in
            guard let name = reply.copyName, let identity = reply.sourceIdentity,
                  let size = reply.size, let maximum = reply.maxUpload else {
                result = "PairFinder couldn’t review the SMB file and destination."
                return
            }
            approval = Approval(name: name, sourceIdentity: identity, size: size, maximum: maximum)
        }
    }

    private func upload(_ approval: Approval) {
        sending = true
        browser.run(["relay-upload"] + request.arguments + [approval.sourceIdentity, String(approval.size)],
                    activity: "Copying and verifying…",
                    interrupted: "The upload could not be confirmed. Check Google Drive for the reviewed copy name.") { reply in
            if reply.uploaded == approval.name {
                result = "Verified the file contents at the reviewed Google Drive path."
            } else {
                result = "The upload could not be confirmed. Check Google Drive for the reviewed copy name."
            }
        }
    }
}
