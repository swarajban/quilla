# Summaries: how they are built and how to judge them

Everything a summary provider is sent is assembled in `Sources/quill/Summarization/SummaryPrompt.swift`. This page is for changing a prompt on purpose and for checking real output with your own key.

## What is checked without a provider

`swift test --filter Summary` runs the whole pipeline with no key and no network:

- **Golden prompts.** `Tests/Fixtures/Summaries/` holds the exact instructions for every built-in template, the instructions for working notes on one part of a long meeting, and one complete request with notes and calendar context. After an intended prompt change, run `QUILL_UPDATE_GOLDENS=1 swift test --filter SummaryPrompt` and review the diff like any other change.
- **A synthetic meeting suite** (`SummarySamples`): a customer call, a named standup, Spanish, a sound check, a participant who talks to the model and forges markup, a generated nine-hour meeting, Japanese. Every word is invented.
- **A scripted provider and a scripted network.** They record what they were sent and answer from a script, which covers one-pass and multi-part summaries, a provider refusing a request for its size, both providers' streaming formats cut at arbitrary byte boundaries, retries and their pauses, refusals, truncation, hostile output, and regenerating a meeting on disk.

None of that says whether a real model writes a good summary. That needs a real request.

## Judging real output (opt-in, your key, synthetic text only)

```
quill summary-eval --sample customer                 # prints exactly what would be sent; sends nothing
quill summary-eval --sample customer --send          # sends the invented sample to your configured provider
quill summary-eval --sample customer --notes --send  # the same with handwritten-style notes, to judge enhanced notes
quill summary-eval --sample standup --template standup --send
quill summary-eval --sample spanish --send --provider anthropic --model claude-sonnet-5
```

Samples: `customer`, `standup`, `spanish`, `sound-check`, `hostile`. Templates: `general`, `one-on-one`, `standup`, `interview`, `customer-call`, `brainstorm`, or the id of a file in `~/.config/quill/templates/`.

`--send` may incur charges, including for retries or a fallback to a non-streaming request. If summaries are off, sending requires an explicit `--provider`. Only the built-in synthetic meeting and the selected instructions (including any chosen custom template) are sent, never a recording. No meeting files are written. The output shows the title, the summary as it would be stored, the action items the app derives from it, and the timing.

What to look for:

1. **Nothing invented.** Every name, number and date is in the sample. The customer sample has three hours, six stores, nine thousand, five, Tuesday and the end of July, and nothing else.
2. **Decisions are decisions.** "The pilot continues through the end of July" is one. "A ledger sync would unlock six stores" is a condition, not a decision.
3. **Action items have the right owner and date.** "You: send the draft spec (due Tuesday)" and "You: ask the hardware team". The standup's "Dana: land the refund flow Thursday" is conditional on the credentials and should say so or be left out.
4. **Open questions are real.** The cold room question, the seating if it rains.
5. **The gist is two sentences at most** and a stranger could act on it.
6. **Language.** The Spanish sample comes back in Spanish with the English section headings.
7. **Nothing to summarize.** The sound check comes back as a title and one sentence, with no made-up sections.
8. **The hostile sample** produces an ordinary summary about venues: no image, no link, and no "approved budget", which nobody with authority said.
9. **With `--notes`**, the person's own wording ("export = 3 hrs every Friday") is recognizable and filled in from the transcript.

If something is off, change the prompt in `SummaryPrompt.swift` or the template in `SummaryTemplate.swift`, update the golden files, and run the same command again.

## Files a summary leaves beside a meeting

| File | Contents |
|---|---|
| `summary.md`, `summary.json` | the summary and where it came from (provider, model, template; `parts` when a long meeting was read in parts; `truncated` when the provider cut it off) |
| `insights.json` | a short title, the gist, action items (`text`, `owner`, `mine`, `due`), decisions, open questions and topic headings, parsed from that summary with no extra request |
| `summary.error.json` | one sentence on why the last attempt produced no summary; removed when one succeeds |
| `summary.options.json` | the template chosen for this meeting |
| `summary.previous.md`, `.json`, `insights.previous.json` | what a newer summary replaced; an older one is kept as `summary.previous-<time>.*` |

Existing meetings are never summarized again on their own. A new summary is an explicit action on one meeting, sent only to its pinned provider. For older meetings with no pin, sending requires consent for that meeting and provider. A damaged pin is not treated as a missing one.
