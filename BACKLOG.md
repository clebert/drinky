# Backlog

This file holds the open direction of Drinky. An open item states what Drinky lacks and holds the
facts that an implementer cannot re-derive from the code. A request of the user starts its work. An
item names a trigger when an event must come first, such as a trace that the work needs. A line
leaves this file when its work lands.

`TODO.md` is the inbox. It is git-ignored, and the user writes loose notes into it. Shape a note
into an item only when the user asks for it. Interview the user first with the `interview` skill,
and never invent a priority or a trigger. Delete the note from `TODO.md` once its item stands here.
An idea is one line. It is a placeholder against loss, and it leaves when it becomes an open item or
when the user drops it.

## Open items

- Drinky tracks the Zig nightly because the `std.debug.captureCurrentStackTrace` fix in
  [ziglang/zig#36010](https://codeberg.org/ziglang/zig/pulls/36010) has no release yet. Without the
  fix, a stack trace capture can consume a pending cancel in a Debug build of Drinky or its tests.
  Move the toolchain and the version texts to Zig 0.18.0. Trigger: the Zig 0.18.0 release.
- The start of Drinky reads the config file, the instruction files, and the sandbox file without a
  time limit. It also resolves the directories of the sandbox file and scans the skill directories
  without a time limit. Each clear of the conversation reads these files again without a time limit.
  The other file system calls of `Controller.create` have no time limit either. Examples are the
  account files, the saved state, the session files, and the Git files. A file system call that does
  not return stops the start or the clear. A pending macOS privacy prompt causes such a call. The
  tools and the skill file reads already stop such a call after their time limit when the call
  accepts a cancel. A time limit cannot end a call that ignores the cancel. After the time limit,
  `core.timeout` cancels the task and waits for its end. Zig sends `SIGIO` to the blocked thread
  until the call returns. No test shows that a call behind a pending privacy prompt returns `EINTR`.
  In the terminal client, Ctrl+C has no effect during such a stop. `Tty.init` turns off `ISIG`
  before `App.init` creates the controller, and a clear blocks the terminal loop that reads the
  keys. A `SIGHUP` or a `SIGTERM` ends such a stop only when the kernel interrupts the blocked call.
- A rewind keeps the file changes of the turns that it drops. The removal of a canceled turn keeps
  them too. Drinky can save a snapshot of the work tree before each turn. A rewind can then offer a
  restore as a separate choice. A temporary index through `GIT_INDEX_FILE`, `git add -A`, and
  `git write-tree` records new files and leaves the index of the user unchanged. The restore must
  also leave that index unchanged. `git stash create` leaves out untracked files, so it cannot
  remove a file that a turn created. A snapshot holds no ignored file and no change outside the Git
  root. Outside a repository, Drinky has no snapshot. The snapshot needs the `git` program, so
  Drinky must turn the restore off without it. A restore overwrites the manual changes of the user
  after the turn, so its confirmation must list the changed files. Each snapshot writes the large
  untracked files that `.gitignore` does not cover into `.git/objects`. The snapshot needs a size
  limit.
- The App test `Ctrl+D in the same input as a sign-in selection cancels it and guards the next quit`
  can fail on a busy runner. Each frame of a screen wait in the App tests moves the fake clock by 16
  ms. The quit guard holds for 500 ms (`reference.repeat_window_ms`) after the Ctrl+D that cancels
  the sign-in. So the wait for the cancel must end within 31 frames. Under heavy CPU load, a screen
  wait for background work needed up to 105 frames. A delay of 300 ms in `FakeBrowser.launch` makes
  the test fail. A screen wait cannot give background work real time and keep the fake clock still,
  because each new frame needs a tick of the fake clock. Each test that checks a fake-time window
  across a wait for background work has the same risk.
- `.github/workflows/pages.yml` retries `actions/deploy-pages` three times, after waits of 5 s, 20
  s, and 60 s. `deploy-pages` v5.0.1 reads the artifact list of the run once. The artifact service
  can omit a new artifact from that list. Reports in
  [actions/deploy-pages#451](https://github.com/actions/deploy-pages/issues/451) measured delays
  from 0.4 s to 46 s. The pull request
  [actions/deploy-pages#455](https://github.com/actions/deploy-pages/pull/455) adds a retry to the
  lookup, with waits of 15 s in total. The workflow can drop its retries when a release covers the
  longer delays. Trigger: a `deploy-pages` release that contains a lookup retry.
- Drinky has no `openai-chatgpt` account that signs in with ChatGPT. The documents are at
  <https://developers.openai.com/siwc/token-sharing-open-source>. The first login registers a client
  with `client_id=dynamic_agent_client` and keeps the issued `oaiapp_` client id. Each host keeps
  one `ext_agent_host_id`. The scopes are
  `openid profile email offline_access resource.invoke chatgpt.tokens.use.direct`. Inference uses
  `https://api.openai.com/v1/responses`. The model list is `https://api.openai.com/v1/models` with
  `models[]`, `slug`, and `visibility`. Each request sets `store: false` and `stream: true`. The
  preview rejects `system` role items and `max_output_tokens`. Function tools go into namespaces or
  into `additional_tools` input items.
- Drinky has no account for the [Hetzner Inference API](https://www.hetzner.com/ai/inference-api/).
  The API serves open-weight models through OpenAI- and Anthropic-compatible endpoints. Source:
  <https://docs.hetzner.com/ai/inference-api/overview>.
- Investigate concurrent refreshes of one sign-in. Two read-only subagents can send the same refresh
  token. The test in `lib/accounts/oauth/store.zig` covers a rejection after the other instance
  saves a replacement. Test the reverse order with a fake that delays the save. If the provider
  rejects one request before the save, `refreshFromStore` can find only the old token. Check whether
  the run then fails unnecessarily. `Controller.endTurn` skips credential removal for a run. With
  two interactive sessions, check whether one can remove the old credential before the other saves
  its replacement. The conditional save then has no matching credential.
- A failed subagent run leaves only its failure to the parent. On a request failure, `drinky run`
  writes no reply text. The result then holds the error and `[The subagent failed.]`. The parent
  loses the texts, the findings, and the list of changed files of the subagent. A cancel keeps only
  the last phase. A restart keeps no phase. Two designs can keep the work. In the first design, a
  run writes a digest of its text messages and its tool calls to stderr when it fails. The result
  then shows that work, and no file holds the conversation. The digest does not cover a restart of
  the parent. In the second design, a run saves its conversation in a session file after each reply
  and each tool call. The run deletes the file when it succeeds. After a failure, the result names
  the file, and a `continue` parameter of the `subagent` tool resumes the run. With the resume, a
  continue also works after a restart of the parent. The parent must delete each kept file at a quit
  and at a clear of the conversation. A file that a signal leaves stays until the retention sweep. A
  kept file conflicts with the rule that Drinky keeps no history by default, unless its lifetime
  ends with the parent conversation. Whether `session.retain` also keeps the file of a failed run is
  an open decision. A continue after a context overflow fails again, so only the digest helps there.
- Drinky has no report that helps identify delays, failures, and repeated work in retained sessions.
  Report counts, rates, and tool durations by model. Rank recurring patterns and point to example
  turns. Count tool failures, request retries, context overflows, and repeat reads of the same skill
  file within a session. Label possible tool retries as estimates. Count `bash` calls and timeouts
  with and without `timeout_seconds`. Estimate the count of `bash` calls that use `grep` or `rg`.
  Compare that estimate with the count of `grep` tool calls. Count subagent calls and failures. Use
  Anthropic's [Unhobbling agent harnesses](https://claude.dev/blog/unhobbling-agent-harnesses/) to
  guide the analysis. Use `git log` to identify relevant harness changes. A build does not identify
  the config, instructions, or skills of a session. A file save time does not identify the setup.
  Compare sessions across a change only when the relevant setup is known. Include sessions with an
  unknown setup in the general analysis.
- The model sees no context usage, and Drinky has no compaction. A notice near the end of the
  context window can state the last measured usage and an estimate of the remaining tokens. The
  trigger must use the remaining tokens and not a share of the window. The notice must state facts
  and must not ask the model to stop, because an early countdown stops the work early
  ([Unhobbling agent harnesses](https://claude.dev/blog/unhobbling-agent-harnesses/)).
- The context gauge colors its value by a fixed share of the window. A share fits no window size, so
  the gauge can use the remaining tokens, like the notice to the model. The quota windows use the
  same shares.

## Ideas

- Drinky loads each instruction file and each skill in every environment. A condition on an
  environment variable can limit a file to Rex (`REX_SESSION`) or Herdr (`HERDR_ENV`). All Rex and
  Herdr instructions then move to such files.
- The instructions do not tell the agent to use Rex tabs. Inside Rex, the agent can open a visual
  preview or a test script in a separate Rex tab without a request. The rule fits a Rex-only
  instruction file from the idea above.
- With a smaller model, the `second-opinion` skill often misses possible designs. In a new skill,
  the main agent starts several read-only subagents in parallel and gives them no proposal. Each
  subagent proposes designs from a different point of view, such as the smallest change or a design
  from scratch. The main agent merges the designs and compares them with the proposal. A discussion
  between the subagents makes their designs converge
  ([arXiv 2609.00683](https://arxiv.org/abs/2609.00683)).
- Drinky has no sandbox on Linux. [Landlock](https://docs.kernel.org/userspace-api/landlock.html)
  lets a process without special rights limit its own writes, and each child process inherits the
  limit. Zig std has the syscall numbers but no wrappers. The kernel config decides whether Landlock
  is available, so Drinky needs a fallback. With Landlock, Linux gets the write sandbox of macOS.
