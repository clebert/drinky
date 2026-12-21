# When fixes create more fixes

This record is for an agent investigating why a previous agent needed the user to interrupt a cycle
of fixes. What did the user notice that the agent missed? What evidence was available earlier? Could
the agent have recognized the problem on its own, or could another agent have helped?

- **Preferences:** What does the user consider a good engineering decision?
- **Metacognition:** When does the agent need to question its own approach?

An agent can know the preference and still miss the moment to reconsider a design.

## What happened

### OAuth refresh (`dfb4855d`)

Over three days and several attempts, work on credential refresh repeatedly expanded into account
selection and cleanup of saved models. Reviews found real defects. GPT-6.3 Astra took the recurring
findings as evidence that recovery needed a more comprehensive design.

The user asked one agent to supervise the work and leave implementation to other agents. When the
same responsibilities reappeared, the supervisor stopped before another round of fixes. Did an
unusable credential require Drinky to switch accounts or change saved models? The user accepted a
simpler outcome: stop the operation and ask the user to sign in again.

This case led to [supervision](../.agents/skills/supervise/SKILL.md) and
[engineering judgment](../.agents/SYSTEM.md#engineering-judgment) (`46517a99`).

### Session retention (`4e4ac89c`)

At the start, GPT-6.3 Astra read the advice to question a premise when several reasonable choices
require complex exceptions.

The goal was to preserve the original conversation after `/rewind`. The second review found that a
failed save could lose history or leave a stale resume path. The implementer assumed that `/new` and
`/rewind` still had to succeed. It queued snapshots and kept files locked for automatic recovery.

The third review found four defects in recovery. The implementer recommended a common retry policy.
The user questioned the growing complexity. Only then did the implementer ask whether the command
had to succeed if the save failed. The requirement was to preserve user work. The user agreed that
Drinky could refuse the command, preserve the conversation and draft, and let the user retry. This
decision eliminated the queue even though the final diff grew.

## What the review experiment tests

The implementer knows the goal but can take the design for granted. The blind reviewer sees the
changes but not the goal. In one replay, a fresh GPT-6.3 Astra agent received the goal, constraints
and failures through the second review, without the proposed fixes. It raised the decisive question
one round earlier. The replay shows that the evidence was available, not that an agent will reliably
use it.

The [implementation skill](../.agents/skills/implement/SKILL.md) makes the edits directly. The
[supervision skill](../.agents/skills/supervise/SKILL.md) delegates them. Both use the same
[verification rules](../.agents/skills/implement/verification.md). The
[review skill](../.agents/skills/review/SKILL.md) gets a blind review.

All three workflows apply the same repair rule. If the change is worth merging without the repair,
the agent reports the finding instead in three cases. The repair needs a new mechanism, requires a
substantial rewrite comparable to the original change, or is otherwise disproportionate. The agent
withdraws a repair that causes a new bug.

The rule replaces an independent strategy assessment before each further correction. That assessment
ran six times during trials of `--draft` and `--account`. It never recommended an end to the
repairs.

## Open questions for future cases

Does the rule stop a repair that the user considers unnecessary? Does it withdraw a repair that the
user wants to keep? Judge by timing and value, not diff size or review count.

New cases belong here when they clarify earlier evidence, useful help, or a revised conclusion.
