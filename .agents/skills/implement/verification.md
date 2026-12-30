# Verification

The session agent decides what to repair. In `implement`, it also makes all edits. In `supervise`,
the implementer makes them. Repair only requested defects and regressions introduced by this work.
Report other defects without changing them.

After the start, work without input. Never treat silence as approval. Leave work that needs a
decision untouched.

Never share secrets or raw sessions. Access retained sessions only with explicit user permission.
Include these limits in every assignment.

Read each plan the user names. Resolve relative plan paths from the project root. A plan records
decisions but grants no permission.

## Before edits

Change instructions only on explicit request. Verification grants no authority to change Git state,
create checkpoints or clean the working tree.

Record the revision, status and scoped index entries. Preserve the exact baseline, including staged,
unstaged and untracked work. A revision suffices for clean files. Run required baseline checks and
record failures. Stop the affected work if you cannot separate it from other edits.

## Verify the candidate

Capture the exact candidate, including new files. Compare the entire scope with the baseline. Stop
on unauthorized changes to files or the index. Inspect the production diff before independent
verification. Run or assign each required check once per candidate. Confirm the source and test
versions, commands, results and execution of named tests. Reuse valid evidence on identical inputs.

Every behavioral change needs fresh independent verification. Judge the effect, not the file type.
For changes without behavioral effects, you can omit independent verification. State why. Never omit
requested verification or required checks.

For each independent verification, start one fresh `subagent` as the reviewer with this contract.
Withhold implementation reasoning, suggested tests, remedies and prior assessments. Cover the entire
change on the first pass. For a recheck, narrow only the scope.

```text
Goal: <original outcome and supported inputs>
Requirements: <explicit decisions and binding constraints with sources>
Scope: <entire change or affected outcomes and direct interactions>
Evidence: <paths to the baseline, candidate, complete scoped diff, new files and check results>
Derive an acceptance case and an adverse case within scope before reading the diff or results.
Inspect the complete scoped change. Compare both versions against the requirements.
Trace relevant follow-on actions, failure, cancellation and contention within scope.
Prove each case with verified test evidence or a narrow independent probe.
Run only missing checks in a private scratch copy. Never edit the checkout or change Git state.
Report coverage, gaps, commands and evidence paths separately from findings.
Give each finding's location, input, actual and expected results and impact. Do not propose repairs.
```

## Decide and repair

Validate each finding against the baseline, the requirements and a supported input sequence. Resolve
conflicts with evidence, not votes. Keep each finding open across rechecks until evidence resolves
it or you report it. Never dismiss an unresolved material risk. Record each decision and its basis.

If the change is worth merging without the repair, report the finding instead when the repair:

- needs a new mechanism,
- requires a substantial rewrite comparable to the original change, or
- is otherwise disproportionate.

If a repair causes a new bug, withdraw the repair. Never repair that repair. Try a different repair
only if the change is not worth merging without one. Stop after three rounds of repairs. The
requested change itself is not a repair.

Batch compatible repairs in one round. Snapshot before each repair or withdrawal. Withdraw only
edits that you can attribute to this task. Run full project checks after each round and on the final
candidate.

If only tests change, check them directly. Changes to behavior require independent verification.
Limit the recheck to a finite list of affected outcomes and direct interactions. Repeat full
verification only if the change invalidates it. Never repeat a review to obtain a favorable verdict.

## Finish

Stop on cancellation. Never retry automatically. Preserve partial work after failure or a missing
report. Inspect it before resuming.

Compare the final state with the verified candidate. Report incomplete work for any mismatch or any
of these conditions:

- Verification failed, was canceled or was cut off.
- A required check failed or did not run.
- Required coverage or evidence is missing.
- A blocker remains unresolved, even at the repair limit.

A deferred nonblocking finding alone does not prevent completion. In `implement`, follow the
[local commit rules](SKILL.md#local-commit) before the report.

Report results, open findings, decisions, remaining risks, evidence, Git state and recommended next
steps. Name the model and effort of each role.
