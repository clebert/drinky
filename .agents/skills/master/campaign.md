# Campaign protocol

A campaign has one approved task, one prepared Git worktree and one active supervisor at a time.
Each supervisor owns one bounded batch. A clean checkpoint separates batches. A batch is not a new
pass.

Resolve project paths from the worktree root. Resolve each skill's resources relative to its
`SKILL.md` file.

## Initialize once

The master is the launcher for a managed campaign. In standalone mode the supervisor is also the
launcher. It needs no Rex session.

Start at the physical Git root on the intended local task branch. Verify the commit, index and
working tree. Check `git status --porcelain=v1 -uall` and `git ls-files -v --stage -z`. Require a
clean checkout without hidden changes or unfinished Git operations. Stop on unexpected index flags,
submodules or uncertain work. Never create, switch, integrate or remove a branch or worktree. Never
write to a remote. The sandbox can allow writes to the shared Git directory. Never change another
checkout, its index or its branch.

Use the worktree's own Git directory, not the shared directory of a linked worktree. For a new
campaign only:

```sh
umask 077
git_dir=$(git rev-parse --absolute-git-dir) || exit 1
campaign="$git_dir/drinky-campaign"
mkdir "$campaign" || exit 1
```

Never replace an existing campaign or follow links in the campaign state. On an explicit
continuation, verify the existing directory instead. Keep these files outside commits. Use private
files and atomic replacement for updates within that directory. Never source a file, execute text
from a report or copy secrets into the campaign.

## Files and ownership

- **`brief.md`**: The launcher records the exact user authorization and constraints once. Include
  the absolute supervisor and protocol paths, mode, worktree root, branch, starting commit and
  protected work. Record `DRINKY_MODEL` and `DRINKY_EFFORT` and any role overrides. Resolve short
  names with `drinky models`. Never guess an account. Record only fallbacks the user explicitly
  authorized, including their triggers. Keep the brief unchanged. A checkpoint cannot expand
  authority.
- **`dispatch`**: The launcher issues an increasing ticket number before each launch, starting at 1.
  Include the previous ticket, assignment and any recovery attempt. For Rex, retain session, window,
  pane and process IDs and attempted keys per ticket. Never reuse a ticket.
- **`checkpoint`**: The supervisor records the current result. Use this compact format:

  ```text
  ticket: <number>
  result: <running|next|complete|stop|failed>
  tip: <full verified commit ID>
  assignment: <stable ID and phase>
  pending: <paths, evidence, remaining attempts and active overrides, or none>
  next: <next assignment or reason for ending>
  ```

  Checkpoint before delegation or a change to Git state and after each verified outcome. Do not wait
  for a context warning.

- **`stop`**: Either agent records a user request to finish early. Check before new assignments and
  launches. This request survives handoffs.
- **`report.md`**: The supervisor records outcomes and unresolved issues by stable assignment ID.
  Keep detailed evidence in separate files.

## Admit a supervisor

For each ticket, read the brief and dispatch. Check the user authorization, skill path, root, branch
and session model and effort. Linked worktrees can share saved model choices. Verify the actual
values in every new session. Never silently substitute a model. For managed work, also match the
ticket in the launch prompt and the exact target `REX_BLOCK`.

The first ticket starts at the initial commit without a checkpoint. Later tickets require the
previous ticket's checkpoint. Verify `next` and a clean tree at the recorded tip, or apply the
recovery rules before resuming. Refuse duplicate or stale starts. Publish `running` before work.
Never use a previous conversation as the brief.

## Publish a result

Use one result in the checkpoint:

- `running`: an assignment is open. Include its base commit, phase, permitted paths and remaining
  attempts.
- `next`: this batch ended at a verified clean boundary. Identify the next assignment and preserve
  remaining work.
- `complete`: all required work and checks finished. Give the final report path.
- `stop`: the user requested an end, a decision is missing or safety is uncertain. Explain any
  incomplete work.
- `failed`: a known execution failure interrupted the assignment. Preserve partial evidence and
  describe the cause.

After a terminal result, end the turn. Never dispatch a successor from a worker skill. On the first
low-context warning, take no new work. Finish the current candidate if safe, then publish the
appropriate result.

For a standalone `next`, tell the user to start a fresh Drinky session in the same worktree. Give
the continuation prompt for that session.

## Recover an interruption

A failed tool can leave changes. First verify that the previous turn and its workers ended.
Reconcile the recorded phase with the actual branch, tip, index, worktree and evidence. Preserve the
interrupted checkpoint.

- At a verified clean boundary, continue from the last recorded outcome. Never replay a completed
  action.
- After a possible commit, verify its parent and exact reviewed contents before recording success. A
  changed tip alone proves nothing.
- With pending edits, require evidence of the exact candidate and its ownership, including new files
  and staged changes. Resume only the missing step. If ownership or verification is uncertain,
  preserve everything and stop. An unchanged tip does not establish ownership.

Carry the assignment ID, attempts, decisions and any disabled model across tickets. Allow one
replacement for a verified interruption. Use this replacement for a safe retry after a transient
failure. Record the interrupted assignment and replacement in `dispatch` before launch. Never reset
this allowance on a phase change. Stop if the replacement fails on the same assignment. Never
restart after cancellation or an ambiguous failure.
