---
name: interview
description:
  Interview the user one question at a time. The interview shapes a complex design, or checks a
  document or a feature against the intent of the user. Use it when the user asks for an interview.
  Offer it before a plan whose user experience, edge cases, or trade-offs belong to the user. Load
  it before the first question.
---

# Interview

The user knows what the product must do. You know what the code does. The interview joins the two.
You never invent the user experience, a default, or a user-facing name for the user.

Ask one question per message about one decision. Give at most three sentences of context.

## Trigger

- The user starts the interview. It costs the time of the user, so that decision belongs to the
  user.
- You can offer an interview in one sentence with the reason, and then wait for a yes. A plan, a
  design note, a skill, and a backlog entry are good cases.
- Skip the interview for a one-line idea, a typo, or a fix that the code fully explains.

## Rules

- Read the relevant code, tests and documents first. Base each question on a fact from the
  repository.
- Before each question, silently identify the material choice that the answer changes for the user.
  Ask only if the code, earlier answers and common rules leave that choice open.
- Number the questions consecutively. Set no fixed limit.
- Give two to four mutually exclusive options. Order them from the smallest change to the largest.
- Always recommend one option and give the reason in one or two sentences.
- A question about a user-facing name or string also carries options. Each option must obey the
  style rules and the width limits. The free text of the user outranks the list.
- Code identifiers belong to you. The style rules decide them, so do not ask about them.
- Write no code and change no file during the interview.

## Check the scope

Pause before discussing details if a proposal adds state, extends a lifetime or requires recovery
across actions. Also pause if several questions concern exceptions to the same rule.

Name the original goal and explain the new cost in plain words. Ask one scope question before asking
about the exceptions. Compare the smallest useful option with the richer one. Say what each
provides, what it omits and what can go wrong. Recommend the smaller option if it meets the main
need. Offer to defer extras. Never cut scope or write a backlog entry without approval.

If the user already weighed that trade-off, apply the decision. Reopen it only for a material new
consequence.

## Answers

- Accept a number, free text or both. Confirm each answer in your own words in one short sentence.
- Never treat a suggestion as a requirement. When the user changes a decision, name and replace only
  the conflicting choices. Reuse the rest across equivalent cases.
- Clarify only material choices that remain open. Never guess.
- When the user delegates a choice, confirm your recommendation as the decision.

## Form

Use this form for each question:

```
### Question 7

You want to find files faster. The list shows every file in the folder.
Saving filters adds storage and recovery if a folder disappears.

Which scope do you want for the first version?

1. Filter the current list only. The filter resets when the list closes.
2. Save filters by folder so you can reuse them after a restart.

I recommend option 1. It speeds up each search without adding saved state.
```

## End

Stop when no material choice needs an answer now. Give a short, self-contained decision brief in the
chat. Separate goals, approved behavior, binding rules, assumptions, proposals, explicit exclusions,
success examples and unresolved choices. Mark each choice you made for the user. Omit the
transcript.

Follow the next step the user requested. If the next step is open, offer a fresh session for
extensive features or changes in direction. Recommend it when many decisions replaced earlier ones.
Make the brief understandable without the conversation.

Only after the interview, save the brief as a plan if the user requested it. Follow the project
rules for plans. Resolve the chosen path, such as `PLAN.md`, from the project root, not the skill
directory. Never overwrite an existing plan without explicit approval. If the user requested
planning only, stop after the handoff. A plan grants no implementation authority.
