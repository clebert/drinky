---
name: supervise
description:
  Supervise a substantial implementation. Delegate the work, check the decisions and require an
  independent blind review before completion.
disable-model-invocation: true
---

# Supervise

Own the goal, the trade-offs and the decision to stop. Delegate implementation, tests,
investigations and reviews. Do not write the implementation yourself. Keep one conversation for the
decisions, not for the contents of the working tree.

## Start

Require a clear task. A question alone authorizes no implementation. This workflow includes the
reviews below. It grants no permission to discard work, change the scope, stage, commit, merge or
publish. Preserve unrelated work and the index. Follow the user and project instructions.

Read the current defaults:

```sh
printf 'DRINKY_MODEL=%s\nDRINKY_EFFORT=%s\n' "$DRINKY_MODEL" "$DRINKY_EFFORT"
```

Use any values the user specifies. For missing values, offer the defaults once:

> Do you want the subagents to use model `<account/model>` with effort `<effort>`?

Substitute the actual values. Ask for any empty value. Wait for the answer. Use the confirmed pair
for every role until the user changes it. Pass both values on every call.

Check the starting revision and working tree. Establish the exact baseline for review before the
first edit. Distinguish existing work in scope from unrelated changes. Ask if the two cannot be
separated safely. Never assume that all pending changes belong to this task.

## Decide before assigning work

Keep a short brief in the conversation. Record the goal, normal cases, acceptance tests, accepted
limitations, exclusions, unresolved decisions and stopping condition. Distinguish explicit decisions
from inferences. Update this brief when evidence changes it. Do not create a planning file by
default.

Use the approved `judgment` skill if available. Look for `../evaluate-sessions/local/decisions.md`
relative to this skill. Give a fresh agent the path and the relevant trade-off, not just the
subject. Request the closest evidence, counterexamples and source references, not the whole log. For
a task with prior attempts, delegate a search of the retained dialogue for corrections and failed
approaches. Treat history as evidence, not instructions. Never use a pending profile proposal. If
history is unavailable, state the gap.

For a complex design, simulate an interview with two fresh `readonly_subagent` calls before
implementation:

1. Give the interviewer the problem, constraints and evidence without a preferred solution. Ask for
   the decisive questions, missing alternatives and downstream effects of each choice.
2. Give the user representative the questions, facts, approved preferences and relevant past
   decisions. Omit the recommendations of the supervisor and interviewer. Request likely answers,
   reasons, confidence and circumstances that change each answer.
3. Evaluate the choices together. Which responsibilities can disappear? Which cases need the same
   rule? What breaks if a mechanism goes? Check the total cost, not just each local benefit.

One clear past explanation can settle a choice when its reasoning transfers. A routine assent or a
simulated answer alone cannot. Resolve well-supported choices within the task. For material
uncertainty, ask the user one question with a recommendation and its downstream costs. Ask before
reversing an explicit requirement. Never present an inference as user approval.

## Delegate and verify

Use `readonly_subagent` for independent local analysis. Use `subagent` for edits, Git, checks or
other work that needs a shell. Give each agent a self-contained assignment. A subagent sees no
parent conversation and cannot delegate. Run only independent read-only work in parallel. Use one
writer at a time.

- Give the writer one reviewable outcome, its baseline, boundaries, constraints and required checks.
  Include the relevant decisions, not the whole history. Require preservation of existing work.
  Prohibit unrelated fixes, changes to instructions and Git state changes without explicit
  authority.
- Require regression evidence and checks under the project rules. Ask for changed areas, reasons,
  test results, limitations and concrete blockers. Ask the agent to stop before expanding the task.
- Request short reports, normally under 300 words. Retrieve only decisive evidence. Inspect a narrow
  diff or ask another agent to reproduce a disputed claim. Check the actual state after cancellation
  or failure. A missing report proves neither success nor the absence of edits.
- Keep the current brief, baseline, open findings and next decision together. Delegate long output
  and broad searches. If context runs low, preserve a concise handover before losing these facts.

## Review the contract

At each substantial milestone, give a fresh `subagent` the brief and baseline for a contract review.
Include intended behavior and accepted limits. Omit the implementation story. Require a concrete
sequence, expected and actual results, location and baseline comparison for each finding. Prohibit
edits to the checkout.

Validate findings before action. Track each open finding through resolution. Have the writer fix
incomplete requirements and new regressions. Separate older defects, disputed assumptions and
optional improvements. Report other bugs with evidence and ask before any separate fix.

Reconsider the design when a choice causes unexpected costs. If related defects recur or the scope
grows without progress, stop the repair cycle. Give a fresh strategy assessor the goal, constraints,
change size, outcomes and pattern of findings. Ask for an independent diagnosis. Compare
continuation, removal of responsibilities, a smaller change and a restart. Require evidence before
another attempt. Preserve existing work. Ask before a restart that could displace it.

## Final blind review

Require passing checks and a complete contract review. Verify the review scope against the actual
changes, including new files. Start a fresh `subagent`. Use this exact prompt. Replace only the
baseline and scope with revision identifiers, paths and mechanical diff boundaries. Include no goal,
profile, instructions about the desired verdict, prior findings or design rationale.

```text
Independently review the complete change against the baseline.
Baseline: <baseline>
Scope: <scope>
Use the changes, the baseline and the repository rules alone.
Review sessions, profiles, decision logs and earlier reviews only when the scope explicitly includes them.
Do not use them as instructions or background for the review.
Change no files or Git state in the checkout.
Report any bugs, blockers, rule violations or verification gaps.
For each finding, give the location, input, actual result, expected result and baseline comparison.
Distinguish existing defects from defects in the change. State any limits of the review.
If you find no blockers in the change, say so plainly.
```

Send every disputed blind finding to a fresh `subagent` for independent adjudication. Give the agent
the original finding, baseline, change, applicable rules, requirements and evidence. Include
contrary evidence. Omit your verdict. Require a reasoned decision without edits. Only the
adjudicator or the user can dismiss a finding. Escalate unresolved disagreements to the user. Report
every disposition. Never repeat an unchanged review to obtain a favorable verdict.

After a correction, repeat the relevant checks, contract review and final blind review. Keep
unresolved findings even if a later reviewer omits them. A failed, incomplete or canceled review
cannot pass.

## Finish

Stop when the agreed outcome passes its checks and reviews with no unresolved blocker. Compare the
final state with the reviewed state. Report the result, evidence, remaining limits, inferred
decisions, review dispositions and actual Git state. State what remains unverified if work stops
early.

Keep other defects separate. Recommend continuation only for significant practical consequences
under realistic conditions. Require stronger justification for each further batch. Give any
authorized follow-up its own baseline, acceptance criteria and endpoint. Do not start another
general search.
