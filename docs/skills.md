# Skill visibility

Use `/skill` to pick a skill or `/skill:name` to load it by name. `/sources` lists all the skills
that Drinky found.

To hide a skill from the picker, set `user-invocable: false` in the front matter of `SKILL.md`. The
default is `true`.

```yaml
---
name: zig-style
description: Load before you write or review Zig code.
user-invocable: false
---
```

In this example, the agent can still discover `zig-style`. You can still type `/skill:zig-style` and
give it a task. The `required_skills` rules still apply.

Two other settings control the skill list in the system prompt. Neither setting changes the picker.

- `disable-model-invocation: true` hides the skill from the list in sessions and runs.
- `drinky-run: hidden` under `metadata` hides the skill from the list only in runs. Put the entry on
  an indented line below `metadata:`.

Drinky reads changes to the front matter at the next start or when you clear the conversation with
`/new`.
