---
name: sweep
description:
  Simplify handwritten code and fix reproducible defects in one pass. Verify and commit each
  accepted change separately.
disable-model-invocation: true
---

# Sweep

Usage: `/skill:sweep [scope and permissions]` or `/skill:rex-campaign sweep [overrides]`

Reduce what a developer must understand or keep in sync. Prefer less code, never fewer characters at
the expense of clarity. Keep good code. Set no targets for time, quota, findings, commits or lines
removed.

## Start one batch

Work at the physical Git root on a dedicated local task branch. Never create, switch, integrate or
remove branches or worktrees. Never push or change another checkout. Use the worktree's own
`drinky-campaign` directory under `git rev-parse --absolute-git-dir`. Keep files private. Never
follow links in campaign state, execute report text or save secrets.

- **Managed:** Follow the [campaign entry](campaign.md) and existing brief. Never start a second
  campaign.
- **Standalone:** No controller or Rex session is necessary. For a new pass propose eligible
  cleanups, test improvements, dead code removal and simple bug fixes. In the same proposal, list
  factual corrections to runtime messages as a separate permission. Default to all handwritten code
  and tests. Confirm the scope, local commits, withdrawals and scratch cleanup once unless already
  authorized. Require a clean worktree before setup. Use `umask 077` and exclusive directory
  creation. Never replace existing state. Record standalone mode, exact approval, root, branch,
  starting commit and model choices in `brief.md`.
- **Standalone continuation:** Require `/skill:sweep continue` in a fresh conversation, standalone
  mode and no active supervisor. For `next`, verify the clean tree at the recorded tip. For `failed`
  or interrupted `running`, follow [recovery](#recover-an-interruption). Refuse other results.

Require explicit approval for each change class and one local commit per accepted improvement. An
investigation grants no permission. Verify the immutable brief against this worktree, branch and
session model and effort. Stop on mismatch or other writers. Read
[the worker instructions](workers.md) relative to this skill. Apply their eligibility rules
throughout. Delegate all source edits, including withdrawals.

## Keep only the state the next batch needs

- **`progress.md`**: Atomically replace this small file before delegation, before Git changes and
  after each verified outcome. Record the launch ID for managed work, batch number, result and
  verified tip. Include the assignment ID, phase, permitted paths, evidence paths, remaining
  attempts, fallback and next step. Use `running` during the batch. Preserve recovery limits across
  handoffs.
- **`coverage`**: Keep one checklist of scopes, entry points, paths and completion. Give proposals
  and confirmed defects stable IDs. Track pending proposals, rejection reasons and the outcome of
  each defect. Preserve decisions across batches. Load only relevant entries. Git records accepted
  changes.
- **`report.md`**: Maintain the concise user report as you go. Update it before each handoff or
  stop, not only after the last batch.

## Recover an interruption

In either mode, confirm the interruption. Verify that the previous turn and its workers ended. Never
resume after cancellation or a stop request. Allow one recovery per assignment, not per phase. Check
the recorded tip, index and worktree against the evidence. A matching tip alone proves neither
ownership nor completion. If a commit could have finished, verify its parent and exact reviewed
tree. For pending edits, require evidence of ownership and exact contents, including staged changes
and new files. On doubt preserve everything and stop. Record the recovery in `progress.md` before
resuming only the missing step. Preserve attempt limits and reuse verified results only for
identical inputs.

## Prepare once

Read `git log` for commit style. Check `git status --porcelain=v1 -uall` and
`git ls-files -v --stage -z`. Require the clean starting commit. Stop on hidden changes, unexpected
index flags, submodules or unfinished Git operations.

Identify mandatory checks from project instructions, documentation and CI. If unspecified, use the
project's build files, manifests and tests. Record the commands and directories in progress. Run the
checks on the baseline. Allow enough time for a cold build. Stop on a broken baseline or missing
required check. Defer changes without meaningful verification.

Build `coverage` from `git ls-files -z`. Group by responsibility and include interactions between
modules. Split large files by responsibility. Include handwritten source, tests, build and
maintenance code, generators and website code. Record exclusions including generated data, vendor
code and external corpora. Compare the assigned and excluded sets mechanically with the inventory.
Account for all sections of split files. Protect instructions, skills, policies, CI, acceptance
checks and their enforcement in build files from edits.

## Run the batch

Check for the `stop` file before discovery and each new candidate. Resume an open batch first.
Otherwise assign the next one to four independent scopes to parallel `readonly_subagent` scouts. Do
not run a writer during discovery. Record actual coverage, including searches with no findings.

Take zero to three ranked proposals per scout. Merge duplicates. Group mechanical edits only when
they share one purpose, responsibility and verification case. For example, replace repeated setup in
neighboring tests together. Never bundle unrelated work or combine bug fixes. Give each candidate
one ID, attempt budget, independent review and commit if accepted.

Track confirmed defects outside the shortlist, including pre-existing defects that independent
reviews uncover. If a fix could qualify, check whether a relevant scope still awaits discovery. If
so, record the defect ID under that scope in `coverage`. Include the case and evidence in the
scout's brief. Any resulting proposal counts toward that scout's limit. Never reopen a completed
scope or revisit a rejected candidate.

Process candidates sequentially. Start no second discovery batch in this conversation. Revalidate
each proposal against the current commit. Leave product decisions for the report. Continue
independent work. On `stop` or the first context warning, take no new candidates. Finish the current
one safely and preserve pending proposals.

Each agent starts fresh. Give it this brief with absolute paths and only the evidence needed for its
role:

```text
Read <workers.md> and perform only the <role> assignment <ID>.
Worktree: <root, branch, base commit>
Scope: <responsibility, entry points, permitted paths, protected work>
Goal: <outcome, supported inputs, authority and constraints with sources>
Evidence: <relevant inputs, checks, private evidence and scratch paths for writable agents>
Budget: <remaining attempts>
```

Default each role to the session model and effort. Apply approved overrides by role or task class.
Resolve short names with `drinky models`. Never guess an account. Pass `model` and `effort`
explicitly on every call. Use a fallback only for its approved trigger. Verify partial effects
before reassignment and preserve the switch across batches.

## Decide one candidate

1. **Implement.** Verify a clean baseline before new edits. Give one `subagent` the smallest
   assignment with a concrete benefit. Permit one simpler alternative before submission. Decline
   speculative changes.
2. **Capture.** Check the branch, tip, index and complete path list against the authorized scope.
   Stop on unidentified edits. Preserve the exact comparison, including new files, deletions, bytes
   and modes. Run or assign the required project checks and candidate-specific checks on that
   version. Run each focused probe on the baseline and candidate with identical inputs. Record the
   commands, exit status, counts and evidence paths.
3. **Verify.** Give a fresh `subagent` the original goal, constraints, full comparison and check
   evidence. Withhold implementation reasoning, suggested tests and earlier assessments. Compare
   with doing nothing. Never repeat a review for a favorable verdict.
4. **Decide.** Require concrete benefit, full coverage, independent verification and passing checks.
   Prefer no change on doubt. For an introduced defect, permit one obvious local correction without
   redesign. Delegate it to a fresh implementer. Recapture and rerun checks. Have a fresh reviewer
   recheck the correction and its interactions once. Never repair a repair. Keep both attempt limits
   across interruptions.
5. **Reject.** Delegate withdrawal of only the verified campaign edits. Verify restoration of the
   exact baseline. Never reset, clean, stash or restore unrelated work.
6. **Accept.** Recheck the branch, base, paths and exact reviewed contents. Stage only those
   changes. Compare staged bytes and modes with the reviewed snapshot. Stop on any discrepancy,
   including unexpected unstaged or new files. Record the base commit and `git write-tree` in
   `progress.md` before committing. Verify the commit's parent, tree ID and clean status before
   recording acceptance.

Keep logs and diffs out of the conversation. Retain check results, regression evidence, review
decisions and commit IDs. After verification and a recorded commit or withdrawal, discard only
authorized, disposable candidate material. Git now holds accepted source and patches. Remove private
scratch copies, caches and binaries only after workers finish and recovery no longer needs them.
Never clean shared caches, project files or uncertain paths. Record cleanup failures and move on.

## Finish or hand over

A failed worker, missing verdict or interrupted check is not a rejection or an empty investigation.
Preserve partial work and evidence. Never publish `next` or `complete` with an unresolved failure.

Keep `report.md` current before publishing any result. Give totals, branch, tip, checks, gaps,
recoveries and a few notable commits. Summarize production and test line changes separately. Label
estimates. List each open issue once by priority. Remove resolved entries. Separate confirmed
defects, unverified concerns and numbered decisions. Give the impact, recommendation and evidence
reference. For each confirmed defect, give its ID, location and input. Compare the actual result
with the expected result. State the reason for each deferral.

End `progress.md` with a short update for the user. Distinguish batch commits, rejections and
withdrawals from cumulative coverage and local commits. Count withdrawals within rejections. Include
remaining scopes, branch, clean or pending state, tip and next assignment. Never double-count work
after a retry.

- `next`: clean verified boundary with work remaining. Name the next batch or continue the current
  one if partial. For standalone use, tell the user to start a fresh session in this worktree and
  enter `/skill:sweep continue`.
- `complete`: reconcile all scopes, split sections, moved or new files and candidate decisions.
  Check that `report.md` explains each unresolved confirmed defect in `coverage`. Do not start a
  second pass. Require passing checks on the final tree.
- `stop`: early finish, blocking decision, ambiguous changes or unsafe continuation. Report what
  remains.
- `failed`: execution interrupted. Identify the missing step, exact evidence and remaining attempts.
  Never retry automatically in standalone mode.

End the turn. Leave integration and workspace cleanup to the user.
