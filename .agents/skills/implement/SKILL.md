---
name: implement
description: Implement the task in this session. Let a fresh reviewer verify the behavior.
disable-model-invocation: true
---

# Implement

Usage: `/skill:implement <task>`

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
