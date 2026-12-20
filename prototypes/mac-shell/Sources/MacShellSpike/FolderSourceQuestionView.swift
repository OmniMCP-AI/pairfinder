import PaneNavigation
import SwiftUI

struct FolderSourceQuestionView: View {
    let root: Data
    let folderIsCurrent: Bool
    let executable: String
    let close: () -> Void

    @State private var worker = ListingWorker()
    @State private var scope: String?
    @State private var prompt = ""
    @State private var progress: String?
    @State private var error: String?
    @State private var answer: Answer?
    @State private var openPassage: OpenPassage?

    private struct Citation: Decodable {
        let path: [UInt8]
        let line: Int
        let text: String

        var location: String { "\(questionPathLabel(Data(path))), line \(line)" }
    }

    private struct SourceIssue: Decodable {
        let path: [UInt8]
        let reason: String
    }

    private struct Answer: Decodable {
        let citations: [Citation]
        let sufficient: Bool
        let conflicts: [String]
        let read: Int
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
    }

    private struct OpenPassage {
        let citation: Citation
        let passage: Passage
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .top) {
                if folderIsCurrent {
                    Text(scope == nil
                         ? "Allow local reading of Markdown and plain text in this folder and its subfolders."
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
                HStack {
                    TextField("When is the launch?", text: $prompt)
                        .accessibilityLabel("Question for folder text")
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
        .onChange(of: folderIsCurrent) { current in if !current { revoke() } }
        .onDisappear { revoke() }
    }

    private func answerView(_ result: Answer) -> some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 10) {
                Text("Read \(result.read) text files · \(result.unreadable) unreadable · \(result.skipped) skipped")
                    .foregroundStyle(.secondary)
                if result.limited || result.skipped > 0 || result.unreadable > 0 {
                    Text(result.limited
                         ? "Scan limit reached. Coverage is incomplete."
                         : "Coverage is incomplete. Hidden items, links, unsupported files, other volumes and deeper folders are skipped.")
                }
                if !result.sufficient {
                    Text("Insufficient evidence in the text checked.").font(.headline)
                }
                if !result.conflicts.isEmpty {
                    Text("Possible conflicting sources about \(result.conflicts.joined(separator: ", ")). Review the passages before relying on a value.")
                        .fontWeight(.medium)
                }
                if !result.citations.isEmpty {
                    Text(result.sufficient ? "Answer from folder text" : "Related passages").font(.headline)
                }
                ForEach(result.citations.indices, id: \.self) { index in
                    let cite = result.citations[index]
                    VStack(alignment: .leading, spacing: 4) {
                        Text(cite.text).lineLimit(3).textSelection(.enabled)
                        Button(cite.location) { open(cite) }
                            .buttonStyle(.link)
                            .disabled(progress != nil)
                    }
                }
                if result.citations.count < result.matchingLines {
                    Text("Showing the best passage from each of \(result.citations.count) files. \(result.matchingLines) lines matched.")
                        .foregroundStyle(.secondary)
                }
                ForEach(result.issues.indices, id: \.self) { index in
                    let issue = result.issues[index]
                    let path = issue.path.isEmpty ? "Authorized folder" : questionPathLabel(Data(issue.path))
                    Text("\(path): \(issue.reason)").textSelection(.enabled)
                }
                if result.issues.count < result.unreadable {
                    Text("\(result.unreadable - result.issues.count) more unreadable items.")
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    private func passageView(_ opened: OpenPassage) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Button("Back to Answer") { openPassage = nil }
            Text(opened.citation.location).font(.headline).textSelection(.enabled)
            ScrollView {
                VStack(alignment: .leading, spacing: 4) {
                    ForEach(opened.passage.lines.indices, id: \.self) { index in
                        let number = opened.passage.firstLine + index
                        HStack(alignment: .firstTextBaseline) {
                            Text(String(number))
                                .foregroundStyle(.secondary)
                                .frame(width: 48, alignment: .trailing)
                            Text(opened.passage.lines[index])
                                .fontWeight(number == opened.passage.line ? .semibold : .regular)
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
        read("scope", [], progress: "Checking folder access…") { (grant: String) in scope = grant }
    }

    private func ask() {
        guard folderIsCurrent, let scope, progress == nil else { return }
        let question = prompt.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !question.isEmpty else { return }
        clearResult()
        read("answer", [Data(scope.utf8), Data(question.utf8)], progress: "Reading text sources…") { (result: Answer) in
            answer = result
        }
    }

    private func open(_ cite: Citation) {
        guard folderIsCurrent, let scope, progress == nil else { return }
        let args = [Data(scope.utf8), Data(cite.path), Data(String(cite.line).utf8)]
        read("passage", args, progress: "Checking cited lines…") { (passage: Passage) in
            let index = cite.line - passage.firstLine
            guard passage.line == cite.line, passage.lines.indices.contains(index),
                  passage.lines[index] == cite.text else {
                answer = nil
                error = "The cited line changed. Ask again for current evidence."
                return
            }
            openPassage = OpenPassage(citation: cite, passage: passage)
        }
    }

    private func read<Value: Decodable>(_ action: String, _ args: [Data],
                                        progress message: String, apply: @escaping (Value) -> Void) {
        progress = message
        error = nil
        worker.submit(executable: executable, arguments: [Data(action.utf8), root] + args) { response in
            progress = nil
            do {
                let decoder = JSONDecoder()
                decoder.keyDecodingStrategy = .convertFromSnakeCase
                apply(try decoder.decode(Value.self, from: response.get()))
            } catch {
                if action == "passage" { answer = nil }
                self.error = error.localizedDescription
            }
        }
    }

    private func clearResult() {
        worker.cancel()
        progress = nil
        error = nil
        answer = nil
        openPassage = nil
    }

    private func revoke() {
        clearResult()
        scope = nil
        prompt = ""
    }
}
