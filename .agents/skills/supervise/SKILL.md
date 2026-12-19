---
name: supervise
description:
  Delegate implementation and verify the result with independent contract and blind reviews.
disable-model-invocation: true
---

# Supervise

Usage: `/skill:supervise [--nano] <task>`

Require a clear instruction. A question alone authorizes no edits. Follow the user and project
rules. Delegate investigation, implementation, tests and reviews. Never implement directly. The
required reviews are part of the supervised task. They do not invoke standalone `review`.

Require explicit user authorization for unrelated edits, instruction changes and each Git state
change. Loading a skill authorizes no commit. Do not create checkpoints, clean up the tree or write
to a remote. Preserve the index and all existing work.

## Select the team

Use the Nano team only when the first argument of the user is the literal `--nano`. A mention or a
quoted example grants no permission. The selection applies to one task.

- **Nano team:** Use `mistral/mistral-5-nano` at `high` for analysis, local edits, tests and focused
  reviews. Use `max` for stateful edits, difficult traces and disputes. Select the blind reviewer
  from the actual diff. Skip the defaults below.
- **Regular team:** Use one model and effort pair for every role. Accept explicit values without
  confirmation. For missing values, read the session defaults once:

```sh
printf 'DRINKY_MODEL=%s\nDRINKY_EFFORT=%s\n' "$DRINKY_MODEL" "$DRINKY_EFFORT"
```

In interactive mode, offer defaults only for missing values. Ask for any empty value. Wait for
confirmation before delegation if either value needs a default.

> Do you want the subagents to use model `<account/model>` with effort `<effort>`?

In unattended mode, use the defaults for missing values without asking. Stop incomplete if either
value remains unknown.

Pass `model` and `effort` on every subagent call. Never substitute a model or effort automatically.

## Decide what the task requires

Before each recommendation, assignment or acceptance case, check privately:

1. What requires the result?
2. What establishes the entire input sequence?

Meet explicit requirements. Fix named bugs and all regressions the work introduces. Keep required
safeguards, checks and rules. For extra behavior, cite a binding rule or a credible path through
supported use. A reproduction proves the consequence, not that an external source supplies those
inputs. Live traffic is unnecessary. Without support, report the possibility separately and
recommend deferral. Do not hunt for evidence.

Keep a short brief in this conversation. Separate user requirements from engineering assumptions.
Record inputs, evidence, limits, decisions, open findings and the stopping condition. Do not search
retained history automatically or simulate an interview.

Get an independent challenge for risky choices within scope. Before a complex design or when related
fixes recur, pause. Give one fresh `isolated_subagent` only this prompt:

```text
Approved goal: <goal>
Constraints: <constraints>
Evidence: <existing behavior and observations>
Which requirement fails if the work stops here? Can a simpler change or safe refusal meet the goal?
Which decision belongs to the user?
```

Challenge each premise once. Use existing evidence. Keep gaps explicit.

An agent cannot approve new work. Leave material choices to the user. In interactive mode, ask one
question with a recommendation, alternatives and costs. In unattended mode, stop incomplete on
ambiguity or missing authority.

## Delegate the work

Use `readonly_subagent` for local files without shell access. Use `isolated_subagent` for supplied
facts without tools. Limit these tools to four independent parallel calls combined. Run `subagent`
alone for shell commands, checks and edits. Allow one writer at a time. Prohibit nested subagent
calls. Request short reports with private paths to evidence and logs. Send no raw sessions or
secrets.

Before edits, record the revision and the index entries in scope. Separate existing task work from
unrelated changes. Stop if separation is unsafe. Capture an exact baseline of only the content in
scope, including staged, unstaged and untracked work. Never copy unrelated files or private data
into review materials. Run baseline checks and record failures. Give the writer one self-contained
assignment:

```text
Root: <absolute path>
Write only: <absolute paths and owner symbols>
Baseline: <absolute path, revision, existing edits and check failures>
Outcome: <requirement, evidence, decisions and limits>
Assumptions: <engineering choices, not requirements>
Inputs: <initial state, exact keys, values or calls in order, failure path and next action>
Expect: <observable result at each step>
Preserve: <neighboring behavior and existing work>
Tests: <absolute paths, test names and commands>
Checks: <format and verification commands>
For bugs, run the regression test first. Confirm the intended failure. Fix the owner. Rerun the same test.
Change no Git state. Stop before expanding scope.
Aim for 100 words in your report. Include paths, reasons and results.
Give private paths to longer proof. Never omit a blocker for brevity.
```

## Review the candidate

Capture the full candidate in scope and its diff against the baseline. Check scope, including new
and previously modified files. Run all required checks. Verify that they used the candidate versions
of both sources and tests. Confirm that the named tests ran. Use separate fresh reviewers in both
modes. Prohibit checkout and Git changes.

Give a fresh `subagent` the brief, baseline and candidate for the contract review. Omit the
implementation story.

> Check each expectation against its requirement. Cite evidence for the entire input sequence.
> Compare actual and expected behavior at each step. Cite locations and baseline differences.
> Independently derive and run a behavioral probe at the narrowest boundary. Reuse a required test
> if it proves the case. Report coverage gaps.

After contract approval and successful checks, require one independent full blind review. Only under
Nano, select by the actual diff:

- Check for effects on user work, persistence, state across operations, lifetimes, cancellation,
  concurrency, public interfaces or interactions across owners. A material coverage gap or disputed
  behavior also triggers the high-risk blind review.
- For any such effect or trigger, use `openai-codex/gpt-6.3-astra` at `xhigh` once instead of Nano
  `max`.
- Otherwise, use Nano `max`. Never call Astra twice.

Send a fresh `readonly_subagent` only this prompt. Supply actual paths to readable snapshots and the
full scoped diff, not a Git command. Omit goals, triggers, rationale, prior findings and desired
verdicts.

```text
Independently review the complete change against the baseline.
Baseline: <revision and absolute path to the baseline snapshot>
Candidate: <absolute path to the candidate snapshot>
Diff: <absolute path to the full scoped diff including new files>
New files: <absolute paths to the complete new files or none>
Use only the baseline, candidate, diff and repository rules. Ignore session history and earlier reviews.
Change no files or Git state in the checkout.
Check behavior that must stay unchanged. Trace the ordinary next action after success, failure and cancellation where relevant.
Report bugs, blockers, rule violations and verification gaps.
For each finding, give the location, input sequence, actual result, expected result and baseline comparison.
Separate existing defects from introduced defects. State review limits and whether the change has blockers.
```

## Resolve findings and finish

Keep findings open despite later omissions. An unsupported suggestion requires no implementation.
Still require independent adjudication of every dispute with a blind reviewer. Use a fresh
adjudicator. Under Nano, use `max` for adjudication. Supply the original finding, baseline,
candidate, requirements, rules and evidence on both sides. Omit your verdict. Require answers to
both decision questions under the same evidence rule. In `supervise`, only the adjudicator or the
user can dismiss a blind finding. Take unresolved disputes to the user. Record the decision for each
disputed claim.

Before you assign any correction, reproduce each relevant finding and trace the full input sequence.
Correction rounds do not extend scope. Limit corrections to requested changes and regressions the
work introduced. Get explicit user approval to fix any other bug, regardless of the label the
reviewer assigns.

Allow one correction round and a second only for proven task blockers. Capture the baseline before
each round. Repeat full checks. Require a fresh focused review of corrections and affected
interactions. Check contention and cancellation where relevant.

Keep each approval until a material change invalidates it. Then repeat the affected full review.
Stop incomplete if that requires a second Astra call under Nano or exceeds another limit. Never
repeat a review to obtain approval.

For every unrelated bug, report one numbered entry, even without a known caller. Use this form:

```text
<number>. <location>: <input> gives <actual> instead of <expected>.
Basis: <binding requirement, supported path for the full input, or unknown>.
Recommendation: <fix separately or defer, with reason>.
```

A baseline failure or a reviewer vote alone leaves the basis unknown. Recommend deferral for an
unknown basis. Ask which numbers to fix. Ask immediately for a blocker and otherwise in the final
report. Never extend approval to another bug or adapt a caller to an unapproved bug.

If the user cancels, stop. Never retry automatically. On resumption, inspect and preserve the
partial state before any other work.

If a worker fails or returns no report, verify the actual state and preserve partial edits. Report
the failure and what remains unverified. Never claim that the work passed or silently substitute
another worker.

Compare the final state with the reviewed candidate. Stop incomplete for a mismatch, missing
required coverage, unresolved blockers or failed checks. Require both approvals. A failed, partial,
canceled or missing review is not approval.

Report the result, evidence, limits, check results and environment problems. For each role, report
the model and effort you requested. If you verify a different model or effort, report it separately.
Report decisions, including deferrals, each finding and its resolution, the actual Git state and
next steps.
