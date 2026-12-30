---
name: rex-handoff
description:
  Open an editable Drinky draft in a new tab only when the user explicitly requests a Rex handoff.
metadata:
  drinky-run: hidden
---

# Rex handoff

Usage: `/skill:rex-handoff [focus]` or `Do a Rex handoff.`

Use this skill only when the user selects it or explicitly requests a Rex handoff. A context warning
or a request for a text handoff does not authorize a new tab.

Prepare the next prompt. Do not start the next task. Leave the original conversation open.

## Write the draft

Write in the voice of the user. The next agent can read the working tree but cannot see this
conversation. Use the focus the user gives in the request or after `/skill:rex-handoff`.

Use these points as a checklist, not a template:

1. Lead with the next request. State what the user authorized. Keep questions as questions. A focus
   alone does not authorize edits. If no clear task remains, give only the context and leave the
   next request to the user.
2. Preserve the requirements, decisions and reasons that the next agent cannot recover from files.
   Distinguish user decisions from agent proposals. For an independent assessment, omit earlier
   conclusions unless the user wants the agent to assess them.
3. Include only the state that affects the next step. Name relevant files, edits to preserve, failed
   approaches, check results and open questions as needed. Say what you observed and what the next
   agent must verify again.

Start with ordinary text, not a slash command. Prefer short paragraphs. Add headings only when they
help. Omit the conversation history, obsolete proposals and instructions that Drinky loads at
startup. Exclude secrets and unnecessary private details from the draft and the tab title.

Check that the user can send the draft unchanged without authorizing more work than they requested.

## Open the tab

Give the tab a short title that names the topic, such as `Context Management`. Use the user's focus
or, if the user gave no focus, the main topic of the draft. Keep the title on one line and do not
start it with `-`.

Use the Rex session that contains this pane. Follow the `rex` skill to resolve an unclear target.
Replace both placeholders. Keep the quotes after `<<` so the shell treats the text literally. Choose
a different delimiter if it matches the title or a line of the draft.

```sh
{
  IFS= read -r title || exit 1
  draft=$(cat) || exit 1
  rex window new "$title" -c "$PWD" --json -- drinky --draft "$draft"
} <<'DRINKY_HANDOFF'
<title>
<next prompt>
DRINKY_HANDOFF
```

Use `rex capture -b <id> --trim` with the returned `block_ids[0]` to check the new pane. If the pane
is still empty, check it again after startup. Never send keys or submit the draft.

Report whether you saw the draft or the sign-in page. Leave sign-in to the user. If the launch fails
or remains uncertain, report the problem and give the user the draft to copy. Do not open a second
tab.
