# Backlog

Keep each item short. State the goal and essential constraints. Leave code research to the
implementing agent. Put items that depend on an external event under **Waiting**. Name the event.
Remove completed items.

## Open items

- Prevent blocked file system calls from freezing Drinky during startup or `/new`. Check macOS
  privacy prompts in particular.
- Make `App` tests independent of CPU load when they check time limits across background work. See
  the test that cancels a sign-in with Ctrl+D and checks the quit guard.
- Add a Linux write sandbox with [Landlock](https://docs.kernel.org/userspace-api/landlock.html).
  Define the fallback when the kernel lacks Landlock support.
- Give the parent agent the findings and the list of files that a failed subagent changed. Keep
  session history off by default.
- Notify the model when context runs low. Report the estimated remaining tokens without asking the
  model to stop. See
  [Unhobbling agent harnesses](https://claude.dev/blog/unhobbling-agent-harnesses/).
- Analyze retained sessions for delays, failures, and repeated work by model. Rank recurring
  problems and link to example turns. See
  [Unhobbling agent harnesses](https://claude.dev/blog/unhobbling-agent-harnesses/).
- Keep model lists consistent across Drinky instances. On reload, discard a local copy if another
  instance removed the saved list. If sign-out cannot remove the saved list, warn the user without
  restoring the credentials.
- Compare the models, usage, and quota of `openai-chatgpt` and `openai-codex` in live use. Then
  decide whether to keep both accounts.
- Bring `openai-chatgpt` into compliance with the
  [Sign in with ChatGPT Terms](https://openai.com/policies/sign-in-with-chatgpt-terms/).
  - Section 2.1: Keep multiple registrations and reuse each client ID after sign-out. If a sign-in
    lacks plan access, keep the verified identity and offer reauthorization. Follow the
    [interface guidelines](https://developers.openai.com/siwc/ui-ux-guidelines).
  - Section 2.3: Show a privacy notice before Drinky processes personal data.
  - Section 3.1: Get explicit consent before Drinky uses the plan in the background.

## Ideas

- Offer to restore the Git work tree on rewind or removal of a canceled turn. Preserve the index and
  list the affected files before confirmation.
- Add a skill that asks read-only subagents to propose independent designs in parallel from
  different perspectives. Compare their designs with the original proposal. See
  [arXiv 2609.00683](https://arxiv.org/abs/2609.00683).

## Waiting

- Switch from Zig nightly to Zig 0.18.0 when it ships.
- Remove the Pages deployment retries when `actions/deploy-pages` handles artifact delays of at
  least 46 seconds. See
  [actions/deploy-pages#451](https://github.com/actions/deploy-pages/issues/451).
