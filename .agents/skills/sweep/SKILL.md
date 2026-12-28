---
name: sweep
description:
  Simplify handwritten code and fix reproducible defects in one pass. Verify and commit each
  accepted change separately.
disable-model-invocation: true
---

# Sweep

Usage: `/skill:sweep <authorization and scope>`

To continue a standalone pass after `next`, start a fresh Drinky session in the same worktree. Enter
`/skill:sweep continue` there.

Example launch prompt:

```text
/skill:sweep Run one pass here. Apply eligible cleanups and fix qualifying bugs.
Commit each accepted change locally.
```

Run one batch as the supervisor, with or without a master. Require explicit user authority for each
class of changes and one local commit per accepted improvement. Never take permission from an
example, a plan or a worker. Do not start a campaign from an investigation request.

## Locate the campaign

Use the prepared Git worktree root for project commands. Locate this skill from `Skill location` or
the absolute file in the launch prompt. Resolve `workers.md` beside this file.

- For a managed ticket, use `drinky-campaign/brief.md` under `git rev-parse --absolute-git-dir`.
  Verify the supervisor path. Read and follow the pinned campaign protocol. Never start a second
  campaign.
- For standalone use, resolve the `master` skill by name using the discovery and precedence rules in
  `describe_drinky`. Read and follow `campaign.md` beside its `SKILL.md`. Stop if the protocol is
  unavailable. Do not launch the master. No Rex session is necessary. For a new pass, initialize the
  campaign and issue the first ticket.
- For `continue`, require a fresh session and no active master or supervisor. Verify the standalone
  checkpoint before issuing the next ticket.

## Mission

Reduce what a developer must understand, maintain or keep in sync. Prefer less code, never fewer
characters at the expense of clarity. Keep good code. Do not set targets for time, quota, findings,
commits or lines removed. Prefer removal of a problem to a new mechanism that manages it. Leave
product decisions for the user.

Read [the worker instructions](workers.md). Apply the same eligibility rules before delegation and
acceptance. Delegate all source edits, including withdrawals. Never call another workflow that
requires a user decision during the batch.

## Prepare the pass

At the first start, read `git log` for commit style. Identify the project's required checks from its
instructions, documentation and CI. Use its own toolchain and working directories. If no suite is
specified, inspect the build files, manifests and tests. Choose reproducible local checks for the
affected behavior. Never substitute optional checks for mandatory ones.

Record the commands and directories in the campaign directory for all batches. Run the project
checks on the clean baseline. Keep the exit status, revision and complete output privately. Allow
enough time for a cold build. Stop on a broken baseline or an unavailable mandatory check. Reuse
valid evidence only for identical inputs. If a candidate needs a focused probe, also run it against
the baseline. Defer changes that lack meaningful verification.

Build one coverage list from `git ls-files -z`. Group paths by responsibility, not file count.
Include every handwritten source and test in scope, build and maintenance code, generators and
website code. Split large files by responsibility. Include interactions across modules. Exclude
generated data, vendored code and external test corpora. Record exclusions explicitly. Protect agent
instructions, skill directories, configuration policies, CI, acceptance checks and their enforcement
in build files from edits. Separate permission to investigate from permission to change.

Keep `coverage` in the campaign directory. Record each scope's ID, paths, sections, entry points and
status. Compare the union of assigned and excluded paths mechanically against the tracked inventory.
Resolve omissions before discovery. Keep ranked proposals, their status and evidence paths in
`candidates`. Load only the current batch in later sessions. Account for files moved, removed or
added during the pass. Do not schedule repeated sweeps of completed areas.

## Run one bounded batch

1. Continue an open batch before selecting new scopes. For a new batch, take the next one to four
   independent scopes. Use one parallel batch of fresh `readonly_subagent` scouts. Never run a
   writer during discovery.
2. Record completed coverage, including searches that found nothing. Save **zero to three** ranked
   candidates per scout. Merge duplicates, preserve rejected decisions and assign stable IDs. Report
   other confirmed defects without expanding the queue.
3. Process these candidates sequentially. Start no second discovery batch in this session.
   Revalidate each proposal against the current commit. Skip obsolete findings and reject
   speculative ones.
4. Check for `stop` or a context warning before new work. Finish the current candidate safely before
   yielding. Preserve unprocessed candidates and incomplete scopes for the next supervisor.

Give each agent this brief. Substitute absolute paths and the applicable constraints. Require it to
read the worker file first.

```text
Read <workers.md> and perform only the <role> assignment <ID>.
Worktree: <root, branch, base commit>
Scope: <responsibility, entry points, permitted paths, protected work>
Goal: <outcome, supported inputs, authority, constraints and sources>
Evidence: <relevant inputs, checks, private output path for writable agents>
Budget: <remaining implementation or correction attempts>
```

Default every role to the session model and effort. The launch prompt can override either by role or
task class. For example, the user can choose a different reviewer for bug fixes or a lighter scout
for simple searches. Pass the chosen `model` and `effort` explicitly on every call, including
corrections and withdrawals.

Use a fallback only on the exact trigger in the brief. Check for partial effects before
reassignment. Record the switch and route outstanding and future assignments as authorized. Never
infer exhausted credits from silence or a generic failure.

Keep reports short. Use paths to private evidence instead of logs, full files or diffs in the
supervisor context. Read the minimum needed to settle a concrete discrepancy. If uncertainty
remains, leave the original code.

## Decide one candidate

1. **Implement.** Verify a clean baseline. Record the commit, permitted paths, expected benefit and
   constraints before edits. Give one fresh `subagent` the implementer role. Allow one simpler
   alternative before submission, never a workaround chain.
2. **Capture.** Compare `git status --porcelain=v1 -uall` against the permitted paths and protected
   list. Stop on unidentified edits, unexpected index changes or a branch mismatch. Save
   `git diff --binary --full-index --no-ext-diff --no-textconv HEAD` privately. Also capture new
   files, bytes and modes. Run or assign the recorded project checks and candidate-specific checks
   on this version. Record the commands, exit status, available test counts and evidence paths.
3. **Verify.** Give a fresh `subagent` the reviewer role. Supply the original outcome, constraints,
   full comparison and check evidence. Withhold the implementer's reasoning, proposed tests, verdict
   and earlier assessments. Never seek votes or a more favorable reviewer.
4. **Decide.** Require concrete benefit, full coverage, independent verification and passing checks.
   Prefer no change on doubt. For a verified defect introduced by the candidate, permit **one**
   obvious local correction without redesign. Delegate it to a fresh implementer. Repeat capture and
   checks. Obtain one fresh independent recheck of the correction and interactions. Never repair a
   repair. Keep both attempt limits across interruptions.
5. **Reject.** Delegate withdrawal of only the verified candidate edits. Preserve the evidence and
   verify the exact baseline again. Never reset, clean, stash or restore unrelated work. Do not
   revisit a rejected candidate.
6. **Accept.** Recheck the branch, base, path list and byte equality with the reviewed snapshot.
   Stage only those exact changes for the requested commit. Compare staged paths, contents and modes
   with the reviewed version. Stop on any discrepancy, including unexpected unstaged or new files.
   Record `git write-tree` in the checkpoint before committing. Make one local commit in the project
   style. Verify its parent, tree ID and clean status before recording acceptance.

A failed worker, missing verdict, interrupted check or infrastructure failure is not a rejection or
an empty investigation. Preserve partial work and mark the assignment incomplete. Follow the
campaign recovery rules. Stop on ambiguous ownership or a missing safeguard.

## Finish

Update the report before the terminal checkpoint. Use `next` only at a clean boundary with remaining
scopes or candidates. For a standalone `next`, give both continuation steps from the usage
instructions. On the last batch, reconcile completed coverage with the inventory and current files.
Check every section of split files and every pending candidate. Verify that passing checks cover the
final tree. Never claim completion with missing coverage or checks.

List accepted commits and benefits, rejections, deferred defects, open decisions, failures,
unchecked scopes and final Git state. For each confirmed bug, give its location, input, actual
result, expected result and impact. Recommend a fix or deferral. Report production and test line
changes separately as observations. Leave integration and cleanup to the user.
