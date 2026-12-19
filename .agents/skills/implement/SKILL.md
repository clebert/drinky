---
name: implement
description: Run the full supervision workflow without waiting for user input.
disable-model-invocation: true
---

# Implement

Usage: `/skill:implement [--nano] <task>`

Read `../supervise/SKILL.md` in full. Resolve the path relative to this loaded skill file, not the
project directory. Follow its entire workflow in unattended mode in this session. Do not invoke
either skill recursively.

Use the team selection rules in `supervise`. If that file is unavailable, stop and report the
missing workflow.

Delegate the work. Require both independent reviews. Decide only reversible details within the
specification. Stop incomplete on ambiguity, missing authority or an unavailable team. Report the
decision or evidence that the work needs. This skill grants no Git authority.
