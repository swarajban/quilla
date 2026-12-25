import SwiftUI

@MainActor
struct LibraryView: View {
    let library: Library
    @Environment(\.dismiss) private var dismiss
    @Environment(\.scenePhase) private var scenePhase
    @State private var feed = LibraryFeed()
    @State private var query = ""
    @State private var source: LibrarySource?
    @State private var request = UUID()
    @State private var submitted = LibrarySearch()
    @State private var more = false
    @State private var completed: UUID?

    var body: some View {
        NavigationStack {
            List {
                Picker("Recorded on", selection: $source) {
                    Text("All").tag(nil as LibrarySource?)
                    Text("Mac").tag(LibrarySource.mac as LibrarySource?)
                    Text("iPhone").tag(LibrarySource.ios as LibrarySource?)
                }
                .pickerStyle(.segmented)
                .listRowBackground(Color.clear)
                .listRowInsets(EdgeInsets())
                if let error = feed.error {
                    Section {
                        Text(error)
                        Button("Try again") { request = UUID() }
                    }
                }
                if feed.entries.isEmpty && !feed.loading && feed.error == nil && completed != nil {
                    ContentUnavailableView(
                        submitted.query.isEmpty ? "No saved meetings" : "No matches",
                        systemImage: submitted.query.isEmpty ? "books.vertical" : "magnifyingglass",
                        description: Text(submitted == LibrarySearch()
                            ? "Meetings you save to this library will appear here."
                            : "Try another search or recording source.")
                    ).listRowBackground(Color.clear)
                }
                ForEach(feed.entries) { entry in
                    NavigationLink(value: entry) {
                        VStack(alignment: .leading, spacing: 6) {
                            Text(entry.title).font(.headline).lineLimit(3)
                            MeetingMetadata(entry: entry)
                            if let excerpt = entry.excerpt {
                                Text(excerpt).font(.subheadline).lineLimit(3).foregroundStyle(.secondary)
                            }
                        }.padding(.vertical, 5)
                    }
                }
                if feed.loading {
                    ProgressView("Loading meetings…").frame(maxWidth: .infinity)
                } else if feed.nextOffset != nil && feed.error == nil {
                    Button("Show more meetings") {
                        more = true
                        request = UUID()
                    }
                }
            }
            .navigationTitle("Library")
            .navigationDestination(for: LibraryEntry.self) { entry in
                SavedReader(library: library, entry: entry)
            }
            .toolbar {
                ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } }
            }
            .searchable(text: $query, placement: .navigationBarDrawer(displayMode: .always),
                        prompt: "Titles, summaries and transcripts")
            .autocorrectionDisabled()
            .onSubmit(of: .search) { submit() }
            .onChange(of: source) { _, _ in submit() }
            .onChange(of: query) { _, value in
                if value.isEmpty && !submitted.query.isEmpty { submit() }
            }
            .task(id: request) {
                let id = request
                guard completed != id else { return }
                await feed.load(submitted, library: library, more: more)
                if !Task.isCancelled && id == request { completed = id }
            }
        }
        .overlay {
            if scenePhase != .active { Color.paper.ignoresSafeArea() }
        }
    }

    private func submit() {
        submitted = LibrarySearch(query: query.trimmingCharacters(in: .whitespacesAndNewlines), source: source)
        more = false
        request = UUID()
    }
}

private struct MeetingMetadata: View {
    let entry: LibraryEntry

    var body: some View {
        Label("\(entry.source.name) · \(entry.startedAt.formatted(date: .abbreviated, time: .shortened)) · \(Meeting.clock(entry.durationMs))",
              systemImage: entry.source == .mac ? "desktopcomputer" : "iphone")
            .font(.caption).foregroundStyle(.secondary)
    }
}

@MainActor
private struct SavedReader: View {
    let library: Library
    let entry: LibraryEntry
    @State private var meeting: SavedMeeting?
    @State private var error: String?
    @State private var attempt = 0

    var body: some View {
        Group {
            if let meeting {
                SavedContent(meeting: meeting)
            } else if let error {
                ContentUnavailableView {
                    Label("Couldn’t open meeting", systemImage: "exclamationmark.triangle")
                } description: {
                    Text(error)
                } actions: {
                    Button("Try again") { attempt += 1 }
                }
            } else {
                ProgressView("Opening meeting…")
            }
        }
        .navigationBarTitleDisplayMode(.inline)
        .task(id: attempt) {
            guard meeting == nil else { return }
            error = nil
            do {
                let result = try await library.read(entry.id)
                if !Task.isCancelled { meeting = result }
            } catch {
                if !Task.isCancelled { self.error = LibraryError.readHint(for: error, detail: true) }
            }
        }
    }
}

struct SavedContent: View {
    let meeting: SavedMeeting
    @State private var selection = 0
    @State private var find = ""
    @State private var lines = [String]()
    @State private var loading = true

    private var section: ReadingSection { meeting.sections[selection] }

    var body: some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 16) {
                Text(meeting.entry.title).font(.system(.title, design: .serif).weight(.medium))
                    .accessibilityAddTraits(.isHeader)
                MeetingMetadata(entry: meeting.entry)
                if meeting.sections.count > 1 {
                    Picker("Read", selection: $selection) {
                        ForEach(meeting.sections.indices, id: \.self) { index in
                            Text(meeting.sections[index].title).tag(index)
                        }
                    }
                    .pickerStyle(.menu)
                    .buttonStyle(.bordered)
                } else {
                    Text(section.title).font(.headline)
                }
                if loading {
                    ProgressView()
                } else if lines.isEmpty {
                    Text(find.isEmpty ? "No text available." : "No matching lines in this section.")
                        .foregroundStyle(.secondary)
                } else {
                    ForEach(lines.indices, id: \.self) { index in
                        ReadingLine(text: lines[index])
                    }
                }
            }
            .padding(20)
        }
        .scrollDismissesKeyboard(.interactively)
        .searchable(text: $find, prompt: "Find in \(section.title.lowercased())")
        .autocorrectionDisabled()
        .toolbar {
            ToolbarItem(placement: .primaryAction) {
                ShareLink(item: section.content) {
                    Label("Share \(section.title.lowercased())", systemImage: "square.and.arrow.up")
                }.disabled(section.content.isEmpty)
            }
        }
        .task(id: Search(section: selection, text: find)) {
            loading = true
            if !find.isEmpty { try? await Task.sleep(for: .milliseconds(180)) }
            guard !Task.isCancelled else { return }
            let matches = await section.lines(matching: find)
            guard !Task.isCancelled else { return }
            lines = matches
            loading = false
        }
    }

    private struct Search: Equatable {
        let section: Int
        let text: String
    }
}

private struct ReadingLine: View {
    let text: String

    var body: some View {
        Group {
            if text.hasPrefix("#") && text.drop(while: { $0 == "#" }).first == " " {
                Text(String(text.drop(while: { $0 == "#" || $0 == " " })))
                    .font(.headline).accessibilityAddTraits(.isHeader)
            } else if text.hasPrefix("- ") || text.hasPrefix("* ") {
                HStack(alignment: .firstTextBaseline) {
                    Text("•").foregroundStyle(Color.pine)
                    Text(String(text.dropFirst(2)))
                }
            } else {
                Text(text)
            }
        }
        .lineSpacing(5)
        .textSelection(.enabled)
    }
}
