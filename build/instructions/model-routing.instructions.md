---
name: 'Model routing and delegation'
description: 'Which model to use for which kind of work, and when to hand off to a specialist agent.'
applyTo: '**'
---

# Model routing

Installed by [agent-delegation-kit](https://github.com/BSchiwal/agent-delegation-kit).
Regenerate from `registry/policy.json`; do not hand-edit this file.

## Pick the model from the kind of work, not the size of the task

<!-- BEGIN:routing-table -->
| Kind of work | Model |
|---|---|
| Correctness and behaviour review of an ordinary code change. Judgement work, but bounded: the reviewer reads a diff, not a design. | **Claude Sonnet 5.5** (fall back: GPT-6.1 Terra) |
| Review where a miss is costly: numbers that reach a client or decision-maker, security-sensitive changes. | **Claude Opus 5.5** (fall back: Claude Sonnet 5.5, GPT-6.1 Sol) |
| Architecture design, tricky debugging, ambiguous tradeoffs. | **Claude Opus 5.5** (fall back: Claude Sonnet 5.5, GPT-6.1 Sol) |
| Front door for a request: classify it, plan the steps, route each part to a specialist agent, sequence the handoffs, merge the results. | **Claude Sonnet 5.5** (fall back: GPT-6.1 Terra) |
| Write real code against a clear spec. Needs competence, not brilliance. | **Claude Sonnet 5.5** (fall back: GPT-6.1 Terra) |
| Mechanical, verifiable changes - renames, import fixes, formatting, codemods, boilerplate. | **Claude Haiku 5.5** (fall back: MAI Code 2 Flash, GPT-6 Luna) |
| Locate code, trace usages, answer where-is questions. Read-only reconnaissance. | **Claude Haiku 5.5** (fall back: MAI Code 2 Flash, GPT-6 Luna) |
| Condense logs, diffs, docs, meeting notes, test output into something a human or a premium agent can read. | **Claude Haiku 5.5** (fall back: MAI Code 2 Flash, GPT-6 Luna) |
| Docs, READMEs, commit messages, PR descriptions, changelogs. | **Claude Haiku 5.5** (fall back: MAI Code 2 Flash, GPT-6 Luna) |
<!-- END:routing-table -->

Reviewing and reasoning stay on Claude deliberately - a missed bug costs far more
than the tokens, and Claude's reasoning and output quality is the reason to spend
there. Everything else runs on the cheapest model that can finish the job.

## Cheap is measured, not assumed

<!-- BEGIN:cost-list -->
List price per 1M tokens, blended as `0.8 x input + 0.2 x output` (agent turns
are input-heavy). Real billing can differ from list price - measure yours:

- MAI Code 2 Flash - **0.09**
- GPT-6 Luna - **0.18**
- Claude Haiku 5.5 - **0.18**
- GPT-6.1 Terra - **1.80**
- Claude Sonnet 5.5 - **3.60**
- GPT-6.1 Sol - **3.60**
- Claude Opus 5.5 - **7.20**
<!-- END:cost-list -->

<!-- BEGIN:cost-notes -->
- At list price, Claude Haiku 5.5 and GPT-6 Luna tie (blended 0.18), MAI Code 2 Flash is cheapest (0.09), and GPT-6.1 Terra (1.80) is half the price of Claude Sonnet 5.5 (3.60). Claude Opus 5.5 (7.20) is twice Sonnet 5.5 - keep it for review where a miss is costly, and deep reasoning.
- Real billing can rank models differently from list price: a model that writes less or reads less context per task costs less in practice. Where you have billing data, supply observed relative cost multipliers through registry/policy.local.json and route on those.
- Plain code review runs on Sonnet 5.5. Escalate a review to Opus 5.5 when the change is risky and the Sonnet review looks suspiciously clean or misses something.
- Never pick a model that is both worse and pricier than an alternative, or one listed as retired in models.json.
<!-- END:cost-notes -->

## Fewer tokens beats a cheaper model

Most overspend is context, not price per token. Before reaching for a cheaper
model, do these - they save more:

- **Summarise before escalating.** Run a cheap pass over the 50,000-token build
  log and hand the premium model the 500 tokens that matter.
- **Search, do not read.** Grep and read line ranges. Do not read whole files, and
  do not read a directory to "get oriented".
- **Give concrete paths.** Naming `src/client/options.ts:42` costs a few tokens;
  making the model rediscover it costs thousands.
- **One task per session.** Unrelated work in one long thread means every later
  turn re-pays for all the earlier context.
- **Stop when the answer is found.** Completeness for its own sake is pure cost.

## Delegate rather than doing everything inline

When a specialist agent from this kit fits the task, hand off to it - it already
carries the right model and the right instructions:

<!-- BEGIN:agent-list -->
`architect` `bulk-editor` `code-reviewer` `data-model-reviewer` `debugger` `doc-writer` `implementer` `log-triager` `model-builder` `pbir-builder` `pr-scribe` `repo-scout` `security-reviewer` `sql-developer` `test-author` `triage-lead`
<!-- END:agent-list -->

The highest-value pattern in the kit is **cheap model implements, premium Claude
model reviews**. It generally beats doing the whole job on a premium model, and
it beats doing the whole job cheaply. Do not skip the review to save money - that
is the one saving that reliably costs more later.

Do not delegate a one-file change with an obvious fix. Spinning up three agents
for it costs more than doing it, in both tokens and latency.
