# Drinky

Drinky is a Zig coding agent that keeps the conversation in the terminal scrollback.

## Review

Base a finding on incorrect behavior, a breach of a requirement, or a development tool error. Cite
the evidence and explain the impact. Requirements can come from the user, the project or an
applicable skill. A departure from [engineering guidance](#engineering-guidance) alone is not a
finding.

Report decisions that affect behavior, public contracts, scope or significant trade-offs. Support
recommendations with evidence. For a provider claim, cite the field, endpoint or document that
establishes it.

## Layers

The module graph in `build.zig` defines the architecture. Add each new module there and in this
section. Import only what the build permits. No library imports `src`.

- `lib/terminal` owns keyboard and mouse input, screen output and the device seam. It knows no model
  or provider.
- `lib/markdown` imports only `std`. It parses Markdown and exposes source offsets. It knows no
  terminal, role or URL limit. It holds the CommonMark test corpus and license notice.
- `lib/core` imports only `std`. It owns the neutral conversation, session, provider and tool seams,
  retry policy and shared actor helpers. It names no vendor. Account identifiers and reasoning
  payloads stay opaque.
- `lib/providers` implements the provider seam from `core`. It owns HTTP transport, the SSE engine,
  the credential seam and one dialect per wire. The Responses and Messages dialects build requests,
  classify failures and decode frames into core events. Account-specific switches are dialect
  options.
- `lib/tools` implements the tool seam from `core`. It owns the tool registry, required-skill
  checks, write sandbox, subagent report pipe and process-wide list of running commands. Tool
  outputs separate model content from conditions and measures for clients.
- `lib/accounts` imports `core` and `providers`. It owns the account table, credentials, sign-in
  flows, model catalog, public metadata, usage sources and saved state.
- `lib/application` imports `core`, `providers`, `tools` and `accounts`. It owns the shared
  controller, workflows, canonical transcript, work state, turn boundaries, accounts, saved choices,
  session files and statistics. It manages their lifetimes. A session file holds a copy of the
  client draft. The application owns discovery, shared model instructions, tools and writable
  sandbox paths. Config schemas, defaults, validation and neutral descriptions stay with the
  application.
- `src` imports `application`, `terminal` and `markdown`. Only its tests can import `core`,
  `providers`, `tools` and `accounts` directly for fakes. It owns the native clients, terminal
  controls, editor, pages, drafts, confirmation policy and text for the user. The screen keeps a
  disposable presentation copy.
- `src/ui/role.zig` maps roles to terminal colors. A widget names a role and writes no color of its
  own.

### Controller and tasks

The controller validates commands and owns the workflow rules. Turns, sign-ins, sign-outs and model
fetches are mutually exclusive. Record changes use stable ids. Events and snapshots carry typed
facts, not layout, navigation, editor instructions, control bindings or user-facing text. The
`interface` preferences are the exception. Each client supplies the wording.

Clients use only public application commands, queries and events for application operations. A
signal handler calls `support.stopCommands` or `support.stopForUser`, never the controller.

- The controller has no loop task. One host task serializes its calls, which can perform synchronous
  I/O. The terminal loop is the host in `src`.
- The host mailbox accepts concurrent posts of owned mail from the session and account registry.
  `Controller.receive` takes ownership of each mail. Close the mailbox before controller
  destruction. Release remaining mail with the controller allocator.
- Event callbacks borrow their data. A sink must copy data it retains. Never call the controller
  from an event callback. Record a continuation and run it after the controller call returns.
- Responses and query results borrow controller memory until the next controller call. Copy any data
  you need before that call.
- A loop task cannot touch state it lends to a child until the child returns its result and ends. A
  lock guards state shared by tasks of two actors.

## Interface

These rules outrank existing behavior and repository precedent.

### Product guarantees

- An exit ends one operation or interaction. It reaches no enclosing operation or interaction.
- Drinky destroys no user work without an explicit decision. Each frontend owns its confirmation
  controls.
- A failure is not a decision. Every draft and user message survives a failure. Out of memory is the
  exception. It ends Drinky, and the draft is lost.
- `user_note` is the role of a message that Drinky writes for the user. An event reports session
  state. A user message holds typed text.

For a violation on a rare path, decide whether the change is worth merging without the repair. If
so, report the violation as a limitation instead when the repair:

- needs a new mechanism,
- requires a substantial rewrite comparable to the original change, or
- is otherwise disproportionate.

This deferral rule does not apply to a fix the user explicitly requested.

### Terminal policies

- Equivalent UI elements must share a semantic renderer across the transcript, pages, and status
  surfaces. The shared renderer must own the roles, symbols, metadata order, and width reductions.
- An exit is Esc, Ctrl+C, or Ctrl+D. No exit reaches past the step, the page, or the turn that holds
  it.
- If a key press has another meaning, Drinky warns first. A second press of the same key confirms
  the action.
- `/verbose` toggles the displayed detail, even during a turn. It clears terminal scrollback and
  repaints the complete transcript without a warning.

## Code

- Use only the Zig toolchain for Zig development and only the standard library as a dependency.
  `build.zig.zon` names no package. Write no code comments.
- Keep code with its owner. Do not move presentation into `application` or `core` to share code.
- A fact that crosses a module boundary must carry the data needed to interpret it. A client must
  not infer a missing cause or target. It can use the originating request to choose its words. Do
  not add redundant fields solely for wording.
- A setting that a user controls is not unused code. A range reduction requires an explicit user
  decision and a compatibility assessment.
- Use exhaustive enum switches for vendor, wire and sign-in rules.
- Allocation failure ends the process. Application boundaries must call `core.fatal.outOfMemory`.
  Callbacks and tasks must call it when they cannot propagate the error.
- Only readers of optional caches, saved choices and display metadata can treat other errors as
  missing data. Preserve all other error contracts.
- Add a seam only for a second implementation or a test fake. Keep test-only options, entry points,
  modes and globals out of production code. A size cap can remain configurable if tests cannot reach
  its production value.

## Tests

- Test module contracts, bug fixes and decision tables. Name each test for the behavior it checks.
  At module boundaries, observe state through public functions. Do not test the framework or what
  the compiler proves. Do not copy the implementation to compute expected results.
- Test equivalent UI elements across surfaces, severities and narrow widths. Compare roles, symbols,
  metadata order and width reductions.
- Wait for the required state before each input. Before checking output, wait for every pending
  event that can change it.
- Use no network or sleep. Fake the network through a `Transport` and the clock through an `Io`. Use
  `std.testing.io` unless a test needs a limit or clock control.
- A fake that waits for cancellation waits on an event that no task sets. Verify that cancellation
  ended the wait.
- For functions that return `error.OutOfMemory`, check cleanup with
  `std.testing.checkAllAllocationFailures`. Always use `core.testing.no_resize_allocator` for this
  check. Only fixes that this check covers need a regression test for allocation failure. Fatal
  allocation failures need no recovery tests.
- Compare the runtime of each test binary before and after a feature. Preserve assertions and useful
  cases when reducing runtime.

## On demand

Read the matching file before the work it covers:

- [Documents and wording](docs/wording.md): documents, the website, text for users, or a change that
  the terminal shows.
- [Agent reference](docs/agent-reference.md): a change of commands, flags, config keys, accounts,
  files or key effects.

## Checks

Run `sh scripts/check.sh` before reporting a change as done. CI runs the same script. It runs the
suite in `safe` mode with error return traces and reports runtimes. It compares the declared and
executed test counts. Each test file must be reachable from its module root. Use `zig build test`
for `debug` mode.

Use the latest Zig nightly from `.mise.toml` and CI. Keep the Zig series in `README.md` and
`www/index.html` consistent with `minimum_zig_version` in `build.zig.zon`.

- Format Zig with `zig fmt build.zig build.zig.zon src lib scripts`. Wrap lines above 100 columns
  manually. See `scripts/check.sh` for the width and comment scans.
- Run `npx --yes prettier@3 --write <file>` for Markdown throughout the repository and for HTML, CSS
  and JavaScript in `www/`. Prettier uses `.prettierrc.json`.
- `zig build unicode` and `zig build commonmark` regenerate data, test corpora and license notices.
  Both use the network. Keep them out of the default build.

## Engineering guidance

- Prefer a small implementation. Reuse helpers from permitted imports when the responsibilities
  match. Some duplication is better than a misplaced dependency.
- Prefer one small regression test at the narrowest public boundary that proves the fix. Keep
  distinct cases when they establish different behavior. Remove redundant probes and duplicate
  tests.
- Prefer commands, events, keys and options with hand-written fakes. A private pure function can
  avoid a large fixture. Replace tests that depend on implementation details.
- Prefer `testing.zig` for shared test code. Keep private fixtures, rigs and fakes near their tests,
  usually after the first test.
- A repeatable runtime increase above one second often indicates an unnecessary wait or setup cost.
  Investigate the cause before changing the test.
- Add a mechanical check to `scripts/check.sh` when detection is reliable and maintenance costs are
  proportionate.
