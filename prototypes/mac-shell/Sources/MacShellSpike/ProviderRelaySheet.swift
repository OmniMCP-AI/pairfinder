import Foundation
import SwiftUI

struct ProviderRelayRequest: Identifiable {
    let id = UUID()
    let source: String
    let destination: SendToDestination.Drive
    let sourceApproval: SMBFileOperationApproval?

    init(source: String, destination: SendToDestination.Drive, sourceApproval: SMBFileOperationApproval? = nil) {
        self.source = source
        self.destination = destination
        self.sourceApproval = sourceApproval
    }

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
    @State private var copyCheck: String?
    @State private var step = Step.review
    @State private var stopping = false

    private enum Step {
        case review, upload, check, verified
    }

    private struct Approval {
        let name: String
        let sourceIdentity: String
        let accountIdentity: String
        let accountLabel: String?
        let size: UInt64
        let maximum: UInt64
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Review SMB Copy to Google Drive").font(.headline)
            LabeledContent("Source") { Text(verbatim: request.source).textSelection(.enabled) }
            LabeledContent("rclone remote") { Text(verbatim: request.destination.remote).textSelection(.enabled) }
            if let approval {
                LabeledContent("Google Drive account") {
                    if let label = approval.accountLabel {
                        Text(verbatim: label).textSelection(.enabled)
                    } else {
                        Text("Verified account details unavailable")
                    }
                }
            }
            LabeledContent("Destination folder") {
                Text(verbatim: request.destination.folder).textSelection(.enabled)
            }
            if let approval {
                LabeledContent("New copy name") { Text(verbatim: approval.name).textSelection(.enabled) }
                LabeledContent("Transfer size") { Text("\(approval.size) bytes") }
                LabeledContent("File limit") { Text("\(approval.maximum / 1_048_576) MiB") }
                LabeledContent("Time limit") { Text("5 minutes each for staging and upload") }
                LabeledContent("Route") {
                    Text("SMB share → private temporary storage on this Mac → Google Drive (create only)")
                }
                Text("The copy uses up to the file size in temporary local storage and counts toward applicable network and Drive quotas. Provider and data-plan charges may apply.")
                Text("The upload creates a new Drive file. If a same-named file appears during upload, Drive can keep both files and PairFinder reports the collision when both are visible.")
                Text("PairFinder checks the Drive account, folder and copy name before uploading. A moved destination folder can receive the copy at its new location.")
                Text("The original stays on the SMB share. Interrupted copies can’t be resumed or undone in PairFinder. You can check the reviewed name here after a failure or cancellation. Your Drive permissions govern manual cleanup.")
            }
            if let result { Text(result).textSelection(.enabled) }
            if let message = browser.message { Text(message).textSelection(.enabled) }
            if let copyCheck { Text(copyCheck).textSelection(.enabled) }
            HStack {
                if let activity = browser.activity {
                    ProgressView().controlSize(.small)
                    Text(activity)
                }
                Spacer()
                if step == .upload && browser.activity != nil {
                    Button("Stop Upload") {
                        stopping = true
                        browser.stopRelay()
                    }
                    .disabled(stopping)
                } else {
                    Button("Close") { dismiss() }.keyboardShortcut(.cancelAction)
                    if let approval, step == .review {
                        Button("Copy to Google Drive") { upload(approval) }
                            .keyboardShortcut(.defaultAction)
                            .disabled(browser.activity != nil)
                    } else if let approval, step == .upload || step == .check {
                        Button("Check Drive for Copy") { checkCopy(approval) }
                            .disabled(browser.activity != nil)
                    }
                }
            }
        }
        .padding(18)
        .frame(width: 590)
        .fixedSize(horizontal: false, vertical: true)
        .interactiveDismissDisabled(step == .upload && browser.activity != nil)
        .onAppear(perform: review)
        .onDisappear { browser.cancel() }
    }

    private func review() {
        approval = nil
        result = nil
        guard validateSource() else { return }
        browser.run(["relay-review"] + request.arguments, activity: "Checking the file and destination…") { reply in
            guard reply.createOnly == true, let accountIdentity = reply.accountIdentity,
                  accountIdentity.wholeMatch(of: #/[0-9a-f]{64}/#) != nil else {
                result = "Update the Google Drive adapter and reopen this review to verify the account for a create-only copy."
                return
            }
            guard let name = reply.copyName, let identity = reply.sourceIdentity,
                  let size = reply.size, let maximum = reply.maxUpload else {
                result = "PairFinder couldn’t review the SMB file and destination."
                return
            }
            approval = Approval(name: name, sourceIdentity: identity, accountIdentity: accountIdentity,
                                accountLabel: reply.accountLabel?.text, size: size, maximum: maximum)
        }
    }

    private func upload(_ approval: Approval) {
        guard validateSource() else { return }
        step = .upload
        let arguments = ["relay-upload"] + request.arguments
            + [approval.sourceIdentity, String(approval.size), "--create-only", approval.accountIdentity]
        browser.run(arguments,
                    activity: "Copying and verifying…",
                    interrupted: "The upload could not be confirmed. Check Google Drive for the reviewed copy name.") { reply in
            if reply.uploaded == approval.name {
                step = .verified
                result = "Verified the file contents at the reviewed Google Drive path."
            } else {
                result = "The upload could not be confirmed. Check Google Drive for the reviewed copy name."
            }
        }
    }

    private func validateSource() -> Bool {
        do {
            try request.sourceApproval?.validate()
            return true
        } catch {
            approval = nil
            result = error.localizedDescription
            return false
        }
    }

    private func checkCopy(_ approval: Approval) {
        if step == .upload { result = browser.message ?? result }
        step = .check
        copyCheck = nil
        let unavailable = "PairFinder couldn’t check the reviewed copy name in Google Drive."
        browser.run(["relay-check"] + request.arguments + [approval.accountIdentity],
                    activity: "Checking Drive for the copy…",
                    interrupted: unavailable) { reply in
            guard reply.copyName == approval.name, let matches = reply.copyMatches, matches >= 0 else {
                copyCheck = unavailable
                return
            }
            switch matches {
            case 0:
                copyCheck = "The reviewed account sees no item with that name right now. Check again before retrying."
            case 1:
                copyCheck = "Drive found one item with the reviewed name. The transfer remains unconfirmed."
            default:
                copyCheck = "Drive found \(matches) items with the reviewed name. The transfer remains unconfirmed."
            }
        }
    }
}
