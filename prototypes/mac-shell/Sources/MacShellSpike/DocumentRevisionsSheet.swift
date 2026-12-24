import Foundation
import PaneNavigation
import SwiftUI

struct DocumentRevisionsRequest: Identifiable {
    let id = UUID()
    let root: Data

    static var executable: String {
        AdapterLocator.executable("pairfinder-revisions", override: "PAIRFINDER_REVISIONS")
    }
}

private struct RevisionReport: Decodable {
    struct Group: Decodable {
        let nameStem: String
        let keepSignedAndEditable: Bool
        let orderingConflict: Bool
        let versions: [Version]
        let differentFilenameStems: Bool?
        let wordEvidence: [BodyEvidence]?
        let pdfEvidence: [BodyEvidence]?
    }

    struct BodyEvidence: Decodable {
        enum Relationship: String, Decodable {
            case similar, uncertain
            case littleOverlap = "little_overlap"

            func label(includesPDF: Bool) -> String {
                switch self {
                case .similar:
                    includesPDF ? "Similar embedded PDF and Word body text" : "Similar Word body text"
                case .littleOverlap: "Little overlap. These files may be unrelated."
                case .uncertain: "The body text offers limited evidence of a relationship."
                }
            }
        }

        let left: String
        let right: String
        let sharedPhrases: Int
        let overlapPercent: Int
        let relationship: Relationship
    }

    struct ContentCoverage: Decodable {
        let analyzed: Int
        let unavailable: Int
        let overLimit: Int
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

        var bodyTextFormat: TextDiffRequest.BodyText? {
            switch (name as NSString).pathExtension.lowercased() {
            case "docx": return .word
            case "pdf": return .includesPDF
            default: return nil
            }
        }
    }

    let rootIdentity: CleaningPreviewSource.RootIdentity
    let entriesScanned: Int
    let limited: Bool
    let skipped: Int
    let groups: [Group]
    let wordContent: ContentCoverage?
    let pdfContent: ContentCoverage?
}

private struct ReviewedBodyScope: Encodable {
    let rootIdentity: CleaningPreviewSource.RootIdentity
}

private struct ReviewedRevisionPair: Encodable {
    struct Document: Encodable {
        let name: String
        let size: Int64
        let previewStamp: CleaningPreviewSource.Stamp

        init(_ version: RevisionReport.Version) {
            name = version.name
            size = version.size
            previewStamp = version.previewStamp
        }
    }

    let rootIdentity: CleaningPreviewSource.RootIdentity
    let left: Document
    let right: Document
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
    @State private var checkingBodyContent = false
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
            } else if scanError == nil {
                ProgressView("Checking filenames and metadata…")
            }
            if let scanError {
                Text(scanError).foregroundStyle(.red).textSelection(.enabled)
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
        .onAppear { if report == nil && scanError == nil { scan() } }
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
        if let wordContent = report.wordContent, let pdfContent = report.pdfContent {
            coverage(wordContent, format: "Word")
            coverage(pdfContent, format: "PDF")
            Text("Overlap measures shared three-word phrases relative to the larger set of phrases.")
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        } else if checkingBodyContent {
            ProgressView("Comparing Word and PDF text…")
        } else {
            Button("Compare Word and PDF Text") { scan(usingBodyContentFrom: report.rootIdentity) }
            Text("Check up to 48 Word (.docx) files and embedded text from up to 24 PDFs in this folder. PDFs with image-only pages are excluded from text comparison.")
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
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
            Text("Sequences are inferred from filenames, formats and modification times. Similar names or body text may come from unrelated work or a shared template. Verify each relationship and any signature before relying on it.")
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 16) {
                    ForEach(report.groups.indices, id: \.self) { index in
                        let group = report.groups[index]
                        DisclosureGroup {
                            groupDetails(group, rootIdentity: report.rootIdentity)
                        } label: {
                            if group.differentFilenameStems == true, group.pdfEvidence?.isEmpty == false {
                                Text("\(group.nameStem) · Word and PDF text match").fontWeight(.medium)
                            } else if group.differentFilenameStems == true {
                                Text("\(group.nameStem) · Word body match").fontWeight(.medium)
                            } else {
                                Text("\(group.nameStem) · \(group.versions.count) possible versions").fontWeight(.medium)
                            }
                        }
                        Divider()
                    }
                }
            }
        }
    }

    @ViewBuilder
    private func coverage(_ coverage: RevisionReport.ContentCoverage, format: String) -> some View {
        Text("\(format) text checked for \(coverage.analyzed) files.")
            .foregroundStyle(.secondary)
        if coverage.unavailable > 0 {
            Text("\(format) text was unavailable or insufficient for \(coverage.unavailable) files.")
                .foregroundStyle(.secondary)
        }
        if coverage.overLimit > 0 {
            Text("Reached the \(format) file limit. Left \(coverage.overLimit) additional files unchecked.")
                .foregroundStyle(.secondary)
        }
    }

    private func groupDetails(_ group: RevisionReport.Group, rootIdentity: CleaningPreviewSource.RootIdentity) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            if group.keepSignedAndEditable {
                Text("If you confirm the files are related and the signed copy is authoritative, keep it alongside the editable source.")
            }
            if group.orderingConflict {
                Text("Some dates or version numbers conflict with the suggested order.")
                    .foregroundStyle(.secondary)
            }
            if let evidence = group.wordEvidence {
                ForEach(evidence.indices, id: \.self) { index in
                    evidenceDetails(evidence[index], includesPDF: false)
                }
            }
            if let evidence = group.pdfEvidence {
                ForEach(evidence.indices, id: \.self) { index in
                    let pair = evidence[index]
                    VStack(alignment: .leading, spacing: 4) {
                        evidenceDetails(pair, includesPDF: true)
                        if let word = group.versions.first(where: { $0.name == pair.left }),
                           let pdf = group.versions.first(where: { $0.name == pair.right }) {
                            HStack {
                                Button("Preview These Files…") { compare(word, pdf, rootIdentity, asText: false) }
                                Button("Compare Their Text…") { compareBody(word, pdf, rootIdentity, format: .includesPDF) }
                            }
                        }
                    }
                }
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
                            if let earlierFormat = earlier.bodyTextFormat, let fileFormat = file.bodyTextFormat {
                                let format = earlierFormat == .word && fileFormat == .word
                                    ? TextDiffRequest.BodyText.word : .includesPDF
                                Button("\(format.title) with Previous…") {
                                    compareBody(earlier, file, rootIdentity, format: format)
                                }
                            }
                        }
                    }
                }
            }
        }
        .padding(.vertical, 6)
    }

    private func evidenceDetails(_ pair: RevisionReport.BodyEvidence, includesPDF: Bool) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(verbatim: "\(pair.left) and \(pair.right)").textSelection(.enabled)
            Text(pair.relationship.label(includesPDF: includesPDF))
                .foregroundStyle(.secondary)
            Text("\(pair.overlapPercent)% overlap · \(pair.sharedPhrases) shared phrases")
                .foregroundStyle(.secondary)
        }
    }

    private func scan(usingBodyContentFrom identity: CleaningPreviewSource.RootIdentity? = nil) {
        scanError = nil
        let arguments: [Data]
        if let identity {
            let encoder = JSONEncoder()
            encoder.keyEncodingStrategy = .convertToSnakeCase
            do {
                let scope = try encoder.encode(ReviewedBodyScope(rootIdentity: identity))
                arguments = [Data("--body-evidence".utf8), request.root, scope]
                checkingBodyContent = true
            } catch {
                scanError = "Could not prepare the document text review. \(error.localizedDescription)"
                return
            }
        } else {
            arguments = [request.root]
        }
        worker.submit(executable: DocumentRevisionsRequest.executable, arguments: arguments) { result in
            checkingBodyContent = false
            do {
                let decoder = JSONDecoder()
                decoder.keyDecodingStrategy = .convertFromSnakeCase
                report = try decoder.decode(RevisionReport.self, from: result.get())
            } catch {
                scanError = "Could not review this folder. \(error.localizedDescription)"
            }
        }
    }

    private func compareBody(_ earlier: RevisionReport.Version, _ later: RevisionReport.Version,
                             _ rootIdentity: CleaningPreviewSource.RootIdentity, format: TextDiffRequest.BodyText) {
        comparisonError = nil
        let selection = ReviewedRevisionPair(rootIdentity: rootIdentity, left: .init(earlier), right: .init(later))
        let encoder = JSONEncoder()
        encoder.keyEncodingStrategy = .convertToSnakeCase
        do {
            let source = TextDiffRequest.Source.reviewedRevisions(
                root: request.root, selection: try encoder.encode(selection), bodyText: format
            )
            diff = TextDiffRequest(source: source, leftName: earlier.name, rightName: later.name)
        } catch {
            comparisonError = "Could not prepare the document comparison. \(error.localizedDescription)"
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
                diff = TextDiffRequest(source: .files(left: paths[0], right: paths[1]),
                                       leftName: earlier.name, rightName: later.name)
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
