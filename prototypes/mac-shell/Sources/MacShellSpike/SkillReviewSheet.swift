import PaneNavigation
import SwiftUI

struct SkillReviewSheet: View {
    let review: SkillReview
    let replacing: ReviewedSkills.Entry?
    let enable: (SkillSampleSelection.Preview) throws -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var worker = ListingWorker()
    @State private var preview: SkillSampleSelection.Preview?
    @State private var loading = false
    @State private var error: String?

    private var skill: SpringCleaningSkill? { try? review.compatibility.get() }
    private var toolAvailable: Bool { FileManager.default.isExecutableFile(atPath: CleaningCommands.builtInExecutable) }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(replacing == nil ? "Inspect Skill" : "Review Skill Update").font(.headline)
            Text(verbatim: review.source.path).lineLimit(1).truncationMode(.middle).textSelection(.enabled)
            if case .failure(let issue) = review.compatibility {
                Text(issue.localizedDescription).foregroundStyle(.secondary)
                if replacing != nil {
                    Text("The saved revision remains available.").foregroundStyle(.secondary)
                }
            } else if !toolAvailable {
                Text("Missing tool: pairfinder-cleaning").foregroundStyle(.secondary)
            } else {
                Text("Try a metadata-only preview with generated sample files. Each use of the enabled menu item asks you to approve its folder.")
                    .foregroundStyle(.secondary)
            }
            ScrollView {
                VStack(alignment: .leading, spacing: 10) {
                    if let preview {
                        GroupBox("Sample Preview") {
                            Grid(alignment: .leading, horizontalSpacing: 16) {
                                GridRow {
                                    Text("Original").fontWeight(.semibold)
                                    Text("Proposed").fontWeight(.semibold)
                                }
                                ForEach(preview.entries, id: \.path) { entry in
                                    GridRow {
                                        Text(verbatim: entry.path.joined(separator: "/"))
                                        Text(verbatim: entry.proposed?.joined(separator: "/") ?? "Keep in place")
                                    }
                                }
                            }
                            .frame(maxWidth: .infinity, alignment: .leading)
                        }
                    }
                    if let portable = review.portableSkill {
                        LabeledContent("Name", value: portable.name)
                        LabeledContent("Workflow", value: "Spring Cleaning")
                        LabeledContent("Draft grouping", value: portable.draftsWithCustomers ? "Under each customer" : "Grouped together")
                        LabeledContent("Tool", value: "pairfinder-cleaning")
                        LabeledContent("Access", value: "Read-only folder metadata")
                    } else {
                        Text("Declarations in SKILL.md are unverified.")
                            .foregroundStyle(.secondary)
                        if !review.hasFrontMatter {
                            Text("No delimited frontmatter was found. Inspect the SKILL.md text below.")
                                .foregroundStyle(.secondary)
                        }
                        ForEach(review.declarations, id: \.label) { field in
                            LabeledContent(field.label) {
                                if let text = field.text {
                                    plainText(text)
                                } else {
                                    Text("No simple declaration found").foregroundStyle(.secondary)
                                }
                            }
                            .frame(maxWidth: .infinity, alignment: .leading)
                        }
                    }
                    Divider()
                    if review.licenses.isEmpty {
                        Text("No adjacent license file found").foregroundStyle(.secondary)
                    } else {
                        Text("Terms in adjacent license files are unverified.").foregroundStyle(.secondary)
                    }
                    ForEach(review.licenses, id: \.filename) { license in
                        DisclosureGroup(license.filename) {
                            if let text = license.text {
                                plainText(text)
                            } else {
                                Text("Unavailable. Expected a regular UTF-8 file of 64 KB or less.")
                                    .foregroundStyle(.secondary)
                            }
                        }
                    }
                    DisclosureGroup("SKILL.md source") {
                        plainText(review.document)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.trailing, 12)
            }
            if let error { Text(error).foregroundStyle(.red).textSelection(.enabled) }
            HStack {
                if loading { ProgressView("Reviewing sample…").controlSize(.small) }
                if skill != nil, toolAvailable {
                    Button("Try Sample") { trySample() }.disabled(loading)
                }
                Spacer()
                Button("Close") { dismiss() }.keyboardShortcut(.cancelAction)
                if skill != nil {
                    Button(replacing == nil ? "Enable Menu Item" : "Enable Update") {
                        guard let preview else { return }
                        do {
                            try enable(preview)
                            dismiss()
                        } catch { self.error = error.localizedDescription }
                    }
                    .disabled(preview == nil || !toolAvailable)
                }
            }
        }
        .padding(16)
        .frame(width: 660, height: 510)
        .onDisappear { worker.cancel() }
    }

    private func trySample() {
        preview = nil
        error = nil
        do {
            let sample = try SkillSampleSelection(review: review)
            guard let arguments = sample.request.reviewArguments(
                folderApproved: true, draftsWithCustomers: nil, exclusions: "", purposeStorage: nil
            ) else { return }
            loading = true
            worker.submit(executable: CleaningCommands.builtInExecutable, arguments: arguments) { result in
                loading = false
                do {
                    preview = try sample.preview(from: result.get())
                } catch { self.error = error.localizedDescription }
            }
        } catch { self.error = error.localizedDescription }
    }

    private func plainText(_ text: String) -> some View {
        Text(verbatim: text.isEmpty ? "Empty file" : text)
            .font(.system(.body, design: .monospaced))
            .textSelection(.enabled)
            .frame(maxWidth: .infinity, alignment: .leading)
            .fixedSize(horizontal: false, vertical: true)
    }
}
