---
name: alternatives
description:
  Use this skill when the user asks to explore design alternatives. Compare three independent
  designs with the original proposal. Offer this skill when uncertainty or competing approaches can
  change an important decision. Wait for consent. Do not implement a design.
metadata:
  drinky-run: hidden
---

# Alternatives

Start only when the user invokes `/skill:alternatives`, requests design alternatives, or accepts
your offer. For an independent assessment of a proposal, use `second-opinion` instead. For a review
of changes that you implemented, use `review`. Change no files.

## Prepare the comparison

Use the model and effort the user named or accepted for each role in this conversation. If a role is
open, ask once with the session values from `env | grep DRINKY_`:

> **Designer:** `<account/model>` at `<effort>`
>
> Answer `yes`, or name another model.

Take an open value from the session. Resolve short names with `drinky models`. Prefer the newest
version and the account of the session. Ask if the account is unclear. Never substitute another
model. State the choice in one line and start. Ask nothing else before the report.

Pass the role's chosen `model` and `effort` to every agent call, including repairs, withdrawals and
rechecks.

Use one choice for all three agents unless the user names several. If no original proposal exists,
offer to draft one in the same question. Add each decision that blocks the comparison.

1. Write a short neutral brief. State the problem without a solution. Separate the goals of the
   user, requirements, constraints, facts, preferences, and assumptions. Check the sources. Define
   the criteria from the requirements and the trade-offs that matter to the user.
2. Identify the original proposal and its rationale outside the brief. Note any missing rationale.
   Draft a proposal only if the user accepted the offer. Label it as your proposal. Without a
   proposal, compare only the independent designs and state that limit.
3. Show the brief and the criteria. Continue without waiting.

## Get independent designs

Make three adjacent calls in one parallel batch.

- **Transfer** (`isolated_subagent`): Adapt a mechanism from a similar problem in another field.
  Explain where the analogy fails.
- **Subtraction** (`readonly_subagent`): Reuse existing capabilities. Remove unnecessary steps,
  state, and dependencies. Explain which requirements force the rest.
- **Failure first** (`readonly_subagent`): Start with the most costly credible failure. Design for
  prevention and recovery.

You can substitute a perspective that fits the problem better. Explain why before the calls. Keep
the same tools and call counts.

Give each agent the same self-contained brief, criteria, and evidence. Supply the necessary external
facts yourself. Withhold the original proposal and its rationale, other candidates, judgments of the
proposer, and replies from other agents. Add the assigned perspective and this task:

```text
Design one complete, feasible solution from first principles. Meet every requirement.
Do not force novelty. Describe the mechanism and explain why it works.
Cite the evidence and distinguish assumptions from facts.
Explain the trade-offs, the strongest objection, and when this design is preferable.
```

The isolated agent has no tools. Only the brief and the configured user instructions supply project
context. The read-only agents can inspect local files but cannot use Git, the web, or a shell. Ask
both to avoid files that contain proposals where practical. Ask them to disclose any proposal they
see.

## Compare and recommend

Check material claims against their sources. Verify feasibility in the project, especially for the
isolated design. Mark unsupported claims as unverified. Judge the original and each design by the
same criteria. Do not adjust the criteria to fit the replies. Reject infeasible designs and explain
why. Group equivalent mechanisms but keep the original identifiable. Do not debate or vote.

You can add a synthesis of your own. Label it as such and assess it against the same criteria. State
that no independent agent assessed it. Start no additional agents.

Give a concise report:

- **Recommendation:** the choice and the decisive evidence.
- **Comparison:** the mechanisms, trade-offs, and new insights. Use a table if it helps.
- **Uncertainty:** missing evidence, exposure to proposals, and what can reverse the recommendation.
  Name the models and efforts. Note that agents with the same model can share blind spots.

Stop without implementation.

## Failure

Report each failure and missing perspective. Validate all replies, including partial replies. Skip
the comparison only if no usable agent design remains. Otherwise, continue with the usable designs
even if all calls failed. Mark the comparison as incomplete. Do not retry automatically or
substitute your own work for a missing result.

When the user next continues a canceled task, report only known phases. Do not retry automatically.
