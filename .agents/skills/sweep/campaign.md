# Sweep through Rex

**Proposal for the controller:** One pass over all handwritten code and tests in this worktree.
Simplify code and tests, remove dead internals and fix simple reproducible defects. Correct false
statements in runtime messages with facts the application already supplies. Preserve supported
behavior and useful coverage. Verify independently, commit each accepted improvement locally,
withdraw rejected edits and remove disposable scratch files. Never push or integrate. Use the
session model and effort unless the user specifies overrides. These defaults grant no authority.

**Supervisor:** Read [Sweep](SKILL.md) beside this file. Verify `brief.md` in the campaign directory
before work. Require managed mode and the matching entry path. Run one approved batch without
another confirmation. On subsequent launches, match the previous ID in the prompt against
`progress.md` before replacing it. Use this pane's full `REX_BLOCK` as the new launch ID.

- `start`: require the original clean commit, no progress file and no previous pane.
- `continue`: require `next` from the named previous pane and a clean tree at the verified tip.
- `recover`: require `failed` or interrupted `running` from that pane. Follow the
  [recovery rules](SKILL.md#recover-an-interruption).

Reject stale or duplicate starts. Never launch another supervisor. Publish the result and end the
turn.
