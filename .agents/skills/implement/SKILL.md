---
name: implement
description: Run the full supervision workflow without waiting for user input.
disable-model-invocation: true
---

# Implement

Usage: `/skill:implement <task>`

Read `../supervise/SKILL.md` in full. Resolve the path relative to this skill file, not the project
directory. Stop incomplete if you cannot read it. Follow the entire workflow in unattended mode in
this session. Never invoke either skill recursively.

Keep the same team selection and verification rules. Use the session pair unless the task explicitly
selects workers. Decide only reversible details within scope. Stop incomplete on ambiguity, missing
authority or an unavailable team. Report what the task needs. This skill grants no Git authority.
