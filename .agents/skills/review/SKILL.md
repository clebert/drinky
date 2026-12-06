---
name: review
description:
  Get an independent review of changes that the current agent implemented. Use it only when the user
  asks to assess those changes. A second agent starts without the implementation context to reduce
  bias. Assess other work directly without this skill. Validate each finding, and recommend which
  fixes to apply and whether another round is worthwhile.
metadata:
  drinky-run: hidden
---

# Review

A second Drinky agent reviews your changes without the implementation conversation. Validate each
finding against the code. Recommend which fixes to apply and whether another round is worthwhile.
The user decides what to fix and whether another round follows.

## When to use this skill

Use this skill only when the user requests an assessment of changes that you implemented. A separate
reviewer can find mistakes that your implementation assumptions hide.

For work that you did not implement, assess it directly without this skill.

Start a review only at the request of the user. Do not start one automatically after implementation.

## Inside a run

Read the environment first:

```sh
printf 'DRINKY_RUN=%s\nDRINKY_MODEL=%s\nDRINKY_EFFORT=%s\n' \
  "$DRINKY_RUN" "$DRINKY_MODEL" "$DRINKY_EFFORT"
```

When `DRINKY_RUN` is set, you are the reviewer. A run has no `subagent` tool. Do the review
yourself, and ignore the rest of this skill.

## Steps

1. Take the scope from the request of the user. Without an explicit scope, review only your
   implementation changes, including new files. Include other changes only when the user requests
   them. Identify the relevant files and changes before you start the reviewer. When a file contains
   unrelated changes, specify the changes to review.
2. In the first round of the conversation, ask one question for the model and the effort. Offer
   `DRINKY_MODEL` and `DRINKY_EFFORT` as the default in a yes-no question:
   `Do you want the reviewer to use model <model> with effort <effort>?` Put the two values in place
   of the placeholders. A reply of `yes` confirms the default. The user can name other values
   instead. When a variable is empty, ask for that value without a default. Show the output of
   `drinky models` only on request. In a later round, use the model and the effort of the last round
   without a question. Use other values only when the user names them.
3. Start the reviewer with the `subagent` tool. Put the model and the effort of step 2 into its
   `model` and `effort` arguments. Use this prompt:

   ```text
   Review only these changes:
   <Files and changes to review>
   You have no context about the task. Judge the work from the files alone.
   Change no files.
   ```

   Replace `<Files and changes to review>` with the scope from step 1. Add no intent and no summary
   of the task to the prompt.

4. Validate each finding against the code. Include each finding that the reviewer marks as optional.
   Read the files that the finding names.
5. Treat a finding as rejected only when the user explicitly rejects it. Leave an unaddressed
   finding undecided. In a later round, a finding can repeat an earlier rejected finding. Mark it as
   rejected earlier, and name the earlier verdict. Check it again only when the code that it names
   changed since that round.
6. Present one entry for each finding. Do not repeat the full text of the review.
   - **Finding:** the finding in one line.
   - **Verdict:** valid, partly valid, invalid, or rejected earlier.
   - **Evidence:** the file and the line, the rule, or the command output that decides the verdict.
   - **Fix:** the change that you propose, or none.
   - **Recommendation:** fix, defer, or skip, with a brief reason based on impact, risk, and effort.
7. List the recommended fixes in priority order. Do not recommend a fix solely because a finding is
   valid or optional.
8. When you recommend at least one fix, end the answer with a question that asks whether to apply
   them. When you recommend no fix, ask no question about fixes, and end the answer with the round
   recommendation. Stop and wait for the decision of the user. Change no file before that decision.
9. Apply the fixes that the user chooses. A reply of `yes` chooses every recommended fix. Then give
   the round recommendation, and wait.

## Round recommendation

The round recommendation states whether another round is worthwhile, with a brief reason. Another
round is worthwhile when the applied fixes correct a significant defect or change substantial code.
Otherwise, recommend no further round, because the returns diminish. Name the model and the effort
of a recommended round.

## Failure

A failed subagent call states its failure in the result. Report that failure. A subagent that stops
at a limit still returns its last reply text. That text can hold no review. Validate any review text
that arrived, and mark the result as incomplete.

When the user cancels the turn, the result names the last phase of the reviewer. Report that phase,
and wait for the decision of the user.
