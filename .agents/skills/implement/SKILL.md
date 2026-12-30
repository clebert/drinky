---
name: implement
description:
  Implement the task in this session. Let a fresh reviewer verify the behavior. Commit the verified
  changes locally.
disable-model-invocation: true
---

# Implement

Usage: `/skill:implement <task>`

When the user invokes `/skill:implement`, they request one local commit unless they say otherwise.

Use the model and effort the user named or accepted for each role in this conversation. If a role is
open, ask once with the session values from `env | grep DRINKY_`:

> **Reviewer:** `<account/model>` at `<effort>`
>
> Answer `yes`, or name another model.

Take an open value from the session. Resolve short names with `drinky models`. Prefer the newest
version and the account of the session. Ask if the account is unclear. Never substitute another
model. State the choice in one line and start. Ask nothing else before the report.

Pass the role's chosen `model` and `effort` to every agent call, including repairs, withdrawals and
rechecks.

Read and follow [Verification](verification.md). Before any bug fix, also read and follow
[Bug fixes](../bug-fixes/SKILL.md). Resolve both paths relative to this skill file. If a required
file is unavailable, stop and report incomplete work. Make all edits yourself in this session.

## Local commit

Make the requested commit only after all required checks pass and verification confirms completion.
If the task made no changes, skip the commit.

Read `git log` and match the message style. Recheck the revision, index and working tree. Preserve
all pre-existing and concurrent edits and their staging state. If you cannot isolate the task
safely, do not stage or commit. Before you commit, confirm that the proposed diff contains exactly
the verified changes from this task.

Verify the commit's parent and diff. Check the remaining Git state. Report the hash and title or
explain why you made no commit. Report incomplete work if you cannot safely make or verify the
requested commit.
