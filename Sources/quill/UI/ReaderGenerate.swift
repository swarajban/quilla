import SwiftUI

struct ReaderDraft: View {
    let text: String

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack {
                ProgressView().controlSize(.small)
                Text("Writing summary…").foregroundStyle(Color.muted)
            }
            ScrollView {
                Text(verbatim: text).textSelection(.enabled).lineSpacing(4)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
        .padding(.vertical, 20)
    }
}

struct ReaderGenerate: View {
    let library: MeetingLibrary
    let dir: URL
    let revision: UUID?
    @State private var failure: SummaryFailure?
    @State private var problem: String?
    @State private var checking = false
    @State private var templates = [SummaryTemplate]()
    @State private var template: String?
    @State private var confirmation: SummaryRegeneration.Plan?

    private var busy: Bool { library.generatingSummaries.contains(dir) }

    var body: some View {
        VStack(spacing: 14) {
            if busy {
                ProgressView("Preparing summary…")
            } else {
                Text(failure == nil ? "No summary yet" : "Summary couldn’t finish").font(.headline)
                if let reason = problem ?? failure?.message {
                    Text(verbatim: reason).foregroundStyle(Color.muted).multilineTextAlignment(.center)
                        .frame(maxWidth: 440).fixedSize(horizontal: false, vertical: true)
                }
                if library.readOnly {
                    Text("This library is open for browsing only.").foregroundStyle(Color.muted)
                } else if library.generateSummary != nil {
                    Picker("Template", selection: $template) {
                        Text("Meeting default").tag(nil as String?)
                        ForEach(templates, id: \.id) { item in
                            Text(verbatim: item.name).tag(Optional(item.id))
                        }
                    }
                    .frame(maxWidth: 320).disabled(checking)
                    Button(failure?.retryable == true ? "Try Again…" : "Generate Summary…") {
                        checking = true
                        problem = nil
                        Task {
                            defer { checking = false }
                            do {
                                let plan = try await Self.check(dir)
                                guard library.selection == dir, plan.revision == revision, !plan.replaces else {
                                    library.read()
                                    problem = "The meeting changed. Check the latest version before trying again."
                                    return
                                }
                                confirmation = plan
                            } catch { problem = error.localizedDescription }
                        }
                    }
                    .buttonStyle(.borderedProminent).pointingHand().disabled(checking || library.starting || library.live != nil)
                }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .task(id: busy) {
            guard !busy else { return }
            let result = await Self.details(dir, revision: revision)
            guard !Task.isCancelled else { return }
            (failure, templates) = result
        }
        .confirmationDialog("Generate a summary?", isPresented: Binding(get: { confirmation != nil }, set: {
            if !$0 { confirmation = nil }
        }), presenting: confirmation) { plan in
            Button("Generate Summary") {
                Task {
                    do { try await Self.submit(plan, for: dir, template: template, library: library) }
                    catch { problem = error.localizedDescription }
                }
            }
            Button("Cancel", role: .cancel) {}
        } message: { plan in
            Text(verbatim: plan.confirmation)
        }
    }

    nonisolated private static func details(_ dir: URL, revision: UUID?) async -> (SummaryFailure?, [SummaryTemplate]) {
        (SummaryFailure.read(in: dir, revision: revision), SummaryTemplates.all())
    }

    nonisolated private static func check(_ dir: URL) async throws -> SummaryRegeneration.Plan {
        try SummaryRegeneration.plan(for: dir)
    }

    static func submit(_ plan: SummaryRegeneration.Plan, for dir: URL, template: String?, library: MeetingLibrary,
                       recheck: (URL) async throws -> SummaryRegeneration.Plan = check) async throws {
        let changed = MeetingWork.SummaryRefused(message: "The meeting or its settings changed. Try again.")
        guard !plan.replaces, let generate = library.generateSummary,
              library.generatingSummaries.insert(dir).inserted else { throw changed }
        defer { library.generatingSummaries.remove(dir) }
        let fresh = try await recheck(dir)
        guard library.selection == dir, !library.readOnly, !library.starting, library.live == nil,
              !library.processing.contains(dir.lastPathComponent), fresh == plan,
              SummaryDrafts.shared.draft(for: dir) == nil else { throw changed }
        if let ask = fresh.consent { try MeetingPolicy.grant(ask) }
        try await generate(dir, template, plan)
        if library.selection == dir { library.read() }
    }
}
