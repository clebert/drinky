---
name: supervise
description: Delegate implementation and verify the result independently.
disable-model-invocation: true
---

# Supervise

Usage: `/skill:supervise <task>`

Follow user and project rules. Decide within scope. Never implement directly. Normally assign one
implementation owner and one fresh independent verifier. Add roles only for distinct needs. Keep
standalone `review` separate.

Require clear instructions for edits. Questions authorize none. Change instructions only by explicit
request. Preserve existing work and the index. Exclude unrelated edits. This skill grants no Git
authority. Never create checkpoints, clean the tree or write to a remote.

## Choose the workers

The session model and effort form the supervisor pair. Read them once per turn before delegation:

```sh
printf 'DRINKY_MODEL=%s\nDRINKY_EFFORT=%s\n' "$DRINKY_MODEL" "$DRINKY_EFFORT"
```

Accept a worker selection in the request or the reply without confirmation. A model alone uses the
session effort. An effort alone uses the current worker model or, by default, the session model.
Ignore examples and choices for other skills.

**Interactive:** Reuse the worker pair in this conversation until the user changes it. If the user
has not chosen workers, ask once before delegation. Insert the actual session values:

> Use `<account/model>` at `<effort>` for workers in this conversation?

A `yes` accepts that pair. Accept a different choice directly. Ask for clarification only if the
choice is unclear. Keep the selection in the conversation, not in a file.

**Unattended:** Start each task with the session pair. Apply explicit worker choices only to that
task. Never ask or change the interactive selection.

Before each call, compare the selected pair with the current session pair. If they match, omit
`model` and `effort`. Drinky supplies both. Otherwise, copy both values exactly from the confirmed
selection. Never reconstruct a model name. Stop incomplete if a required value or model is
unavailable. Never substitute another pair.

Use the worker pair for all roles unless a responsibility below needs the supervisor pair. Keep one
worker effort regardless of task complexity.

- Use the supervisor pair for an essential independent architecture challenge.
- For high-risk changes, use the supervisor pair for combined or blind verification instead of the
  worker pair. Assess the actual diff. High risk includes effects on user work, persistence, later
  operations, ownership, lifetimes, cancellation, concurrency, public contracts and interactions
  across owners. Include material coverage gaps and disagreements.

If the pairs differ, allow one verification with the supervisor pair per task. Require explicit
approval for each additional one.

## Establish scope

Read the decision brief or plan the user names. Resolve relative plan paths from the project root. A
plan records decisions. It does not grant permission to edit. Implementation needs a clear request,
not a plan file.

Before each assignment, verification or correction, check the relevant decision again. Which user
choice or binding rule requires this result? What simpler option still meets the goal? If a proposal
adds a new responsibility, explain its cost before the user decides. An agent's recommendation or
test does not create a requirement.

Separate requirements from assumptions. Check the basis for each result and the full input sequence.
A reproduction proves the effect, not that a source supplies those inputs. Protect contracts and
user work without a production report. Never pursue speculative extensions.

Reuse approved diagnoses across turns while evidence holds. Never search retained sessions
automatically. Limit authorized searches to the evidence the decision needs.

For investigation only, delegate one bounded inquiry within permission. Verify decisive evidence
yourself. Report and stop without edits or implementation reviews.

Challenge unresolved material choices and recurring premises. Give one fresh `isolated_subagent`
only this brief. Exclude all reviewer opinions, verdicts and proposed repairs from every field.

```text
Original goal: <what the user needs>
Requirements: <only explicit user decisions and binding constraints>
Observed behavior: <what the user does and what the system does next>
Current design, if known: <verified responsibilities, handoffs and state lifetimes>
Which added responsibility, if any, explains the recurring failures?
Can we narrow it, remove it, reuse existing behavior or refuse safely and still meet the goal?
What needs user approval? Do not adjudicate individual findings.
```

## Resolve uncertainty

Before you ask the user or another agent, identify what can settle the question.

- **Routine implementation choice:** Decide within the agreed scope. Disagreement alone does not
  require user input.
- **Missing fact:** Check the narrowest authorized source that can establish it. Another opinion
  cannot supply missing history.
- **User decision:** Bring material architectural and product trade-offs to the user. The user
  decides acceptable risks and permissions. Respect settled decisions.

Preserve pending edits of uncertain origin. Keeping an edit does not clear a review blocker. Never
dismiss a disputed blocker yourself. If the task can succeed with the edit intact and no blocker
exists, proceed without asking.

If the origin affects scope or blocks approval, compare authorized records from before and after the
edit. Passing tests cannot establish the origin. A backup grants no permission to remove work. If
proof is missing, keep the blocker open and offer a specific check before asking for removal. Never
search private sessions without explicit permission.

When you need user input, give enough context to judge the decision without prior knowledge of the
code:

1. Explain the current behavior and the mechanism behind it. Use technical identifiers where they
   clarify the explanation.
2. State what the evidence establishes and what remains unknown. Compare the consequences of the
   alternatives and recommend a next step.
3. Ask one question about a trade-off, a fact the user can supply or permission for the next step.

In unattended mode, stop incomplete if a necessary fact or decision is missing.

## Assign the work

Assign each job once per revision. Fresh calls cannot resume each other. Within a conversation,
reuse unchanged evidence and previously loaded rules. Share brief results and private evidence
paths, not logs or whole files. Exclude secrets, raw sessions and unrelated data.

Keep a short handoff in context, not in a new file. Include the goal, authority, verified inputs,
decisions, open blockers and next action as applicable. When you hand off pending work, include
known evidence of its origin and the scope of permission to replace it. At each phase change,
refresh the handoff from the relevant decisions, not the last agent report. If the basis is unclear,
reread only the relevant instructions and decision sources.

Use `readonly_subagent` for files without shell access and `isolated_subagent` for supplied facts
without tools. Default to serial calls on local, constrained or unknown capacity. Parallelize only
necessary independent work when that saves time. Limit both tools to four concurrent calls combined.
Run each `subagent` alone, even for shell commands and checks. Never nest calls or divide work by
file alone.

Assign each check once per candidate. Require commands, results and evidence paths for that exact
snapshot. Extract relevant diagnostics instead of loading full logs. The host can run bounded
commands directly for status, counts, private snapshots, diffs, checks and final comparisons. Leave
the full review to the verifier. Inspect narrow ranges only for a named decision, discrepancy or
blocker.

Before edits, record the revision, status and scoped index entries. Snapshot the exact baseline in
scope, including staged, unstaged and untracked work. Stop if separation is unsafe. Run required
baseline checks and record failures. Scope and baseline checks authorize no additional edits.

Give the owner one `subagent` call for diagnosis, the regression test and the fix. Omit irrelevant
fields.

```text
Scope: <absolute root, write limits, permitted commands, owner symbols and read anchors>
Baseline: <exact snapshot path, existing edits, evidence of their origin if known, and failures>
Task: <goal, initial state, supported input sequence and next action>
Required behavior: <each result with a reference to the user decision, binding rule or contract>
Suggestions: <optional remedies, tests or implementation preferences>
Preserve: <neighboring behavior and existing work>
Checks: <assigned test paths, names and commands>
Trace relevant calls from the anchors. Read narrow ranges, then follow necessary dependencies.
For bugs, write the narrow regression test first. Confirm it fails for the bug.
Fix the owning logic. Run the same test again and confirm it passes.
Follow project test exceptions. Run assigned checks. Never expand scope or change Git state.
Report changes and results briefly with evidence paths for this snapshot. Never omit blockers.
```

## Verify the candidate

Snapshot the candidate. Diff the entire scope against the original baseline, including new files.
Stop on scope violations. Require full project checks on the final candidate and after each
correction round. Verify which source and test versions the checks used. Confirm each named test
ran. Never repeat checks or probes with sufficient verified evidence on identical inputs.

Choose one path in either mode:

- **Normal:** Use one fresh `subagent` for combined verification against the contract.
- **Exception:** Use two reviewers instead if the user requests blind review or a concrete shared
  premise needs it. Start with a fresh contract `subagent` using the worker pair.

Give the first verifier this assignment. Withhold suggested tests, proposed remedies, implementation
history and prior verdicts. Use the same verdicts for every review.

```text
Task: <goal and evidence for supported inputs>
Required behavior: <each result with a reference to the user decision, binding rule or contract>
Baseline: <revision and paths to the snapshot and check results>
Candidate: <paths to snapshot, complete diff, new files and check evidence>
Derive your own concrete acceptance case and adverse case before you read the diff or check results.
Inspect the entire scoped diff and new files. Trace relevant calls and neighboring behavior.
Compare both versions with expectations at each step.
Include follow-on actions, failure and cancellation where relevant.
Prove each case independently with a narrow probe or a verified exact test run.
Run only missing checks in an isolated scratch copy. Never edit the checkout or change Git state.
Report one verdict with findings, evidence and limits:
PASS: Review complete, no blockers.
BLOCK: Review complete, with named blockers.
INCOMPLETE: Missing required coverage.
```

For the two-reviewer path, apply the same resolution rules to the contract verdict. Wait for PASS or
a cleared, fully covered BLOCK before the blind review. Give a fresh `readonly_subagent` readable
paths to both snapshots, the full diff and new files. Omit the contract, intent and prior
conclusions. Require an independent verdict on the complete change, next actions and repository
rules. Do not also run the combined review.

## Resolve findings

Keep findings open until resolution despite later omissions.

```text
<number>. <location>: <input sequence> gives <actual> instead of <expected>.
Baseline: <existing or introduced>. Basis: <binding rule, credible supported path or unknown>.
Recommendation: <action and reason>.
```

Votes and baseline failures alone establish no basis. For an unknown basis, recommend deferral
without further investigation.

Apply **Resolve uncertainty** to each disputed blocker. Do not ask an adjudicator to supply missing
history or permission. For example, if an earlier session can help establish the origin of an edit:

```text
The export already included dates when I started. Removing them could undo separate work.
I recommend keeping them for now. Can I check the earlier session only to see if it added dates?
```

Refer only disputed technical blockers to a fresh independent adjudicator. First check that the
available evidence can settle the dispute. Give the adjudicator the original finding, both
snapshots, requirements, rules and both sides' arguments and evidence. Withhold your verdict.
Require a binding rule or a credible supported path to uphold a blocker.

Only the adjudicator or the user can dismiss a disputed blocker. An upheld blocker stays open until
a verified correction resolves it. If the evidence is inconclusive, state what is missing and keep
the blocker open. Record each disposition and its basis with the original finding.

Reproduce findings and trace the full input sequence before correction. Correct only requested
issues and introduced regressions. Ask which other numbered bugs to fix, even without known callers.
Ask immediately for blockers and otherwise in the final report. Never extend approval or adapt
callers to unapproved bugs.

Allow one correction round. Consider a second only for proven blockers. Before the second round,
require the independent premise challenge from **Establish scope**. Reuse an earlier challenge if it
covered the same outcome. Snapshot before each round. After each round, require fresh focused
verification of the behavior and interactions that each correction affects. Include contention and
cancellation where relevant. Only material changes invalidate prior approvals. For a material
change, require a full replacement review instead of focused verification. Stop incomplete if you
lack approval or capacity for the replacement. Never repeat a review for a favorable verdict.

If blockers remain at the correction limit, stop incomplete. Name the decision or evidence each
blocker needs. Do not ask for a third round on the same outcome.

## Finish

Stop on user cancellation. Do not retry automatically. Inspect partial state on resumption. After
failures or missing reports, inspect and preserve partial work. Never silently replace a worker.

If unaffected coverage stands, a complete BLOCK can clear with both of these:

- A fresh focused PASS for every correction.
- Independent dismissal of each remaining disputed blocker.

Compare the final state with the reviewed candidate. Stop incomplete for any of these conditions:

- A different candidate, missing coverage or missing required evidence.
- A failed check or an unresolved blocker.
- A failed, canceled, missing or invalidated approval.

Report decisions, open and resolved findings, evidence, limits, check results, environment problems,
actual Git state and next steps. Distinguish requested model and effort per role from verified
effective values. Omit private reasoning.
