import AppKit
import SwiftUI

struct PurposeFolder: Identifiable {
    let path: String
    var id: String { path }
}

private struct PurposeRecord: Decodable {
    let source: String
    let purpose: String
}

struct PurposeSheet: View {
    let folder: String
    var suggestedPurpose: String?
    @Environment(\.dismiss) private var dismiss
    @State private var purpose = ""
    @State private var source: String?
    @State private var error: String?
    @State private var busy = true
    @State private var confirmForget = false

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Folder purpose").font(.headline)
            Text(folder).textSelection(.enabled)
            if let source { Text(source == folder ? "Explicit purpose for this folder" : "Inherited from \(source)").font(.caption) }
            TextEditor(text: $purpose).frame(minHeight: 100).border(Color.gray).disabled(busy)
            if let error { Text(error).foregroundColor(.red).textSelection(.enabled) }
            HStack {
                Button("Reset to parent") { run("reset") }.disabled(busy)
                Button("Forget this tree") { confirmForget = true }.disabled(busy)
                Spacer()
                Button("Close") { dismiss() }
                Button("Save") { run("set") }.disabled(busy || purpose.utf8.count > 100_000 || purpose.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
        }
        .padding().frame(width: 540)
        .alert("Forget purposes in this tree?", isPresented: $confirmForget) {
            Button("Cancel", role: .cancel) { }
            Button("Forget purposes", role: .destructive) { run("forget") }
        } message: {
            Text("This removes saved purposes for \(folder) and all its descendant folders. This cannot be undone.")
        }
        .onAppear { run("get") }
    }

    private func run(_ action: String) {
        busy = true
        error = nil
        let text = purpose
        let folder = folder
        DispatchQueue.global(qos: .userInitiated).async {
            do {
                let base = try FileManager.default.url(for: .applicationSupportDirectory, in: .userDomainMask, appropriateFor: nil, create: false)
                let data = try preparePurposeStorage(folder: URL(fileURLWithPath: folder), storage: base.appendingPathComponent("PairFinder", isDirectory: true), create: action != "get")
                if action == "get" && !FileManager.default.fileExists(atPath: data.path) {
                    DispatchQueue.main.async { busy = false; purpose = suggestedPurpose ?? ""; source = nil }
                    return
                }
                let executable = ProcessInfo.processInfo.environment["PAIRFINDER_PURPOSE"] ?? URL(fileURLWithPath: FileManager.default.currentDirectoryPath).appendingPathComponent("target/debug/pairfinder-purpose").path
                let process = Process()
                process.executableURL = URL(fileURLWithPath: executable)
                process.arguments = [data.path, action, folder]
                let output = Pipe()
                let input = Pipe()
                let errors = Pipe()
                process.standardOutput = output
                process.standardError = errors
                process.standardInput = input
                try process.run()
                if action == "set" { input.fileHandleForWriting.write(Data(text.utf8)) }
                try? input.fileHandleForWriting.close()
                let result = output.fileHandleForReading.readDataToEndOfFile()
                let failure = errors.fileHandleForReading.readDataToEndOfFile()
                process.waitUntilExit()
                guard process.terminationStatus == 0 else { throw NSError(domain: "Purpose", code: Int(process.terminationStatus), userInfo: [NSLocalizedDescriptionKey: String(data: failure, encoding: .utf8) ?? "Purpose operation failed"]) }
                let record = action == "get" ? try JSONDecoder().decode(PurposeRecord?.self, from: result) : nil
                DispatchQueue.main.async {
                    busy = false
                    if action == "get" { purpose = record?.purpose ?? suggestedPurpose ?? ""; source = record?.source }
                    else { run("get") }
                }
            } catch {
                DispatchQueue.main.async { busy = false; self.error = error.localizedDescription }
            }
        }
    }
}
