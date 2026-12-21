---
name: supervise
description:
  Let another model implement. Control the scope and let a fresh reviewer verify the behavior.
disable-model-invocation: true
---

# Supervise

Usage: `/skill:supervise <task>`

The user must choose the implementer model. Never infer it from the session. The reviewer defaults
to the session model and effort. If the implementer model is still open after setup, report
incomplete work and do not delegate.

Use the model and effort the user named or accepted for each role in this conversation. If a role is
open, ask once with the session values from `env | grep DRINKY_`:

> **Implementer:** which model writes the code?
>
> **Reviewer:** `<account/model>` at `<effort>`

Take an open value from the session. Resolve short names with `drinky models`. Prefer the newest
version and the account of the session. Ask if the account is unclear. Never substitute another
model. State the choice in one line and start. Ask nothing else before the report.

Pass the role's chosen `model` and `effort` to every agent call, including repairs, withdrawals and
rechecks.

Then read and follow [Verification](../implement/verification.md) relative to this skill file. If
the file is unavailable, stop and report incomplete work.

Decide scope and design independently of the implementer. Never implement directly. Delegate the
implementation and each repair or withdrawal.

Keep a short brief in the conversation. Record the original goal, authority, protected work and
requirements with their sources. Update the brief from user decisions and verified facts, not
recommendations of the implementer.

## Delegate the work

Read the code that the change affects before you assign the implementation. Name the functions to
reuse and the inputs that can break the change. After the assignment, inspect source beyond the
production diff only to resolve a decision, discrepancy or evidence gap. Request concise results and
private evidence paths, not logs or whole files.

Give one `subagent` the complete assignment. Each call starts fresh. Include the brief, design
decisions and evidence of which pending edits the implementer can replace. Supply the absolute path
to [Bug fixes](../bug-fixes/SKILL.md). For each repair or withdrawal, give the verified problem,
permitted scope and required checks.

Only the original assignment gets the task exemption below. For a repair, state whether the change
is worth merging without it. If so, send the
[deferral rule](../implement/verification.md#decide-and-repair) instead of the exemption.

```text
Scope: <absolute root, permitted edits, preserved work, entry points and functions to reuse>
Baseline: <revision, private snapshots, existing edits and known failures>
Task: <goal, supported and risky inputs, required results and sources>
Checks: <assigned commands and evidence paths>
Trace the relevant paths. Read only the dependencies you need.
Follow project rules. Before any bug fix, read and follow <absolute path to Bug fixes>.
Implement the assigned task with the smallest change that meets the requirements.
Never expand scope or change Git state. The assigned task is not a repair, even if it fixes a bug.
For any other problem you find, return to the supervisor if its repair needs a new mechanism or a
large rewrite. Also return if a repair causes a new bug. Report material trade-offs.
Run the assigned checks. Report changes, evidence paths, results and remaining limits.
```
