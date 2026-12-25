import SwiftUI

struct CalendarSettingsView: View {
    let suggestions: CalendarSuggestions
    let toggle: @MainActor @Sendable (Bool) -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Toggle("Suggest meetings from Calendar", isOn: Binding(
                get: { suggestions.enabled || suggestions.requesting }, set: { toggle($0) }
            )).pointingHand()
            SettingsHint("Choose an event before recording to save its title and guest names on this Mac. Quilla never edits your calendar.")
            if suggestions.requesting {
                Label("Waiting for calendar access…", systemImage: "clock")
                    .font(.callout).foregroundStyle(Color.muted)
            } else if suggestions.denied {
                Label("Allow Full Access in Privacy & Security → Calendars. Recording works without it.",
                      systemImage: "lock")
                    .font(.callout).foregroundStyle(Color.rust).fixedSize(horizontal: false, vertical: true)
                Button("Open Calendar Privacy Settings") {
                    if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Calendars") {
                        NSWorkspace.shared.open(url)
                    }
                }.pointingHand()
            } else if suggestions.enabled {
                Divider()
                Toggle("Include event details in summaries", isOn: Binding(
                    get: { suggestions.summaryConsent != nil }, set: { suggestions.shareWithSummaries($0) }
                )).pointingHand()
                SettingsHint("For new recordings only, send the selected title and guest names to your summary provider. Details may appear in notes you sync or mirror.")
            }
            SettingsHint("Calendar changes take effect immediately.")
        }
    }
}

extension CalendarMeeting {
    var label: String {
        let time = start.formatted(date: Calendar.current.isDateInToday(start) ? .omitted : .abbreviated,
                                   time: .shortened)
        return "\(time) · \(context.title ?? "Meeting")"
    }
}

struct CalendarChoiceView: View {
    @Bindable var choice: CalendarChoice
    @Binding var name: String
    let suggestions: CalendarSuggestions

    var body: some View {
        let hasName = !name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        if suggestions.enabled && !suggestions.denied {
            controls(hasName: hasName)
        }
    }

    private func controls(hasName: Bool) -> some View {
        VStack(alignment: .leading, spacing: 5) {
            Picker(selection: $choice.selection) {
                Text("No calendar event").tag(nil as CalendarMeeting.ID?)
                ForEach(choice.meetings) { event in
                    Text(verbatim: event.label).tag(Optional(event.id))
                }
            } label: {
                Label("Calendar", systemImage: "calendar")
            }
            .disabled(hasName).pointingHand().lineLimit(1)
            .help(choice.selected?.label ?? "Choose a calendar event")
            Text(hasName ? "Using your meeting name instead of Calendar." : suggestions.summaryConsent == nil
                ? "Keep the event title and guest names on this Mac."
                : "Include the selected title and guest names when generating a summary.")
                .font(.callout).foregroundStyle(Color.muted).fixedSize(horizontal: false, vertical: true)
        }
    }
}
