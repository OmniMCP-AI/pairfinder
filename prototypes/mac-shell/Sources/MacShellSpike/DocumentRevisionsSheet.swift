import Foundation
import PaneNavigation
import SwiftUI

struct DocumentRevisionsRequest: Identifiable {
    let id = UUID()
    let root: Data
}

private struct RevisionReport: Decodable {
    struct Group: Decodable {
        let nameStem: String
        let keepSignedAndEditable: Bool
        let orderingConflict: Bool
        let versions: [Version]
    }

    struct Version: Decodable {
        enum Role: String, Decodable {
            case draft, editable, pdf
            case signedCandidate = "signed_candidate"

            var label: String {
                switch self {
                case .draft: "Possible draft"
                case .editable: "Editable format"
                case .pdf: "Possible PDF export"
                case .signedCandidate: "Filename suggests a signed copy"
                }
            }
        }

        let name: String
        let role: Role
        let markers: [String]
        let modified: Double
        let size: Int64
        let previewStamp: CleaningPreviewSource.Stamp

        var supportsTextDiff: Bool {
            ["txt", "md", "markdown"].contains((name as NSString).pathExtension.lowercased())
        }
    }

    let rootIdentity: CleaningPreviewSource.RootIdentity
    let entriesScanned: Int
    let limited: Bool
    let skipped: Int
    let groups: [Group]
}

struct DocumentRevisionsSheet: View {
    private struct Preview: Identifiable {
        let id = UUID()
        let urls: [URL]
        let names: [String]
    }

    let request: DocumentRevisionsRequest
    @Environment(\.dismiss) private var dismiss
    @State private var worker = ListingWorker()
    @State private var diffWorker = ListingWorker()
    @State private var report: RevisionReport?
    @State private var scanError: String?
    @State private var comparisonError: String?
    @State private var preview: Preview?
    @State private var diff: TextDiffRequest?

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Document Revisions").font(.headline)
            Text(verbatim: String(decoding: request.root, as: UTF8.self))
                .lineLimit(1)
                .truncationMode(.middle)
                .textSelection(.enabled)
            if let report {
                results(report)
            } else if let scanError {
                Text(scanError).foregroundStyle(.red).textSelection(.enabled)
            } else {
                ProgressView("Checking filenames and metadata…")
            }
            Spacer(minLength: 0)
            HStack {
                if let comparisonError {
                    Text(comparisonError).foregroundStyle(.red).textSelection(.enabled)
                }
                Spacer()
                Button(report == nil && scanError == nil ? "Cancel" : "Close") { dismiss() }
                    .keyboardShortcut(.cancelAction)
            }
        }
        .padding(16)
        .frame(minWidth: 660, minHeight: 440)
        .onAppear(perform: scan)
        .onDisappear { worker.cancel() }
        .sheet(item: $preview) { preview in
            RevisionPairPreview(urls: preview.urls, names: preview.names)
        }
        .sheet(item: $diff) { diff in
            TextDiffSheet(request: diff, worker: diffWorker, saved: {}, allowsMerge: false)
        }
    }

    @ViewBuilder
    private func results(_ report: RevisionReport) -> some View {
        if report.limited || report.skipped > 0 {
            if report.limited {
                Text("Partial review. Reached the limit of \(report.entriesScanned) entries.")
                    .foregroundStyle(.secondary)
            }
            if report.skipped > 0 {
                Text("Could not check \(report.skipped) entries due to access, unsupported filenames, links or file types.")
                    .foregroundStyle(.secondary)
            }
        }
        if report.groups.isEmpty {
            Text("No probable revision groups found in the checked entries.")
        } else {
            Text("Sequences are inferred from filenames, formats and modification times. Similarly named files may be unrelated. Verify the relationship and any signature before relying on it.")
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 16) {
                    ForEach(report.groups.indices, id: \.self) { index in
                        let group = report.groups[index]
                        DisclosureGroup {
                            groupDetails(group, rootIdentity: report.rootIdentity)
                        } label: {
                            Text("\(group.nameStem) · \(group.versions.count) possible versions")
                                .fontWeight(.medium)
                        }
                        Divider()
                    }
                }
            }
        }
    }

    private func groupDetails(_ group: RevisionReport.Group, rootIdentity: CleaningPreviewSource.RootIdentity) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            if group.keepSignedAndEditable {
                Text("If you confirm the signed copy is authoritative, keep it alongside the editable source.")
            }
            if group.orderingConflict {
                Text("Some dates or version numbers conflict with the suggested order.")
                    .foregroundStyle(.secondary)
            }
            ForEach(group.versions.indices, id: \.self) { index in
                let file = group.versions[index]
                VStack(alignment: .leading, spacing: 4) {
                    Text(verbatim: file.name).fontWeight(.medium).textSelection(.enabled)
                    Text("\(file.role.label) · \(ByteCountFormatter.string(fromByteCount: file.size, countStyle: .file)) · Modified \(Date(timeIntervalSince1970: file.modified).formatted(date: .abbreviated, time: .shortened))")
                        .foregroundStyle(.secondary)
                    if !file.markers.isEmpty {
                        Text("Filename markers \(file.markers.joined(separator: ", "))")
                            .foregroundStyle(.secondary)
                    }
                    if index > 0 {
                        let earlier = group.versions[index - 1]
                        HStack {
                            Button("Preview with Previous…") { compare(earlier, file, rootIdentity, asText: false) }
                            if earlier.supportsTextDiff && file.supportsTextDiff {
                                Button("Text Diff with Previous…") { compare(earlier, file, rootIdentity, asText: true) }
                            }
                        }
                    }
                }
            }
        }
        .padding(.vertical, 6)
    }

    private func scan() {
        let executable = AdapterLocator.executable("pairfinder-revisions", override: "PAIRFINDER_REVISIONS")
        worker.submit(executable: executable, rawPath: request.root) { result in
            do {
                let decoder = JSONDecoder()
                decoder.keyDecodingStrategy = .convertFromSnakeCase
                report = try decoder.decode(RevisionReport.self, from: result.get())
            } catch {
                scanError = "Could not review this folder. \(error.localizedDescription)"
            }
        }
    }

    private func compare(_ earlier: RevisionReport.Version, _ later: RevisionReport.Version,
                         _ rootIdentity: CleaningPreviewSource.RootIdentity, asText: Bool) {
        comparisonError = nil
        let versions = [earlier, later]
        do {
            let urls = try versions.map { file in
                let source = CleaningPreviewSource(root: request.root, rootIdentity: rootIdentity,
                                                   components: [file.name], stamp: file.previewStamp, size: file.size)
                let url = try source.inspect()
                guard try url.resourceValues(forKeys: [.isAliasFileKey]).isAliasFile == false else {
                    throw CocoaError(.fileReadUnsupportedScheme)
                }
                return url
            }
            if asText {
                let paths = urls.compactMap { url in
                    url.withUnsafeFileSystemRepresentation { $0.map { Data(bytes: $0, count: strlen($0)) } }
                }
                guard paths.count == 2 else { throw CocoaError(.fileReadInvalidFileName) }
                diff = TextDiffRequest(leftPath: paths[0], leftName: earlier.name,
                                       rightPath: paths[1], rightName: later.name)
            } else {
                preview = Preview(urls: urls, names: versions.map(\.name))
            }
        } catch {
            comparisonError = "Could not preview both originals. \(error.localizedDescription)"
        }
    }
}

private struct RevisionPairPreview: View {
    let urls: [URL]
    let names: [String]
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("Revision Preview").font(.headline)
            HStack(spacing: 12) {
                ForEach(urls.indices, id: \.self) { index in
                    VStack(alignment: .leading) {
                        Text(verbatim: names[index]).textSelection(.enabled)
                        QuickLookView(url: urls[index])
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                }
            }
            HStack {
                Spacer()
                Button("Close") { dismiss() }.keyboardShortcut(.cancelAction)
            }
        }
        .padding(16)
        .frame(minWidth: 760, minHeight: 460)
    }
}
