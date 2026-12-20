import PaneNavigation
import SwiftUI

struct FolderSourceQuestionView: View {
    let root: Data
    let isFolderCurrent: () -> Bool
    let executable: String
    let close: () -> Void

    @State private var worker = ListingWorker()
    @State private var session = FolderTextSession()
    @State private var scope: String?
    @State private var prompt = ""
    @State private var recognizeScans = false
    @State private var progress: String?
    @State private var error: String?
    @State private var answer: Answer?
    @State private var openPassage: OpenPassage?

    private struct CSVRow: Decodable {
        let row: Int
        let endLine: Int
    }

    private struct Citation: Decodable {
        let path: [UInt8]
        let page: Int?
        let ocr: Bool?
        let line: Int
        let csv: CSVRow?
        let text: String
        let revision: String

        var location: String {
            let name = questionPathLabel(Data(path))
            if let csv {
                let lines = csv.endLine == line ? "line \(line)" : "lines \(line)–\(csv.endLine)"
                return "\(name), CSV row \(csv.row), \(lines)"
            }
            if let page {
                let lineLabel = ocr == true ? "OCR line" : "line"
                return "\(name), page \(page), \(lineLabel) \(line)"
            }
            let lowerPath = String(decoding: path, as: UTF8.self).lowercased()
            if lowerPath.hasSuffix(".docx") {
                return "\(name), Word body text line \(line)"
            }
            if lowerPath.hasSuffix(".odt") {
                return "\(name), OpenDocument body text line \(line)"
            }
            return "\(name), line \(line)"
        }
    }

    private struct SourceIssue: Decodable {
        let path: [UInt8]
        let reason: String
    }

    private struct Conflict: Decodable {
        let field: String
        let citations: [Citation]
    }

    private struct Answer: Decodable {
        let citations: [Citation]
        let sufficient: Bool
        let conflicts: [Conflict]
        let conflictsLimited: Bool
        let read: Int
        let partial: Int?
        let unreadable: Int
        let skipped: Int
        let limited: Bool
        let matchingLines: Int
        let issues: [SourceIssue]
    }

    private struct Passage: Decodable {
        let line: Int
        let firstLine: Int
        let lines: [String]
        let csv: CSVRow?
        let csvHeader: String?
    }

    private struct OpenPassage {
        let citation: Citation
        let passage: Passage
    }

    private struct Request: Encodable {
        let question: String?
        let citation: Location?
        let recognizeScans: Bool?

        private enum CodingKeys: String, CodingKey {
            case question, citation
            case recognizeScans = "recognize_scans"
        }
    }

    private struct Location: Encodable {
        let path: [UInt8]
        let page: Int?
        let line: Int
        let revision: String
    }

    private struct Reply<Value: Decodable>: Decodable {
        let result: Value?
        let error: String?
    }

    private var folderIsCurrent: Bool { isFolderCurrent() }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .top) {
                if folderIsCurrent {
                    Text(scope == nil
                         ? "Allow local reading of Markdown, plain text, PDF text, Word (.docx) and OpenDocument Text (.odt) body text, and CSV rows in this folder and its subfolders. CSV files use their first record as column headings."
                         : "This folder is allowed for local text questions.")
                        .foregroundStyle(.secondary)
                    Spacer()
                    if scope == nil {
                        Button("Allow Folder", action: allow).disabled(progress != nil)
                    } else {
                        Button("Remove Access", action: revoke)
                    }
                } else {
                    Text("The pane moved to a different folder. Reopen Ask PairFinder from that folder.")
                }
            }
            if scope != nil && folderIsCurrent {
                Toggle("Recognize scanned PDF pages on this Mac", isOn: $recognizeScans)
                    .disabled(progress != nil)
                if recognizeScans {
                    Text("OCR checks up to 8 PDF pages without embedded text per question.")
                        .foregroundStyle(.secondary)
                }
                HStack {
                    TextField("When is the launch?", text: $prompt)
                        .accessibilityLabel("Question for folder text")
                        .disabled(progress != nil)
                        .onSubmit(ask)
                    Button("Ask", action: ask)
                        .disabled(progress != nil || prompt.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
            }
            if let progress { ProgressView(progress) }
            if let error { Text(error).textSelection(.enabled) }
            if folderIsCurrent {
                if let openPassage {
                    passageView(openPassage)
                } else if let answer {
                    answerView(answer)
                }
            }
            Spacer(minLength: 0)
            HStack {
                Spacer()
                if progress != nil { Button("Cancel", action: clearResult) }
                Button("Close") {
                    revoke()
                    close()
                }
                .keyboardShortcut(.cancelAction)
            }
        }
        .onChange(of: prompt) { _ in clearResult() }
        .onChange(of: recognizeScans) { _ in
            clearResult()
            session.cancel()
        }
        .onChange(of: folderIsCurrent) { current in if !current { revoke() } }
        .onDisappear { revoke() }
    }

    private func answerView(_ result: Answer) -> some View {
        let partial = result.partial ?? 0
        let missingIssues = result.unreadable + partial - result.issues.count
        return ScrollView {
            VStack(alignment: .leading, spacing: 10) {
                Text("Checked \(result.read) sources · \(result.unreadable) unreadable · \(result.skipped) skipped")
                    .foregroundStyle(.secondary)
                if result.limited {
                    Text("Scan limit reached. Coverage is incomplete.")
                } else if result.skipped > 0 || result.unreadable > 0 || partial > 0 {
                    Text("Coverage is incomplete.")
                }
                if result.skipped > 0 {
                    Text("Hidden items, links, unsupported files, other volumes and deeper folders are skipped.")
                }
                if !result.sufficient {
                    Text("Insufficient evidence in the text checked.").font(.headline)
                }
                ForEach(result.conflicts.indices, id: \.self) { index in
                    let conflict = result.conflicts[index]
                    Text("Sources may disagree about \(conflict.field).").font(.headline)
                    ForEach(conflict.citations.indices, id: \.self) { index in
                        citationView(conflict.citations[index])
                    }
                }
                if result.conflictsLimited {
                    Text("Conflict check reached its limit. More fields may disagree.")
                        .foregroundStyle(.secondary)
                }
                if !result.citations.isEmpty {
                    Text(result.sufficient ? "Answer from folder text" : "Related passages").font(.headline)
                }
                ForEach(result.citations.indices, id: \.self) { index in
                    citationView(result.citations[index])
                }
                if result.citations.count < result.matchingLines {
                    Text("Showing the best passage from each of \(result.citations.count) files. \(result.matchingLines) lines or CSV rows matched.")
                        .foregroundStyle(.secondary)
                }
                ForEach(result.issues.indices, id: \.self) { index in
                    let issue = result.issues[index]
                    let path = issue.path.isEmpty ? "Authorized folder" : questionPathLabel(Data(issue.path))
                    Text("\(path): \(issue.reason)").textSelection(.enabled)
                }
                if missingIssues > 0 {
                    Text("\(missingIssues) more items could not be read in full.")
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    private func citationView(_ cite: Citation) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(cite.text).lineLimit(3).textSelection(.enabled)
            Button(cite.location) { open(cite) }
                .buttonStyle(.link)
                .disabled(progress != nil)
        }
    }

    private func passageView(_ opened: OpenPassage) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Button("Back to Answer") { openPassage = nil }
            Text(opened.citation.location).font(.headline).textSelection(.enabled)
            if opened.citation.ocr == true {
                Text("Text recognized by OCR may contain errors.").foregroundStyle(.secondary)
            }
            ScrollView {
                VStack(alignment: .leading, spacing: 4) {
                    if let header = opened.passage.csvHeader {
                        Text("CSV column headings").foregroundStyle(.secondary)
                        Text(header)
                            .padding(.bottom, 6)
                    }
                    ForEach(opened.passage.lines.indices, id: \.self) { index in
                        let number = opened.passage.firstLine + index
                        let endLine = opened.passage.csv?.endLine ?? opened.passage.line
                        HStack(alignment: .firstTextBaseline) {
                            Text(String(number))
                                .foregroundStyle(.secondary)
                                .frame(width: 48, alignment: .trailing)
                            Text(opened.passage.lines[index])
                                .fontWeight((opened.passage.line...endLine).contains(number) ? .semibold : .regular)
                        }
                    }
                }
                .font(.system(.body, design: .monospaced))
                .textSelection(.enabled)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
    }

    private func allow() {
        guard folderIsCurrent, scope == nil, progress == nil else { return }
        progress = "Checking folder access…"
        error = nil
        worker.submit(executable: executable, arguments: [Data("scope".utf8), root],
                      inheritEnvironment: false) { response in
            guard folderIsCurrent else { revoke(); return }
            progress = nil
            do { scope = try JSONDecoder().decode(String.self, from: response.get()) }
            catch { self.error = error.localizedDescription }
        }
    }

    private func ask() {
        guard folderIsCurrent, let scope, progress == nil else { return }
        let question = prompt.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !question.isEmpty else { return }
        clearResult()
        guard question.utf8.count <= 512 else {
            error = "Enter a question of up to 512 bytes."
            return
        }
        let request = Request(question: question, citation: nil, recognizeScans: recognizeScans)
        send(request, scope: scope, progress: "Checking text sources…") { (result: Answer) in
            answer = result
        }
    }

    private func open(_ cite: Citation) {
        guard folderIsCurrent, let scope, progress == nil else { return }
        let location = Location(path: cite.path, page: cite.page, line: cite.line, revision: cite.revision)
        send(Request(question: nil, citation: location, recognizeScans: nil), scope: scope, progress: "Checking cited lines…") { (passage: Passage) in
            openPassage = OpenPassage(citation: cite, passage: passage)
        }
    }

    private func send<Value: Decodable>(_ request: Request, scope: String, progress message: String,
                                        apply: @escaping (Value) -> Void) {
        let data: Data
        do { data = try JSONEncoder().encode(request) }
        catch { self.error = error.localizedDescription; return }
        progress = message
        error = nil
        session.send(data, executable: executable, root: root, scope: scope) { response in
            guard folderIsCurrent else {
                revoke()
                return
            }
            progress = nil
            do {
                let decoder = JSONDecoder()
                decoder.keyDecodingStrategy = .convertFromSnakeCase
                let reply = try decoder.decode(Reply<Value>.self, from: response.get())
                if let result = reply.result { apply(result) }
                else { self.error = reply.error ?? "The folder text query returned no result." }
            } catch {
                self.error = error.localizedDescription
            }
            if self.error != nil && request.citation != nil { answer = nil }
        }
    }

    private func clearResult() {
        worker.cancel()
        if progress != nil { session.cancel() }
        progress = nil
        error = nil
        answer = nil
        openPassage = nil
    }

    private func revoke() {
        clearResult()
        session.cancel()
        scope = nil
        recognizeScans = false
        prompt = ""
    }
}
