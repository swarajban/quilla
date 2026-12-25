import Foundation

/// What a summary contains. A template only describes the sections; the
/// grounding rules, the title line and the action item format are shared by
/// every template so the rest of the app can rely on them.
struct SummaryTemplate: Sendable, Equatable, Identifiable {
    let id: String
    let name: String
    /// One line for a picker.
    let detail: String
    /// The sections to write after the title, in the template's own words.
    let sections: String

    static let builtIn: [Self] = [.general, .oneOnOne, .standup, .interview, .customerCall, .brainstorm]

    static func builtIn(_ id: String) -> Self? {
        builtIn.first { $0.id == id }
    }

    static let general = Self(
        id: "general", name: "General", detail: "Decisions, action items, open questions, then each topic",
        sections: """
        ## Summary
        At most two sentences: what the meeting was about and what came out of it.

        ## Decisions
        One bullet for each decision that was actually made.

        ## Action items
        One bullet for each commitment, in the action item format.

        ## Open questions
        One bullet for each question that was raised and left unanswered or deferred.

        After those, one `## ` section for each main topic, in the order discussed. Title it with a short \
        name for the topic and give 2 to 6 bullets with the specifics: what was said, by whom when that \
        matters, the numbers and the reasons. Do not repeat a decision or action item word for word.
        """)

    static let oneOnOne = Self(
        id: "one-on-one", name: "1:1", detail: "Updates, feedback, growth, blockers and follow-ups",
        sections: """
        ## Summary
        At most two sentences: the main thread of the conversation and where it ended.

        ## Updates
        What each person reported on their work, one bullet per item, starting with who.

        ## Feedback
        Feedback given in either direction, kept close to the words used, with who said it to whom.

        ## Growth
        Career, goals, learning or scope, only if they were discussed.

        ## Blockers and asks
        What is in the way, and what either person asked the other for.

        ## Decisions
        One bullet for each decision that was actually made.

        ## Action items
        One bullet for each commitment, in the action item format.

        ## For next time
        Topics either person said they want to come back to.
        """)

    static let standup = Self(
        id: "standup", name: "Standup", detail: "Per person: done, next, blocked",
        sections: """
        ## Summary
        One or two sentences: where the team is and the one thing that most needs attention.

        ## Blockers
        One bullet for each blocker: who is blocked, on what, and who can unblock them if that was said.

        Then one `## ` section for each person who gave an update, titled with their name as shown in \
        the transcript, with up to three bullets that start with **Done:**, **Next:** and **Blocked:**. \
        Leave out a bullet the person did not cover.

        ## Action items
        One bullet for each commitment beyond a person's own stated plan, in the action item format.
        """)

    static let interview = Self(
        id: "interview", name: "Interview", detail: "Background, evidence for and against, notable answers",
        sections: """
        ## Summary
        At most two sentences: who was interviewed, for what (if stated), and the overall shape of the \
        conversation. Do not give a hire or no-hire recommendation unless a speaker gave one.

        ## Background
        The candidate's experience as they described it: roles, companies, years, projects.

        ## Strengths
        One bullet each, with the answer or example from the conversation that shows it.

        ## Concerns
        One bullet each, with what was said that raises it. Only concerns that the conversation supports.

        ## Notable answers
        The questions that mattered and the gist of each answer, as **Question** then the answer.

        ## Candidate's questions
        What the candidate asked and what they were told.

        ## Action items
        Next steps anyone committed to, in the action item format.
        """)

    static let customerCall = Self(
        id: "customer-call", name: "Customer call", detail: "Their context, needs, objections, requests and next steps",
        sections: """
        ## Summary
        At most two sentences: who the customer is, why the call happened and where it landed.

        ## Customer context
        Their company, team, current setup and tools, only as they stated them.

        ## Needs and pain points
        One bullet each, in the customer's own terms, with how much it matters to them if they said.

        ## Feedback and objections
        What they liked, what they pushed back on, and concerns about price, timing, security or fit.

        ## Requests
        Features or changes they asked for, each with the reason they gave.

        ## Budget and timeline
        Only what was stated: amounts, dates, renewal, who signs off.

        ## Decisions
        One bullet for each thing both sides agreed on.

        ## Action items
        One bullet for each commitment by either side, in the action item format.

        ## Open questions
        Questions left unanswered on either side.
        """)

    static let brainstorm = Self(
        id: "brainstorm", name: "Brainstorm", detail: "Ideas by theme, favorites, concerns and what was parked",
        sections: """
        ## Summary
        At most two sentences: the question being explored and the direction the group leaned.

        ## Ideas
        Every distinct idea, one bullet each, grouped by theme with the theme in bold at the start of its \
        first bullet. Say who proposed it when that is clear. Keep ideas nobody picked up.

        ## Favorites
        The ideas the group leaned toward, and the reasons given.

        ## Concerns
        Risks and objections raised, each with the idea it applies to.

        ## Parked
        Ideas or topics explicitly set aside for later.

        ## Decisions
        One bullet for each decision that was actually made.

        ## Action items
        One bullet for each commitment, in the action item format.

        ## Open questions
        Questions that were raised and left unanswered.
        """)
}
