import AppKit
import PaneNavigation
import SwiftUI

struct PurposeFolder: Identifiable {
    let path: String
    var id: String { path }
}

private struct PurposeRecord: Decodable {
    let source: String
    let purpose: String
}

private struct InstructionRecord: Decodable {
    let source: String
    let instruction: String
}

private struct FolderMemoryRecord: Decodable {
    let folder: String
    let purpose: PurposeRecord?
    let keepDraftsAt: String?
    let trustedInstruction: InstructionRecord?
}

struct PurposeSheet: View {
    private enum Action: String {
        case load = "memory"
        case set, reset
        case forgetPurposes = "forget"
        case protectDrafts = "protect-drafts"
        case forgetDraftProtection = "forget-draft-protection"
        case reviewInstruction = "review-instruction"
        case trustInstruction = "trust-instruction"
    }

    let folder: String
    var suggestedPurpose: String?
    @Environment(\.dismiss) private var dismiss
    @State private var purpose = ""
    @State private var memory: FolderMemoryRecord?
    @State private var instructionReview: InstructionRecord?
    @State private var error: String?
    @State private var busy = true
    @State private var confirmForget = false

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Folder Memory").font(.headline)
            Text(folder).textSelection(.enabled)
            Text("Purpose").font(.headline)
            if let source = memory?.purpose?.source {
                Text(source == memory?.folder ? "Saved for this folder" : "Inherited from \(source)")
                    .font(.caption).textSelection(.enabled)
            }
            TextEditor(text: $purpose).frame(minHeight: 100).border(Color.gray).disabled(busy)
            HStack {
                Button("Reset to parent") { run(.reset) }.disabled(busy)
                Button("Forget this tree") { confirmForget = true }.disabled(busy)
                Spacer()
                Button("Save Purpose") { run(.set) }
                    .disabled(busy || purpose.utf8.count > 100_000 || purpose.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
            Divider()
            Text("Spring Cleaning Principles").font(.headline)
            Text(memory?.trustedInstruction?.instruction ?? "Keep recognized drafts in place")
                .font(.body)
            Text("Applies to this folder and its subfolders in PairFinder’s built-in Spring Cleaning review.")
                .foregroundStyle(.secondary)
            if let source = memory?.keepDraftsAt {
                if source == memory?.folder {
                    Text("Saved for this folder").font(.caption)
                    Button("Forget Principle") { run(.forgetDraftProtection) }.disabled(busy)
                } else {
                    Text("Inherited from \(source)").font(.caption).textSelection(.enabled)
                }
            } else {
                Button("Save Principle") { run(.protectDrafts) }.disabled(busy)
            }
            if let trusted = memory?.trustedInstruction {
                Text("Trusted instruction from \(trusted.source)")
                    .font(.caption).textSelection(.enabled)
            }
            if let review = instructionReview {
                Text(review.source).font(.caption).textSelection(.enabled)
                Text(review.instruction).textSelection(.enabled)
                HStack {
                    Button("Cancel Review") { instructionReview = nil }.disabled(busy)
                    Button("Trust Instruction") { run(.trustInstruction, file: review.source) }
                        .disabled(busy)
                }
            } else {
                Button("Review Instruction File…", action: chooseInstructionFile).disabled(busy)
            }
            if let error { Text(error).foregroundColor(.red).textSelection(.enabled) }
            HStack {
                Spacer()
                Button("Close") { dismiss() }
            }
        }
        .padding().frame(width: 540)
        .alert("Forget purposes in this tree?", isPresented: $confirmForget) {
            Button("Cancel", role: .cancel) { }
            Button("Forget purposes", role: .destructive) { run(.forgetPurposes) }
        } message: {
            Text("This removes saved purposes for \(folder) and all its descendant folders. This cannot be undone.")
        }
        .onAppear { run(.load) }
    }

    private func chooseInstructionFile() {
        let panel = NSOpenPanel()
        panel.title = "Review Folder Instruction File"
        panel.message = "Choose a text file directly in this folder. The supported instruction is “Keep recognized drafts in place.”"
        panel.directoryURL = URL(fileURLWithPath: folder, isDirectory: true)
        panel.resolvesAliases = false
        guard panel.runModal() == .OK, let selected = panel.url else { return }
        run(.reviewInstruction, file: selected.path)
    }

    private func run(_ action: Action, preservePurpose: Bool = false, file: String? = nil) {
        busy = true
        error = nil
        let text = purpose
        let folder = folder
        DispatchQueue.global(qos: .userInitiated).async {
            do {
                let createStorage = action != .load && action != .reviewInstruction
                let data = try preparePurposeStorage(folder: URL(fileURLWithPath: folder), storage: purposeStorageDirectory(), create: createStorage)
                if action == .load && !FileManager.default.fileExists(atPath: data.path) {
                    DispatchQueue.main.async {
                        busy = false
                        memory = nil
                        if !preservePurpose { purpose = suggestedPurpose ?? "" }
                    }
                    return
                }
                let executable = AdapterLocator.executable("pairfinder-purpose", override: "PAIRFINDER_PURPOSE")
                let process = Process()
                process.executableURL = URL(fileURLWithPath: executable)
                process.arguments = [data.path, action.rawValue, folder] + (file.map { [$0] } ?? [])
                let output = Pipe()
                let input = Pipe()
                let errors = Pipe()
                process.standardOutput = output
                process.standardError = errors
                process.standardInput = input
                try process.run()
                if action == .set { input.fileHandleForWriting.write(Data(text.utf8)) }
                try? input.fileHandleForWriting.close()
                let result = output.fileHandleForReading.readDataToEndOfFile()
                let failure = errors.fileHandleForReading.readDataToEndOfFile()
                process.waitUntilExit()
                guard process.terminationStatus == 0 else { throw NSError(domain: "Purpose", code: Int(process.terminationStatus), userInfo: [NSLocalizedDescriptionKey: String(data: failure, encoding: .utf8) ?? "Purpose operation failed"]) }
                let decoder = JSONDecoder()
                decoder.keyDecodingStrategy = .convertFromSnakeCase
                let record = action == .load ? try decoder.decode(FolderMemoryRecord.self, from: result) : nil
                let reviewed = action == .reviewInstruction ? try decoder.decode(InstructionRecord.self, from: result) : nil
                DispatchQueue.main.async {
                    busy = false
                    if let record {
                        memory = record
                        if !preservePurpose { purpose = record.purpose?.purpose ?? suggestedPurpose ?? "" }
                    } else if let reviewed {
                        instructionReview = reviewed
                    } else {
                        if action == .trustInstruction { instructionReview = nil }
                        run(.load, preservePurpose: action == .protectDrafts || action == .forgetDraftProtection || action == .trustInstruction)
                    }
                }
            } catch {
                DispatchQueue.main.async { busy = false; self.error = error.localizedDescription }
            }
        }
    }
}
