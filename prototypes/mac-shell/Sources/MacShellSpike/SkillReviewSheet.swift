import SwiftUI

struct SkillReviewSheet: View {
    let review: ThirdPartySkillReview
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Inspect Skill").font(.headline)
            Text("This skill is available for inspection only. PairFinder cannot test or activate it, check its tools, or grant it access.")
            ScrollView {
                VStack(alignment: .leading, spacing: 10) {
                    Text("Declarations in SKILL.md and the terms in adjacent license files are unverified.")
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
                    Divider()
                    if review.licenses.isEmpty {
                        Text("No adjacent license file found").foregroundStyle(.secondary)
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
            HStack {
                Spacer()
                Button("Close") { dismiss() }.keyboardShortcut(.cancelAction)
            }
        }
        .padding(16)
        .frame(width: 660, height: 510)
    }

    private func plainText(_ text: String) -> some View {
        Text(verbatim: text.isEmpty ? "Empty file" : text)
            .font(.system(.body, design: .monospaced))
            .textSelection(.enabled)
            .frame(maxWidth: .infinity, alignment: .leading)
            .fixedSize(horizontal: false, vertical: true)
    }
}
