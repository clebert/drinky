---
name: audit
description:
  Use this skill when the user requests an audit of current behavior. Offer an audit when a concrete
  concern warrants independent exploration, such as repeated defects across subsystem boundaries.
  Get approval for the investigation plan before you start any agent.
metadata:
  drinky-run: hidden
---

# Audit

Explore the current implementation, not a diff. A defect can predate all recent changes. Use
`review` instead when the user asks you to assess only your changes.

## Plan

1. Take the scope from the request. Without a scope, use the repository and the conversation to
   propose a focused scope. Explain why you recommend it.
2. Read the relevant project instructions, documents, and code. Choose two to four responsibilities
   within the scope. Give each investigator a distinct subject. For a small scope, divide the work
   by behavior instead of files.
3. Assign one additional investigator to explain how those responsibilities interact. Prepare all
   assignments before you receive any reports.
4. Use the same model and effort for all investigators unless the user specifies otherwise. Read the
   session defaults for unspecified values:

   ```sh
   printf 'DRINKY_MODEL=%s\nDRINKY_EFFORT=%s\n' "$DRINKY_MODEL" "$DRINKY_EFFORT"
   ```

5. Present the scope, each assignment, the model, and the effort together. Ask for approval of the
   complete plan once. If a default is missing, ask for that value in the same question. Wait for
   approval even when the user specified the scope.

## Explore

Use `readonly_subagent` for every investigation. Pass the approved `model` and `effort` to each
call. Start the two to four individual investigations in one parallel batch. After all calls end,
start the independent investigation of the interactions.

Give each agent this prompt with the approved scope, its assignment, and relevant entry points:

```text
Explore <assignment> within <scope>. Start at <entry points>.
Read the relevant source files thoroughly. Follow the behavior across files as necessary.
Explain how it works. Cite specific functions and file paths for your observations.
Aim for 200 words. Use more space for noteworthy observations and their evidence.
Change no files.
```

Keep all prompts independent, including the last one. Ask for an explanation, not a search for
defects. Omit checklists, suspected defects, implementation history, and reports from other agents.

If a call fails or stops early, keep any partial report. Mark the audit incomplete. Do not retry
automatically.

## Validate

Compare the explanations. Check whether the assumptions of one area match the behavior of another.
Investigate contradictions and interactions that the reports overlook. Include partial reports.

Check each potential defect against the code, its callers, and the relevant contracts. Trace a
concrete input or sequence of operations to the incorrect result. Check whether a precondition or
guard prevents it. Agreement between agents is not evidence.

You can run existing tests and read-only commands to verify an observation. Change no files during
the audit. Describe a defect as reproduced only if an execution demonstrated it.

## Report

- **Understanding:** Summarize how the areas work and interact.
- **Coverage:** State what the investigators examined and what remains unchecked. Report each failed
  or incomplete call.
- **Defects:** Report only concrete behavior defects. Merge duplicates and put loss of user work
  first. Give the location, minimal input, actual result, and impact. State the expected result and
  the evidence for it. Distinguish source analysis from execution.
- **Recommendations:** Recommend a fix or deferral for each defect. Give the reason and the
  narrowest regression test that can demonstrate the defect.

If you found no defects in the areas you examined, say so and stop. Otherwise, ask which defects to
fix. Wait for approval before any change. End the audit and use the normal implementation workflow
for the approved fixes. Do not start a review or another audit automatically.
