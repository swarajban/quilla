import SwiftUI

struct SyncedMeetingsView: View {
    let browser: SyncedLibrary
    @Environment(\.dismiss) private var dismiss
    @State private var search = ""

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 10) {
                Image(systemName: "cloud").font(.title2).foregroundStyle(Color.rust)
                Text("Synced meetings").font(.system(size: 21, weight: .semibold, design: .serif))
                    .accessibilityAddTraits(.isHeader)
                if let host = browser.host {
                    Text("\(host) · Read only").foregroundStyle(Color.muted).lineLimit(1)
                }
                Spacer()
                Button("Done") { dismiss() }.keyboardShortcut(.cancelAction).pointingHand()
            }.padding(18)
            Divider()
            if browser.host == nil {
                notice(browser.error ?? "Loading…")
            } else {
                HStack(spacing: 0) {
                    sidebar.frame(width: 272).background(Color.rail)
                    Divider()
                    Group {
                        if let error = browser.error {
                            notice(error)
                        } else if let meeting = browser.meeting {
                            SyncedReader(meeting: meeting).id(meeting.id)
                        } else if browser.loading {
                            ProgressView().accessibilityLabel("Loading synced meetings")
                        } else if browser.entries.isEmpty {
                            notice(browser.query.isEmpty ? "No synced meetings yet." : "No matches in this library.")
                        } else {
                            notice("Choose a meeting to read its summary and transcript. Nothing is added to your recordings.")
                        }
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                }
            }
        }
        .frame(minWidth: 760, idealWidth: 960, maxWidth: .infinity, minHeight: 470, idealHeight: 640, maxHeight: .infinity)
        .background(Color.paper).foregroundStyle(Color.type).tint(Color.rust)
        .onDisappear { browser.close() }
    }

    private var sidebar: some View {
        VStack(spacing: 10) {
            HStack(spacing: 8) {
                SearchBox(prompt: "Search server", text: $search, shortcut: "↩", focus: .constant(false),
                          submit: { browser.load(search) })
                let refresh = search.trimmingCharacters(in: .whitespacesAndNewlines) == browser.query
                Button { browser.load(search) } label: {
                    Image(systemName: refresh ? "arrow.clockwise" : "arrow.right.circle.fill").font(.title3)
                }
                .accessibilityLabel(refresh ? "Refresh synced meetings" : "Search server")
                .buttonStyle(.plain).pointingHand()
            }.padding(.horizontal, 14).padding(.top, 16)
            HStack {
                Text(browser.query.isEmpty ? "Recent" : "Results for “\(browser.query)”")
                    .font(.callout.weight(.medium)).lineLimit(1)
                Spacer()
                if browser.loading { ProgressView().controlSize(.small) }
            }.padding(.horizontal, 17).foregroundStyle(Color.muted)
            ScrollView {
                LazyVStack(spacing: 4) {
                    ForEach(browser.entries) { entry in
                        row(entry)
                    }
                    if browser.nextOffset != nil {
                        Button("Load more") { browser.load(more: true) }
                            .disabled(browser.loading).pointingHand().padding(12)
                    }
                }.padding(.horizontal, 8).padding(.bottom, 10)
            }
            .id(browser.query)
        }
    }

    private func row(_ entry: SyncedEntry) -> some View {
        let selected = entry.id == browser.selected
        return Button { browser.open(entry.id) } label: {
            VStack(alignment: .leading, spacing: 6) {
                Text(entry.title).font(.system(size: 14, weight: .semibold)).lineLimit(2)
                HStack(spacing: 5) {
                    Image(systemName: entry.source == .mac ? "desktopcomputer" : "iphone")
                        .accessibilityLabel(entry.source == .mac ? "Mac" : "iPhone")
                    Text(entry.startedAt.formatted(date: .abbreviated, time: .shortened))
                    Spacer(minLength: 0)
                    Text(entry.durationMs < 60_000 ? "<1 min" : "\(entry.durationMs / 60_000) min")
                }.font(.system(size: 11)).foregroundStyle(Color.muted)
                if let excerpt = entry.excerpt, excerpt != entry.title {
                    Text(excerpt).font(.callout).foregroundStyle(Color.muted).lineLimit(2)
                }
            }
            .padding(10).frame(maxWidth: .infinity, alignment: .leading)
            .background(Color.rust.opacity(selected ? 0.12 : 0), in: RoundedRectangle(cornerRadius: 8))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain).pointingHand()
        .accessibilityAddTraits(selected ? .isSelected : [])
    }

    private func notice(_ message: String) -> some View {
        VStack(spacing: 12) {
            Plume().frame(width: 40, height: 40)
            Text(message).font(.system(size: 15)).lineSpacing(4).foregroundStyle(Color.muted)
                .multilineTextAlignment(.center).frame(maxWidth: 320)
        }
        .padding(24).frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

private struct SyncedReader: View {
    let meeting: SyncedMeeting
    @State private var transcript = false

    var body: some View {
        let summary = meeting.summary?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        VStack(alignment: .leading, spacing: 16) {
            Text(meeting.title).font(.system(size: 26, weight: .semibold, design: .serif))
                .lineLimit(3).accessibilityAddTraits(.isHeader).textSelection(.enabled)
            if !summary.isEmpty {
                Picker("Show", selection: $transcript) {
                    Text("Summary").tag(false)
                    Text("Transcript").tag(true)
                }
                .pickerStyle(.segmented).labelsHidden().frame(width: 210)
            } else {
                Text("Transcript").font(.headline).foregroundStyle(Color.sage)
            }
            Divider()
            ScrollView {
                if transcript || summary.isEmpty {
                    let lines = meeting.transcript.split(whereSeparator: \.isNewline)
                    LazyVStack(alignment: .leading, spacing: 12) {
                        ForEach(lines.indices, id: \.self) { index in
                            Text(verbatim: String(lines[index])).textSelection(.enabled)
                        }
                    }
                    .font(.system(size: 15)).lineSpacing(5)
                } else {
                    MarkdownText(markdown: summary, linking: false)
                }
            }
            .id(transcript)
        }
        .padding(24)
    }
}
