import Foundation
import PaneNavigation
import SwiftUI

private struct ZIPListing: Decodable {
    let revision: String
    let entries: [ZIPMember]
}

private struct ZIPMember: Decodable, Identifiable {
    let id: Int
    let name: String
    let kind: String
    let size: UInt64
    let modified: String?
    let previewUnavailable: String?

    var symbol: String {
        switch kind {
        case "folder": "folder"
        case "link": "link"
        default: "doc"
        }
    }
}

struct ZIPBrowserSheet: View {
    let path: Data
    let name: String
    @Environment(\.dismiss) private var dismiss
    @State private var worker = ListingWorker()
    @State private var listing: ZIPListing?
    @State private var selectedID: Int?
    @State private var loading = true
    @State private var previewing = false
    @State private var preview: String?
    @State private var error: String?

    private var selected: ZIPMember? { listing?.entries.first { $0.id == selectedID } }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Label(name, systemImage: "doc.zipper").font(.headline)
            if loading {
                ProgressView("Reading ZIP contents…")
            } else if let listing, listing.entries.isEmpty {
                Text("This ZIP is empty.").foregroundStyle(.secondary)
            } else if let listing {
                Table(listing.entries, selection: $selectedID) {
                    TableColumn("Member path") { entry in
                        Label(entry.name, systemImage: entry.symbol)
                            .lineLimit(1)
                            .help(entry.name)
                    }
                    TableColumn("Size") { entry in
                        Text(entry.kind == "folder" ? "—" : "\(entry.size.formatted()) B")
                    }.width(min: 75, ideal: 100)
                    TableColumn("Modified") { entry in
                        Text(entry.modified ?? "—").monospacedDigit()
                    }.width(min: 150, ideal: 165)
                }
                .frame(minHeight: 180)
            }
            if previewing {
                ProgressView("Reading selected member…")
            } else if let preview {
                ScrollView([.horizontal, .vertical]) {
                    Text(verbatim: preview.isEmpty ? "Empty text file." : preview)
                        .font(.system(.body, design: .monospaced))
                        .textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(8)
                }
                .frame(minHeight: 100, idealHeight: 170)
                .background(.quaternary)
            }
            if let message = error ?? selected?.previewUnavailable {
                Text(message).foregroundStyle(error == nil ? Color.secondary : Color.red)
                    .textSelection(.enabled)
            }
            HStack {
                Button("Preview Text") { loadPreview() }
                    .disabled(selected == nil || selected?.previewUnavailable != nil || previewing)
                Spacer()
                Button("Close") { dismiss() }.keyboardShortcut(.cancelAction)
            }
        }
        .padding(16)
        .frame(minWidth: 620, minHeight: 360)
        .onAppear { loadListing() }
        .onChange(of: selectedID) { _ in
            worker.cancel()
            preview = nil
            previewing = false
            error = nil
        }
        .onDisappear { worker.cancel() }
    }

    private func loadListing() {
        submit("list") { (result: Result<ZIPListing, Error>) in
            loading = false
            switch result {
            case .success(let listing): self.listing = listing
            case .failure(let failure): error = failure.localizedDescription
            }
        }
    }

    private func loadPreview() {
        guard let listing, let selected else { return }
        preview = nil
        error = nil
        previewing = true
        submit("preview", options: [listing.revision, String(selected.id)]) { (result: Result<String, Error>) in
            previewing = false
            switch result {
            case .success(let text): preview = text
            case .failure(let failure): error = failure.localizedDescription
            }
        }
    }

    private func submit<Value: Decodable>(
        _ command: String, options: [String] = [], completion: @escaping (Result<Value, Error>) -> Void
    ) {
        let executable = ProcessInfo.processInfo.environment["PAIRFINDER_ZIP"]
            ?? URL(fileURLWithPath: FileManager.default.currentDirectoryPath)
                .appendingPathComponent("target/debug/pairfinder-zip").path
        worker.submit(executable: executable, arguments: [Data(command.utf8), path] + options.map { Data($0.utf8) }) { result in
            completion(Result {
                let decoder = JSONDecoder()
                decoder.keyDecodingStrategy = .convertFromSnakeCase
                return try decoder.decode(Value.self, from: result.get())
            })
        }
    }
}
