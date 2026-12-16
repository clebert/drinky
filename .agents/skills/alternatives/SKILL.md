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

1. Write a short neutral brief. State the problem without a solution. Separate the goals of the
   user, requirements, constraints, facts, preferences, and assumptions. Check the sources. Ask only
   about decisions that block the comparison. Define the criteria from the requirements and the
   trade-offs that matter to the user.
2. Identify the original proposal and its rationale outside the brief. Note any missing rationale.
   If no proposal exists, offer to draft one. If the user declines, stop unless the user agrees to
   compare only the independent designs. State that limit in the comparison.
3. Use one model and effort for all three agents unless the user specifies values for individual
   agents. Read the session defaults for unspecified values:

   ```sh
   printf 'DRINKY_MODEL=%s\nDRINKY_EFFORT=%s\n' "$DRINKY_MODEL" "$DRINKY_EFFORT"
   ```

4. Always show the brief, criteria, model, effort, and any overrides to the user before exploration.
   Do not ask again for explicit choices. For unspecified values, offer the session defaults in one
   yes-no question and wait for the answer. For example:
   `Use model <account/model> with effort <effort> for all three agents?` If a variable is empty,
   ask for that value without a default. Show the output of `drinky models` only on request.
5. Draft an original proposal and its rationale only if the user accepted the offer to create one.
   Label it as your proposal.

## Get independent designs

Make three adjacent calls in one parallel batch. Pass the agreed `model` and `effort` to each call.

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
