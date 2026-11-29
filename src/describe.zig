const std = @import("std");
const application = @import("application");
const core = @import("core");
const reference = @import("reference.zig");

pub const terminal_instructions =
    "Drinky renders your answer as Markdown in a terminal, so keep it short.";
pub const run_instructions =
    "Drinky writes your final answer to stdout without a terminal. " ++
    "Write your answer as Markdown, and keep it short. " ++
    "No user can answer during the run. " ++
    "State each assumption, each open decision, and each command that needs more access " ++
    "in the answer.";

const config_keys = struct {
    const verbose = application.support.config.keyPath("interface.verbose");
    const mcp_access = application.support.config.keyPath("interface.mcp_access");
    const window_pages = application.support.config.keyPath("interface.window_pages");
    const gauge_percent_warning = application.support.config.keyPath(
        "interface.gauge_percent_warning",
    );
    const gauge_percent_error = application.support.config.keyPath("interface.gauge_percent_error");
    const animation = application.support.config.keyPath("interface.animation");
};

const head =
    \\## Commands
    \\
    \\The user types a command line into the editor, and that line reaches no model. Drinky runs
    \\it locally. You cannot run a slash command, so name the line that the user must type.
    \\Drinky refuses an unknown command, an unknown skill, and an argument that a command does
    \\not accept. A second Enter sends the refused line to the model as a message.
    \\
    \\
;

const key_head =
    \\
    \\## Key bindings
    \\
    \\The intro keeps one row and removes controls from right to left as the viewport narrows.
    \\The complete list of intro keys follows:
    \\
    \\
;

pub fn compose(gpa: std.mem.Allocator) error{OutOfMemory}![]u8 {
    var output: std.Io.Writer.Allocating = .init(gpa);
    errdefer output.deinit();
    write(&output.writer) catch return error.OutOfMemory;
    return output.toOwnedSlice();
}

fn write(writer: *std.Io.Writer) std.Io.Writer.Error!void {
    try writer.writeAll(head);
    try writeCommands(writer);
    try writeKeys(writer);
    try writePreferences(writer);
    try writeSubagents(writer);
    try writer.writeAll(tool_processes);
    try writeHeadless(writer);
    try writeAccess(writer);
    try writeResume(writer);
}

fn writeCommands(writer: *std.Io.Writer) !void {
    for (reference.summaries) |summary| {
        try writer.print("- `/{s}` \u{2014} {s}.", .{ summary.name, summary.summary });
        if (summary.alias.len > 0)
            try writer.print(" The line `{s}` runs it too.", .{summary.alias});
        if (summary.tail.len > 0)
            try writer.print(" It takes {s} as trailing text.", .{summary.tail});
        try writer.writeByte('\n');
    }
    try writer.writeAll(
        "\nA command refuses text after its name unless its row names trailing text. " ++
            "The " ++ reference.line(.mcp) ++ " and " ++ reference.line(.verbose) ++
            " commands also work while a turn or a model fetch runs. " ++
            "During that work, the line `/` or `" ++ reference.line(.help) ++ "` lists the " ++
            "commands that work then. " ++
            "Drinky refuses other commands during that work. The draft stays in both cases.\n",
    );
    try writer.print(
        \\
        \\`/verbose` toggles the displayed detail for the current session, even during a turn.
        \\Verbose starts off by default. The config key `{[verbose]s}` can change that default.
        \\The command changes no config file and sends no model message.
        \\Each toggle clears terminal scrollback and repaints the complete transcript without a
        \\warning.
        \\A terminal reset also repaints the complete transcript.
        \\Both verbosity states use one transcript style.
        \\The gaps between transcript blocks stay the same.
        \\User messages use a purple background with one padding row above and below.
        \\They preserve blank lines and source indentation.
        \\Picker selection highlights stay outside the transcript.
        \\The complete `Tool: name (state)` identity uses dim text and takes the status color.
        \\The `Stopped`, `Unreadable`, and `Skipped` details of a search use dim yellow text.
        \\File windows, omitted matches, and truncated output use neutral metadata.
        \\The complete work identity, such as `Work: agent thinking` or `Work: complete`, uses dim
        \\text.
        \\An open work identity uses cyan, and a finished work identity takes the status color.
        \\Other metadata and command text use dim text with the default foreground color.
        \\Tool error sentences use dim text with the default foreground color.
        \\The `complete` status uses green, and `failed` uses red.
        \\The tool statuses `partial` and `canceled` use yellow.
        \\The work statuses `truncated` and `canceled` use yellow too.
        \\
        \\Verbose on shows complete thinking text, a row for each finished tool call, complete bash
        \\commands, and complete subagent prompts.
        \\A tool call row joins the transcript when its call finishes.
        \\Complete commands and prompts keep their source line breaks.
        \\Verbose off folds each run of thinking and tool calls into one work row.
        \\Agent text, a session event, or a user note ends a run. A new model step does not end it.
        \\The open work row shows the actor and its activity after `Work: `, for example
        \\`Work: agent thinking`.
        \\Each work row shows the time of the run, and the open work row updates it.
        \\While a `bash` call runs, the open work row shows the main command of the call after the
        \\activity.
        \\An example is `Work: agent bash $ zig build test` for
        \\`cd lib && zig build test --summary all`.
        \\The main command has the program and at most two words after it.
        \\Other tools and commands without a main command show no command.
        \\While a `subagent` call runs, the actor is `subagent`, and the activity is the phase of
        \\the subagent, for example `Work: subagent bash $ zig build test`.
        \\The phase shows the main command of a running `bash` call of the subagent in the same way.
        \\Verbose on and verbose off show the command and the phase in the same way.
        \\The open work row adds the silence, such as `Silent: 12s`, after the turn reported no new
        \\data for 5 seconds.
        \\New data is the same data that gives the animation segment its normal length.
        \\The row hides the silence when it shows the same seconds as the time.
        \\The activity is `thinking` while thinking is active.
        \\Otherwise, it lists each unfinished tool name once, without a call count.
        \\The list includes calls that stream, wait in the queue, or run.
        \\The activity is `waiting` when no thinking or unfinished tool call exists.
        \\Verbose on shows the open work row only while a tool call is unfinished.
        \\Its activity then lists only the tool names.
        \\The row reserves no activity width and adds no activity padding.
        \\The open run stays below the transcript.
        \\The final status is `complete`, `canceled`, `failed`, or `truncated`.
        \\The transcript keeps thinking after a cancellation or failure.
        \\A cancel while tools run keeps the tool calls of the reply in the transcript and in the
        \\model conversation. Each call that did not complete gets the status `canceled`.
        \\A cancel while the model streams removes each tool call of the unfinished reply.
        \\A toggle changes no stored text and does not change the model conversation.
        \\
        \\Tool metadata stays on one row, with the tool name and state first.
        \\The row removes lower-priority segments as the viewport narrows.
        \\It never removes the first segment, and it truncates that segment only when necessary.
        \\Time has the next priority, followed by the bash exit code, the model and the effort of a
        \\subagent, file or pattern, limit details, counts, and secondary measures.
        \\The time comes from the tool.
        \\`bash`, `find`, `grep`, and `subagent` measure it, except after an early failure.
        \\A canceled call that started shows the time until the cancel.
        \\A search that stops at a limit or skips entries shows `partial`.
        \\A file window or truncated output still shows `complete`.
        \\Bash commands, subagent prompts, and complete tool error sentences appear below the
        \\metadata.
        \\A command starts with `$ ` in a two-column gutter.
        \\A prompt starts with two spaces in the same gutter.
        \\Each further command or prompt line starts with two spaces.
        \\A wrapped command or prompt row starts with `↪ `.
        \\Source indentation stays after the gutter.
        \\At a width of two columns, the gutter has one column.
        \\At a width of one column, the row has no gutter.
        \\Tool error sentences start at the left edge.
        \\Complete tool error sentences wrap, even at very small widths.
        \\Work rows start with `Work: actor activity` while open and `Work: status` after
        \\completion.
        \\The identity holds the command.
        \\The time has the next priority, followed by the silence.
        \\The row removes the silence, the command, and then the time.
        \\A work row truncates its identity only when the identity without the command does not
        \\fit.
        \\It keeps the complete `Work: ` prefix when at least 7 columns remain.
        \\Below 7 columns, it truncates the complete identity.
        \\The intro and user notes use one row.
        \\Session events can use multiple rows.
        \\User and model messages keep their complete text.
        \\
        \\`/rewind` lists the prompts of the conversation, with the oldest prompt first. A row
        \\holds a user message, the typed line of a skill command, or an applied gist. A retry
        \\gets no row. A message that joined a running turn gets no row, and a rewind drops it with
        \\its turn. Enter drops the chosen turn and every later turn. It returns the line of a
        \\message or a skill command to the editor as editable text. It returns an applied gist
        \\to the page of `/gist`. Tool changes and the cost stay. When a turn that the rewind
        \\drops ran `write`, `edit`, or `bash`, Enter warns first and rewinds on the second press.
        \\
        \\`/gist` writes a gist of the current task with the current model. A gist is a
        \\compressed summary that lets a new conversation continue the work. Drinky keeps no
        \\history of old conversations. The request holds each user prompt, the agent texts
        \\between tool calls, and the final answer of each turn. A skill that the user invoked
        \\counts as a user prompt.
        \\A message that joined a running turn counts as a user prompt too.
        \\The request omits tool calls, tool results, reasoning, and the skills that the model
        \\loaded, so it stays small. A request that exceeds the context window fails. The request
        \\offers no tools and uses the effort of normal turns. A last user message asks for the
        \\gist, and an optional instruction after the command joins it. The command leaves the
        \\conversation unchanged and streams the gist into a read-only page. Until the first text
        \\arrives, the page shows a wait line as `Work: agent waiting · Time: 0s`.
        \\The time ticks every second. The state changes to thinking when reasoning text arrives.
        \\Reasoning text and a failed attempt are new data. Five seconds after the last new data,
        \\the line adds the silence, such as `Silent: 7s`.
        \\A failed attempt adds its note below the line.
        \\The wait line uses the transcript work-row layout.
        \\It stays on one row and removes the silence before the time as the terminal narrows.
        \\It shortens the identity only when the identity cannot fit.
        \\The complete identity uses dim cyan text. Metadata uses dim default foreground text.
        \\The notes use the transcript symbols and severity colors. A retry note uses cyan with ℹ.
        \\A failure note or an incomplete reply note uses red with ⚠.
        \\The notes stay separate from the model text in both page presentations.
        \\The cost of the request joins the session cost.
        \\The first line of the gist that holds text is its title, without heading marks.
        \\Enter saves a complete gist, closes the page, and shows a notice.
        \\A applies a complete gist at once and does not save it.
        \\Each save creates a new gist.
        \\A failed save shows its failure on the page, and Enter tries again.
        \\Esc, Ctrl+C, and Ctrl+D cancel generation or discard the preview. Each exit closes only
        \\the page and restores the original command with its instruction to the editor.
        \\Drinky cannot save a failed or truncated gist.
        \\Every invocation generates a fresh preview.
        \\The gist has no fixed word count. It states the goal, the requirements in effect, the
        \\decisions, the learnings, the completed and remaining work, and the pending user
        \\decisions. It describes the current state of the work, not its history.
        \\
        \\`/gists` lists the newest gists in `~/.drinky/gists/`, with the newest gist first. All
        \\repositories and working directories share these gists. When the list leaves out older
        \\gist files, the title shows the count of the listed gists and of the gist files that the
        \\scan finds. A row shows the title and the age of the gist. The list hides each invalid
        \\gist file. An invalid file holds only spaces, tabs, and line breaks, or it holds invalid
        \\UTF-8 or a NUL byte. The list also hides the gist files that Drinky cannot read. A notice
        \\gives the count of each kind and the directory. The list checks the text only of the gist
        \\files that it reads. A warning tells when the directory holds too many entries for a
        \\complete scan. This warning replaces the notice with the counts.
        \\Enter opens the selected gist in a read-only page. A applies the gist. Esc, Ctrl+C, and
        \\Ctrl+D close only the page and return to the list.
        \\An apply clears the conversation as /new does and sends the gist inside `<gist>` tags
        \\as a normal user message. The transcript shows the note `Gist:` with the title, in the
        \\style of a skill note. The rest of the gist follows as a user message. The model resumes
        \\the task and asks for any user decision that still blocks it.
        \\In `/rewind`, the row of an applied gist shows `Gist:` with the title.
        \\A rewind to that row returns no text to the editor. The removal of that canceled turn
        \\returns only each message that joined the turn. Both open the page of `/gist` with the
        \\applied gist. That page takes the same keys, and the draft stays.
        \\Rewind cannot recover the old conversation after an apply.
        \\Backspace warns first and deletes the selected gist on the second press.
        \\Drinky keeps each gist until a deletion.
        \\Each gist is a Markdown file that only its owner can read.
        \\
    , .{ .verbose = config_keys.verbose });
}

fn writeKeys(writer: *std.Io.Writer) !void {
    try writer.writeAll(key_head);
    for (reference.key_hints) |hint| try writer.print("- {s}\n", .{hint});
    try writer.print(
        \\
        \\The prompt takes these keys:
        \\
        \\- Enter sends the line. A refused line stays in the editor. After Drinky refuses a
        \\  command line, a second Enter sends that line as a message.
        \\- Ctrl+C clears the editor. A second press within {d} milliseconds quits Drinky.
        \\- Ctrl+D quits at an empty editor. Ctrl+D with a draft warns first and quits on the
        \\  second press.
        \\- Within {d} milliseconds after a Ctrl+D that ended a step, a page, a sign-in, a model
        \\  fetch, or a turn, Ctrl+D warns first.
        \\- Ctrl+N acts on the offer that the caption above the editor names. Under `Failed turn`,
        \\  Ctrl+N sends the conversation again. When the conversation ends with model text, Ctrl+N
        \\  also asks the model to continue from the committed work. The draft stays. Under
        \\  `Canceled turn`, Ctrl+N removes the canceled turn from the conversation. It returns the
        \\  line of the turn and each message that joined the turn to the editor before the draft,
        \\  as editable text. An applied gist returns to the page of `/gist` instead of a line.
        \\  Tool changes stay. After a turn that ran `write`, `edit`, or `bash`, Ctrl+N warns first
        \\  and removes the turn on the second press.
        \\- Within {d} milliseconds after the caption `Waiting message` closes, Ctrl+N warns first
        \\  and acts on the offer on the second press. In that time, Ctrl+C with a draft warns first
        \\  and clears the editor on the second press.
        \\- Esc dismisses a waiting offer. A dismissed canceled turn stays in the conversation. A
        \\  new turn, `/new`, and a rewind with `/rewind` dismiss the offer too.
        \\
        \\A sign-in takes these keys:
        \\
        \\- Enter replays a callback URL. Drinky refuses every other line.
        \\- Esc or Ctrl+D cancels the sign-in and keeps the draft.
        \\- Ctrl+C clears a draft, and it cancels the sign-in at an empty editor.
        \\
        \\A pick of an API key account in `/login` opens the key step. The caption shows
        \\`Sign in:` and the account. The editor shows the saved key in plain text, and the draft
        \\waits until the step ends. Drinky saves each key in `~/.drinky/auth.json`. The key step
        \\takes these keys:
        \\
        \\- Enter checks a new or changed key with the provider. Drinky saves the key only when the
        \\  check succeeds, and then opens the model step. A failed check leaves the editor as it
        \\  is.
        \\- Enter on an unchanged key switches to the account at once.
        \\- Enter on an empty editor warns first and removes the saved key on the second press.
        \\  Without a saved key, Enter on an empty editor does nothing.
        \\- Esc or Ctrl+D closes the step and returns the draft.
        \\- Ctrl+C clears the editor, and it closes the step at an empty editor.
        \\
        \\During the check, Esc and Ctrl+D stop only the check, and the step stays open. Enter does
        \\nothing then. Ctrl+C clears the editor, and it stops the check at an empty editor. A saved
        \\key that the provider later rejects stays saved until a replacement or `/logout`.
        \\
        \\A model fetch outside the model picker shows the caption `Model fetch:` and its account
        \\above the editor. An MCP client can start such a fetch. The fetch takes these keys:
        \\
        \\- Enter runs `/mcp` or `/verbose` and clears its command line. Enter on `/` or `/help`
        \\  lists the commands that work during the fetch. Enter refuses other lines and keeps
        \\  them.
        \\- Esc or Ctrl+D cancels the fetch and keeps the draft.
        \\- Ctrl+C clears a draft, and it cancels the fetch at an empty editor.
        \\
        \\A running turn takes these keys:
        \\
        \\- Enter sends the line as a waiting message and clears the editor. The caption above the
        \\  editor shows `Waiting message`, or `Waiting messages:` with the count.
        \\- The turn adds each waiting message to the conversation when it continues after tool
        \\  calls or a loaded skill. The transcript shows the message at that point.
        \\- When the turn ends, each waiting message that did not join returns to the editor before
        \\  the draft. After a final reply, the user can read the answer first.
        \\- After a cancel, Enter sends no message until the turn ends. The draft stays.
        \\- Enter runs `/mcp` or `/verbose` and clears its command line. Enter on `/` or `/help`
        \\  lists the commands that work during a turn and keeps the line. Other slash commands
        \\  get a refusal. After the refusal of an unknown command, an unknown skill, or an
        \\  argument, a second Enter sends the line as a waiting message.
        \\- Ctrl+N returns every waiting message to the editor before the draft.
        \\- Esc cancels the turn. Esc with a draft warns first and cancels on the second press.
        \\- When a notice other than that warning replaces the status line, Esc first clears the
        \\  notice.
        \\- Ctrl+D cancels the turn at once.
        \\- Ctrl+C clears a draft, and it cancels the turn at an empty editor. Right after the
        \\  caption `Waiting message` closes, Ctrl+C with a draft warns first, as at the prompt.
        \\- A cancel returns each waiting message to the editor at once, before the draft.
        \\
        \\A picker takes the mouse wheel. Each wheel step turns the option list by one row. The
        \\selection row stays in place, so the option under it becomes the selection. The list is
        \\circular. While a picker shows its options, the wheel does not scroll the terminal
        \\scrollback.
        \\
        \\In a picker, Esc, Ctrl+C, and Ctrl+D go back one step. At the first step, they close
        \\the picker. During a model fetch in a picker, each of these keys cancels only the fetch
        \\and keeps the step.
        \\
        \\This section names the keys of the prompt, a sign-in, a key step, a model fetch, a turn,
        \\and a picker. A full-window page states its own keys in its header, and the editor
        \\carries the movement keys of a text field.
        \\
    , .{ reference.repeat_window_ms, reference.repeat_window_ms, reference.repeat_window_ms });
}

fn writePreferences(writer: *std.Io.Writer) std.Io.Writer.Error!void {
    try writer.writeAll(
        "\n## Terminal preferences\n\n" ++
            "The config key `" ++ config_keys.verbose ++ "` sets the initial detail level. " ++
            "The value true shows complete thinking text, tool rows, bash commands, and " ++
            "subagent prompts. " ++
            "The value false folds each run of thinking and tool calls into one work row. " ++
            "The /verbose command changes only the current session.\n\n" ++
            "The config key `" ++ config_keys.mcp_access ++ "` sets the initial MCP access. " ++
            "The value true turns on access at startup. The value false keeps it off. " ++
            "The /mcp command changes only the current session.\n\n" ++
            "The config key `" ++ config_keys.window_pages ++ "` sets the pages of the newest " ++
            "conversation that Drinky keeps on the screen. One page is one window height. " ++
            "Each frame measures and paints each kept row again. " ++
            "A higher count keeps more of the conversation and costs more work per frame. " ++
            "A verbosity toggle or terminal reset repaints the complete transcript.\n\n" ++
            "The config keys `" ++ config_keys.gauge_percent_warning ++ "` and " ++
            "`" ++ config_keys.gauge_percent_error ++ "` set the warning and error colors. " ++
            "The context gauge and quota windows use those thresholds.\n\n" ++
            "The frame of the editor or a picker animates while Drinky works. " ++
            "The config key `" ++ config_keys.animation ++ "` selects the animation. " ++
            "The default animation `chomp` is a small arcade game on the frame. " ++
            "A chomper eats the bottom edge. " ++
            "Each lap can hold a random event. " ++
            "A ghost that catches the chomper removes a level. " ++
            "The level does not go below 1. " ++
            "A slot jackpot adds a level. " ++
            "The game continues across turns. " ++
            "A start of Drinky and a clear of the conversation start a new game. " ++
            "Unlike the other animations, it does not show stalled turns. " ++
            "The animations `orbit` and `sweep` move a heavy segment. " ++
            "An orbit segment circles the frame. " ++
            "A sweep segment crosses the top edge, then the bottom edge. " ++
            "In a turn, the segment grows when the turn reports no new data for " ++
            "0.5 seconds. A running timer does not count as new data. " ++
            "The output of a running bash command and each report of a subagent " ++
            "count as new data. The silence of the work row uses the same new data. " ++
            "The segment stops at the width of one frame edge. " ++
            "New data gives it its normal length again. " ++
            "The segment uses the cyan color of the terminal palette.\n",
    );
}

fn writeSubagents(writer: *std.Io.Writer) !void {
    try writer.print(
        \\
        \\## Subagents
        \\
        \\The `subagent` tool starts a subagent. A subagent is a second Drinky agent that answers
        \\one prompt in its own conversation, for example a review of your work.
        \\
        \\- The tool takes a `prompt`. The optional `model` takes an `account/model` value, and the
        \\  optional `effort` takes {[levels]s}. Without them, the subagent uses the model and the
        \\  effort of this session.
        \\- Each `bash` command gets `{[model_variable]s}` with the `account/model` value of this
        \\  session. It also gets `{[effort_variable]s}` with the effort level that the user chose.
        \\  Both follow `/model` and `/effort`.
        \\- The subagent sees no part of this conversation, so the prompt must hold the whole task.
        \\- The subagent uses the config file, the instruction files, the skills, and the tools of a
        \\  session, but it has no `subagent` tool. It saves no choice and signs in to no account.
        \\- The skill list of a subagent leaves out each skill that sets `drinky-run: hidden` in the
        \\  block map of its `metadata`.
        \\- A subagent drops the start reports of a session, such as an unknown config key or an
        \\  instruction file that Drinky cannot read.
        \\- The tool starts the executable file of this Drinky with `drinky run`, not a `drinky`
        \\  from `PATH`. When Drinky cannot find the path of its executable, it offers no
        \\  `subagent` tool.
        \\- The call has no time limit. The limits of the subagent stop each of its tool calls and
        \\  model requests. Esc cancels the whole turn, as during a `bash` call.
        \\- Subagent calls run one at a time, because a subagent can change files.
        \\- While the call runs, the work row shows the phase of the subagent, for example
        \\  `Work: subagent bash $ zig build test`. The phase is `starting`, `waiting`, `thinking`,
        \\  `writing`, `retrying`, or the names of the running tools of the subagent. Each report of
        \\  the subagent is new data for the animation and the silence of the work row.
        \\- The result holds the head of the final reply, within 2000 lines and 50 KiB. A cut reply
        \\  states the cut. When the subagent fails or stops at a limit, the result adds the
        \\  failure after the reply text.
        \\- After a cancel, the result also names the last phase of the subagent and its time. A
        \\  resume after a restart ends the call as canceled without the phase.
        \\- The available costs of a subagent go into the session total. Each model attempt reports
        \\  its cost when it ends, including a failed attempt with usage. A subagent uses its own
        \\  model prices unless the provider reports a charge. A subagent adds no summary to the
        \\  transcript.
        \\- Under `/verbose`, the result row shows the time, the model, and the effort of the
        \\  subagent. The complete prompt follows below the metadata.
        \\
    , .{
        .levels = application.support.effort_levels,
        .model_variable = application.support.environment.model,
        .effort_variable = application.support.environment.effort,
    });
}

const tool_processes =
    \\
    \\## Tool processes
    \\
    \\- A `bash` call ends when its command ends and every process closes the output of the
    \\  call. A background process that keeps that output open holds the call.
    \\- The time limit, the output limit, and a cancel stop every process that Drinky finds in
    \\  the process tree of a `bash` command. A cancel also stops the process tree of a
    \\  subagent. This also covers a process in another process group. A process that leaves
    \\  the process tree before the stop can escape, for example a daemon.
    \\- On SIGHUP and SIGTERM, Drinky stops every process that it finds in the process tree of
    \\  each running command and subagent. A signal that the parent process ignores stays
    \\  ignored, for example SIGHUP under `nohup`.
    \\
;

fn writeHeadless(writer: *std.Io.Writer) !void {
    try writer.print(
        \\
        \\## Headless mode
        \\
        \\The command `drinky run` answers one prompt without a terminal. It is not a slash command.
        \\The `subagent` tool starts it.
        \\
        \\- A run reads the prompt from stdin and writes the text of its final reply to stdout.
        \\- The `--model` flag and the `--effort` flag are required.
        \\- The `--model` flag takes an `account/model` value. The command `drinky models` lists
        \\  the values of each signed-in account with a saved model list. The user fetches a list
        \\  with `/model`.
        \\- The `--effort` flag takes {[levels]s}. Drinky uses the nearest
        \\  level that the model takes.
        \\- A failure of the run goes to stderr, and the exit code is then 1. A run that stops at
        \\  a limit also fails, but its last reply text still reaches stdout.
        \\- Each `bash` command gets `{[bash_variable]s}`. Drinky refuses to start a run where that
        \\  variable is set, so a subagent always starts through the `subagent` tool.
        \\- A run sets `{[nested_variable]s}` for its commands. Drinky refuses to start a run where
        \\  that variable is set, so a run cannot start another run.
        \\
    , .{
        .levels = application.support.effort_levels,
        .bash_variable = application.support.environment.bash,
        .nested_variable = application.reference.nested,
    });
}

fn writeAccess(writer: *std.Io.Writer) std.Io.Writer.Error!void {
    try writer.print(
        \\
        \\## MCP access
        \\
        \\`/mcp` turns MCP access to this instance on or off. The command works while a turn runs
        \\and changes no conversation. While access is on, the status line shows `MCP: on` before
        \\the model. Each start of access gives the instance a new id, so the end of access revokes
        \\every id that a client knows. Accepted work continues after the end.
        \\
        \\Access starts off by default. The config key `{[mcp_access]s}` can turn it on at
        \\startup. A successful start shows no notice. When access cannot start, the transcript
        \\shows the failure. `/mcp` changes no config file.
        \\
        \\The command `drinky mcp` starts an MCP server on stdin and stdout for a client such as
        \\Codex. It speaks the MCP protocol version 2026-07-28 alone. The server finds each instance
        \\with MCP access, so the client needs one entry for all instances.
        \\
        \\A client can read the state and the prompts. It can send a message, load a skill, cancel
        \\work, and try a failed turn again. It can also clear the conversation, fetch a model
        \\list, and select a saved model and the effort. The terminal shows a notice when a client
        \\clears the conversation. A client cannot rewind the conversation or remove a turn. It
        \\cannot write, apply, or delete a gist, and it cannot sign in or out. A remote request
        \\that changes the instance fails while the terminal shows a picker, a page, or a sign-in.
        \\
        \\MCP access lets another agent submit work to this agent. Drinky has no permission gate, so
        \\access is as powerful as the terminal.
        \\
    , .{ .mcp_access = config_keys.mcp_access });
}

fn writeResume(writer: *std.Io.Writer) std.Io.Writer.Error!void {
    try writer.writeAll(
        \\
        \\## Program resume
        \\
        \\A terminal that sets `OSC7577_TOKEN` can start Drinky again after a restart, for example
        \\after a reboot. The Program Resume Protocol (OSC 7577) defines the token and the report.
        \\
        \\- With the token, Drinky saves the session in a file in `~/.drinky/sessions/`. Only the
        \\  owner can read the files. Drinky creates a missing directory with access for the owner
        \\  only.
        \\- At startup, Drinky reports the command `<executable> --resume <file>` and the working
        \\  directory to the terminal. The executable is the absolute path of the running program.
        \\  When Drinky has no session file, it tells the terminal to forget the command. When it
        \\  cannot find its executable, it shows a warning and reports no command. Without
        \\  `--resume`, it then saves no session.
        \\- The file holds the model conversation, the transcript, the `/rewind` prompts, the
        \\  waiting messages, and the draft. It also holds the account, the model, the effort, the
        \\  cost, the context tokens, the `/verbose` value, and the MCP access.
        \\- Drinky saves the file after each reply, each tool call, and each change through a
        \\  command. It saves the draft one second after the last key press. The file holds no
        \\  reply that streams.
        \\- The file exists only while the session holds work: a conversation, a draft, or a waiting
        \\  message. `/new` and a clear through MCP delete it when no draft stays. A gist apply
        \\  replaces the old conversation in the file.
        \\- A quit with Ctrl+D or Ctrl+C deletes the file and tells the terminal to forget the
        \\  command. A signal or the loss of the terminal keeps both.
        \\- A resume clears the scrollback and paints the complete transcript again. The transcript
        \\  then shows `Drinky resumed the session.` The waiting messages and the draft return to
        \\  the editor.
        \\- A turn that the restart stopped ends as `Failed turn`. Each unfinished tool call gets
        \\  the status `canceled`. Ctrl+N continues the work.
        \\- A resume uses the effort of the session. It also uses the account of the session while
        \\  the account is signed in. It uses the model of the session while the model list of the
        \\  account holds it. Otherwise it uses the saved model of that account. Without the
        \\  account, it uses the saved choices of the project. It does not change the saved choices.
        \\- Drinky reads only an unchanged file of its own format version. A checksum detects a
        \\  damaged or edited file. Drinky keeps a file that it cannot read, a file of another
        \\  version, and a file that another instance uses. It then starts a new session in a new
        \\  file and shows a warning.
        \\- A missing file starts an empty conversation and keeps the path. When its directory is
        \\  missing, Drinky starts a new session in a new file and shows a warning.
        \\- A failed save shows one warning. Drinky warns again only after a successful save.
        \\- Each start without `--resume` deletes the session files that are older than 30 days,
        \\  unless an instance uses them. A resume deletes no old session file, because the
        \\  terminal can resume other sessions at the same time.
        \\- Each `bash` command and the browser of a sign-in start without `OSC7577_TOKEN`.
        \\- Drinky saves no draft while a sign-in runs, because the editor then holds the callback
        \\  URL.
        \\- The command `drinky --resume <file>` also resumes a session file without the token.
        \\  Drinky then sends no report to the terminal.
        \\
    );
}

test "the native reference avoids shared text and preserves facts across allocation failures" {
    try std.testing.checkAllAllocationFailures(
        core.testing.no_resize_allocator,
        checkReference,
        .{},
    );
}

fn checkReference(gpa: std.mem.Allocator) !void {
    const text = try compose(gpa);
    defer gpa.free(text);
    try std.testing.expectEqual(@as(usize, 0), std.mem.count(
        u8,
        text,
        "Answer a question about Drinky from this document.",
    ));
    const commands = std.mem.find(u8, text, "## Commands").?;
    const keys = std.mem.find(u8, text, "## Key bindings").?;
    const preferences = std.mem.find(u8, text, "## Terminal preferences").?;
    const subagents = std.mem.find(u8, text, "## Subagents").?;
    const headless = std.mem.find(u8, text, "## Headless mode").?;
    const access = std.mem.find(u8, text, "## MCP access").?;
    const resume_index = std.mem.find(u8, text, "## Program resume").?;
    try std.testing.expect(commands < keys and keys < preferences and preferences < subagents);
    try std.testing.expect(subagents < headless and headless < access);
    try std.testing.expect(access < resume_index);
    const resume_text = text[resume_index..];
    try std.testing.expect(std.mem.find(u8, resume_text, "OSC7577_TOKEN") != null);
    try std.testing.expect(std.mem.find(u8, text[access..], "`drinky mcp`") != null);
    try std.testing.expect(std.mem.find(u8, text[access..], config_keys.mcp_access) != null);
    for (reference.summaries) |summary| {
        const row = try gpa.print("- `/{s}` — {s}.", .{ summary.name, summary.summary });
        defer gpa.free(row);
        try std.testing.expect(std.mem.find(u8, text[commands..keys], row) != null);
    }
    for (reference.key_hints) |hint|
        try std.testing.expect(std.mem.find(u8, text[keys..preferences], hint) != null);
    const repeat = try gpa.print("{d} milliseconds", .{reference.repeat_window_ms});
    defer gpa.free(repeat);
    try std.testing.expectEqual(@as(usize, 3), std.mem.count(u8, text[keys..preferences], repeat));
    for ([_][]const u8{
        config_keys.verbose,             config_keys.mcp_access,
        config_keys.window_pages,        config_keys.gauge_percent_warning,
        config_keys.gauge_percent_error, config_keys.animation,
    }) |key| try std.testing.expect(std.mem.find(u8, text[preferences..subagents], key) != null);
    for ([_][]const u8{
        application.support.effort_levels,      application.support.environment.model,
        application.support.environment.effort, "available costs",
        "no summary",
    }) |fact| try std.testing.expect(std.mem.find(u8, text[subagents..headless], fact) != null);
    for ([_][]const u8{
        application.support.effort_levels,    application.reference.nested,
        application.support.environment.bash,
    }) |fact| try std.testing.expect(std.mem.find(u8, text[headless..access], fact) != null);
}
