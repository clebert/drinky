# Backlog

Keep each item short. State the goal and essential constraints. Leave code research to the
implementing agent. Put items that depend on an external event under **Waiting**. Name the event.
Remove completed items.

## Open items

- Show new text in scrollback when an empty model block starts above the retained window. Do not
  replay unseen history.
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
- Bring `openai-chatgpt` into compliance with the
  [Sign in with ChatGPT Terms](https://openai.com/policies/sign-in-with-chatgpt-terms/).
  - Section 2.1: Keep multiple registrations and reuse each client ID after sign-out. If a sign-in
    lacks plan access, keep the verified identity and offer reauthorization. Follow the
    [interface guidelines](https://developers.openai.com/siwc/ui-ux-guidelines).
  - Section 2.3: Show a privacy notice before Drinky processes personal data.
  - Section 3.1: Get explicit consent before Drinky uses the plan in the background.

## Ideas

- Automatically retry a turn when the five-hour quota resets. Use the reset time that the provider
  reports. Let users opt in to unattended retries across consecutive quota windows.
- Offer to restore the Git work tree on rewind or removal of a canceled turn. Preserve the index and
  list the affected files before confirmation.
- Explore replacing the terminal UI with a custom [Rex](https://www.superlogical.com/rex/docs) block
  using the Block SDK. Keep Drinky a single Zig binary with no third-party dependencies.

## Waiting

- Switch from Zig nightly to Zig 0.18.0 when it ships.
- Remove the Pages deployment retries when `actions/deploy-pages` handles artifact delays of at
  least 46 seconds. See
  [actions/deploy-pages#451](https://github.com/actions/deploy-pages/issues/451).
