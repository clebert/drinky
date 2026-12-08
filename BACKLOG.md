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

- A failed test shows no stack trace, because `build.zig` sets `strip = true` for each test module.
  It also sets the strip for the generators of `zig build unicode` and `zig build commonmark`. Zig
  0.17.1 fixes the MachO unwinder panic on macOS 27.0. That panic hung a generator without the
  strip, so the generators no longer need it. A defect of Zig 0.17.1 blocks the removal of the strip
  for the test modules. `std.debug.captureCurrentStackTrace` does not block cancellation. The
  capture locks the mutex of `std.debug.SelfInfo`, and that lock can consume a pending cancel. The
  stack iterator catches `error.Canceled` and continues with the frame pointers. The test allocator
  records a stack at each allocation. The test runner builds `std.testing.io` on that allocator, so
  a separate allocator in a test does not prevent the defect. Without the strip, two cancel tests of
  `Session` fail in about one of three runs. A Debug build of Drinky records stacks through the same
  allocator, so it can lose a cancel too. The pull request
  [ziglang/zig#36010](https://codeberg.org/ziglang/zig/pulls/36010) adds the missing cancel
  protection. It merged into the Zig main branch on 2026-11-14, after the 0.17.1 release. Zig 0.18.0
  is the next release with the fix. Trigger: the Zig 0.18.0 release.
- The start of Drinky reads the config file, the instruction files, and the sandbox file without a
  time limit. It also resolves the directories of the sandbox file and scans the skill directories
  without a time limit. Each clear of the conversation reads these files again without a time limit.
  The other file system calls of `Controller.create` have no time limit either. Examples are the
  account files, the saved state, the session files, and the Git files. A file system call that does
  not return stops the start or the clear. A pending macOS privacy prompt causes such a call. The
  tools and the skill file reads already stop such a call after their time limit when the call
  accepts a cancel. A time limit cannot end a call that ignores the cancel. After the time limit,
  `core.timeout` cancels the task and waits for its end. Zig 0.17.1 sends `SIGIO` to the blocked
  thread until the call returns. No test shows that a call behind a pending privacy prompt returns
  `EINTR`. In the terminal client, Ctrl+C has no effect during such a stop. `Tty.init` turns off
  `ISIG` before `App.init` creates the controller, and a clear blocks the terminal loop that reads
  the keys. A `SIGHUP` or a `SIGTERM` ends such a stop only when the kernel interrupts the blocked
  call.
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
- Drinky has no account for the [Hetzner Inference API](https://www.hetzner.com/ai/inference-api/).
  The API serves open-weight models through OpenAI- and Anthropic-compatible endpoints. Source:
  <https://docs.hetzner.com/ai/inference-api/overview>.
- A failed subagent run leaves only its failure to the parent. On a request failure, `drinky run`
  writes no reply text. The result then holds the error and `[The subagent failed.]`. The parent
  loses the texts, the findings, and the list of changed files of the subagent. A cancel keeps only
  the last phase. A restart keeps no phase. Two designs can keep the work. In the first design, a
  run writes a digest of its text messages and its tool calls to stderr when it fails. The result
  then shows that work, and no file holds the conversation. The digest does not cover a restart of
  the parent. In the second design, a run saves its conversation in a session file after each reply
  and each tool call. The run deletes the file when it succeeds. After a failure, the result names
  the file, and a `continue` parameter of the `subagent` tool resumes the run. With the resume, a
  continue also works after a restart of the parent. The parent must delete each kept file at a
  quit, a clear of the conversation, and a gist apply. A file that a signal leaves stays until the
  retention sweep. A kept file conflicts with the rule that Drinky keeps no history, unless its
  lifetime ends with the parent conversation. A continue after a context overflow fails again, so
  only the digest helps there.

## Ideas

- Drinky loads each instruction file and each skill in every environment. A condition on an
  environment variable can limit a file to Rex (`REX_SESSION`) or Herdr (`HERDR_ENV`). All Rex and
  Herdr instructions then move to such files.
- The instructions do not tell the agent to use Rex tabs. Inside Rex, the agent can open a visual
  preview or a test script in a separate Rex tab without a request. The rule fits a Rex-only
  instruction file from the idea above.
- A `--readonly` flag can block every write of the tools. Drinky then also leaves out the `write`
  and `edit` tools.
