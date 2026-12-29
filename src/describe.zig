const std = @import("std");
const application = @import("application");
const core = @import("core");
const command_line = @import("command_line.zig");
const program_resume = @import("program_resume.zig");
const reference = @import("reference.zig");

pub const terminal_instructions =
    "Drinky renders your answer as Markdown in a terminal, so keep it short.";
pub const isolated_instructions =
    "Drinky writes your final answer to stdout without a terminal. " ++
    "Write your answer as Markdown, and keep it short. " ++
    "No user can answer during the run.";
pub const run_instructions = isolated_instructions ++
    " State each assumption, each open decision, and each command that needs more access " ++
    "in the answer. State each problem with the task or the environment too. Examples are " ++
    "a missing file, a credential that fails, and a tool that fails without an error.";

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

const commands_tail = std.fmt.comptimePrint(
    \\
    \\Tab completes a unique command prefix. It adds no space and does not run the command.
    \\The draft must contain only `/` and a nonempty prefix. The caret must be at the end.
    \\Tab can complete `{[new]s}`, but Enter requires the full name.
    \\
    \\Enter accepts a unique prefix for other commands. Exact commands, aliases, and `/skill:name`
    \\take precedence. Drinky refuses unknown and ambiguous prefixes as unknown commands.
    \\
    \\A command refuses text after its name unless its row names trailing text. These commands
    \\also work while a turn runs: {[turn]s}. During a turn, the line `/` or `{[help]s}` lists the
    \\commands that work then. Prefix matching includes only commands available during a turn.
    \\Drinky refuses other commands during a turn. The draft stays in both cases.
    \\
    \\`{[raw]s}` lets the terminal wrap the source text of the transcript. In raw scrollback,
    \\`{[verbose]s}` also shows the thinking text and tool calls. Each toggle clears the terminal
    \\scrollback and repaints the transcript. Neither toggle changes the model conversation.
    \\
    \\`{[rewind]s}` drops the chosen turn and every later turn from the conversation. A message that
    \\joined a turn goes with that turn. The line of the chosen turn returns to the editor. Tool
    \\changes stay.
    \\
    \\`{[session]s}` records the resume command in the transcript, not in the model conversation.
    \\Drinky can reserve the path of the session file before it saves the file.
    \\
    \\The `{[skill]s}` picker omits skills with `user-invocable: false` in the front matter of
    \\`SKILL.md`. `/skill:name` still loads them, and `{[sources]s}` still lists them.
    \\
, .{
    .turn = reference.turnCommands("`"),
    .session = reference.line(.session),
    .skill = reference.line(.skill),
    .sources = reference.line(.sources),
    .raw = reference.line(.raw),
    .verbose = reference.line(.verbose),
    .help = reference.line(.help),
    .new = reference.line(.new),
    .rewind = reference.line(.rewind),
});

const keys_head =
    \\
    \\## Key bindings
    \\
    \\The intro shows these keys:
    \\
    \\
;

const keys_tail =
    \\
    \\Esc, Ctrl+C, and Ctrl+D end only the innermost step, page, sign-in, model fetch, or turn,
    \\and the draft stays. Ctrl+C first clears an editable draft. At the prompt, Ctrl+D or two
    \\quick consecutive presses of Ctrl+C quit Drinky. A quit discards the draft.
    \\Drinky ignores input that it reads during a quit attempt, even if the attempt fails.
    \\
    \\When a key press has another meaning, Drinky warns first, and a second press of the same key
    \\confirms. Examples are Ctrl+D with a draft at the prompt, Ctrl+D right after a Ctrl+D that
    \\ended a step, Esc with a draft during a turn, and the removal of a saved key. Drinky also
    \\warns before a rewind or a prompt removal drops a tool call that can change files.
    \\
    \\- During a sign-out, Esc and Ctrl+D stop only the remote revocation and keep the draft.
    \\  Ctrl+C stops the revocation when the editor is empty. Drinky still removes the local
    \\  credentials.
    \\- A cancel while tools run keeps the tool calls of the reply in the conversation. Each call
    \\  that did not complete gets the status `canceled`. A cancel while the model streams drops
    \\  each tool call of the unfinished reply.
    \\- Enter during a turn sends a waiting message. The turn adds it to the conversation when it
    \\  continues after tool calls or a loaded skill. A waiting message that did not join returns
    \\  to the editor at the end of the turn or at a cancel. Ctrl+N returns it at once.
    \\- When little context remains, Drinky sends the model the last known remaining token count.
    \\  An interactive turn can pause before tool calls. Ctrl+R runs the calls and prevents another
    \\  context pause in this turn. Ctrl+T drops the pending calls and requests a handoff to the
    \\  next agent. Drinky runs no tools for that reply. The conversation stays. Esc cancels the
    \\  turn. The context can overflow before the pause or during the handoff.
    \\- After a failed turn, Ctrl+N sends the conversation again, except after a failed handoff.
    \\  When the conversation ends with model text, the request also asks the model to continue
    \\  from the committed work.
    \\- After a canceled turn, Ctrl+N returns the last message that joined the turn to the editor.
    \\  If no message joined, Ctrl+N returns the original prompt. Drinky removes that prompt or
    \\  message and the rest of the turn from the conversation. Earlier work and tool changes stay.
    \\  A canceled retry offers no removal.
    \\- Ctrl+K stops only the `bash` command that Drinky shows. If the command is not visible or
    \\  already ended, Ctrl+K does nothing. After a stop, the model receives the output so far
    \\  and a note of the stop. The turn continues.
    \\
;

const sign_in = std.fmt.comptimePrint(
    \\
    \\## Sign-in
    \\
    \\`{[login]s}` lists the accounts. A login opens the sign-in page of the vendor in the browser.
    \\When the browser cannot reach Drinky after a callback login, the user pastes the callback URL
    \\into the editor and presses Enter. A device-code login shows the code instead.
    \\
    \\If an OAuth credential fails, retry to check for a replacement that another Drinky instance
    \\saved. If no saved credential works, use `{[logout]s}` and then `{[login]s}` to sign in
    \\again. Skip `{[logout]s}` if the account is already signed out.
    \\
    \\A pick of an account with a key opens the key step, and the editor holds the saved key.
    \\Enter saves a new or changed key after a successful check, and then opens the model step.
    \\During the check, the key is read-only. Esc, Ctrl+C, and Ctrl+D cancel only the check.
    \\Enter on an empty editor warns first and removes the saved key on the second press.
    \\
    \\A pick of `{[account]s}` lists the servers of `{[servers]s}` first. `{[logout]s}` and
    \\`{[model]s}` also list the servers that have a key.
    \\
, .{
    .login = reference.line(.login),
    .logout = reference.line(.logout),
    .model = reference.line(.model),
    .account = application.support.config.server_account,
    .servers = application.support.config.keyPath("servers"),
});

const subagents = blk: {
    var rows: []const u8 = "";
    for (std.enums.values(application.RunMode)) |mode| {
        rows = rows ++ "- `" ++ mode.toolName() ++ "` ";
        rows = rows ++ if (mode.flag()) |flag|
            "adds `" ++ flag ++ "` to the run.\n"
        else
            "starts the run without a mode flag.\n";
    }
    break :blk
    \\
    \\## Subagents
    \\
    \\Each subagent tool starts `drinky run` with the executable of this Drinky, not with a
    \\`drinky` from `PATH`. Drinky offers no subagent tool without that path.
    \\
    \\
    ++ rows ++
        \\- A subagent saves no choice and signs in to no account.
        \\- Esc cancels the turn and all its subagents. Ctrl+K stops only a running `bash` command.
        \\  The subagent continues.
        \\
    ;
};

const read_only_tools = blk: {
    var list: []const u8 = "";
    for (application.support.read_only_tool_names, 0..) |name, index| {
        if (index != 0) list = list ++ ", ";
        list = list ++ "`" ++ name ++ "`";
    }
    break :blk list;
};

const command_line_section = std.fmt.comptimePrint(
    \\
    \\## Command line
    \\
    \\- `drinky` starts Drinky in the terminal.
    \\- `drinky {[resume_flag]s} <file>` resumes a session file, also while `{[resume_key]s}` is off
    \\  or the terminal sets no `{[token]s}`.
    \\- `drinky {[draft_flag]s} <text>` starts Drinky in the terminal with an unsent draft.
    \\  Drinky keeps the text editable and sends or interprets it only after submission.
    \\- `drinky models` lists the `account/model` values of each signed-in account with a saved
    \\  model list. The user fetches a list with `{[model_command]s}`.
    \\- `drinky run --model <account/model> --effort <level> {[mode_flags]s}` answers one prompt
    \\  without a terminal. The `--model` and `--effort` flags are required.
    \\  With `--readonly`, the model can use only these tools: {[read_only_tools]s}.
    \\  With `--isolated`, the model has no tools.
    \\  A run can save a refreshed sign-in.
    \\  If the provider rejects a credential, the run keeps the saved model list.
    \\
    \\A run reads the prompt from stdin and writes the text of its final reply to stdout. The
    \\`--effort` flag takes {[levels]s}.
    \\Drinky uses the nearest level that the model takes. A failure goes to stderr, and the exit
    \\code is then 1. A run that stops at a limit also fails. Only text from the final round
    \\reaches stdout. If that round has no text, stdout stays empty.
    \\{[stop_signal]s} stops the running `bash` command of a standalone run.
    \\Drinky reserves `{[report_pipe]s}` and `{[stop_pipe]s}` for subagent reports and command
    \\stops. Do not set these variables.
    \\
    \\Each `bash` command gets these environment variables:
    \\
    \\- `{[model]s}`: the `account/model` value of the session. It follows `{[model_command]s}`.
    \\- `{[effort]s}`: the effort level that the user chose. It follows `{[effort_command]s}`.
    \\- `{[bash]s}`: Drinky refuses to start a run where it is set. Use one of the subagent
    \\  tools to start a subagent.
    \\- `{[nested]s}`: only a run sets it. Drinky refuses to start a run where it is set, so a run
    \\  cannot start another run.
    \\
    \\Each `bash` command and the browser of a sign-in start without `{[token]s}`.
    \\
    \\On {[termination_signals]s}, Drinky stops every process that it finds in the process tree
    \\of each command and subagent. A signal that the parent process ignores stays ignored, for
    \\example SIGHUP under `nohup`.
    \\
, .{
    .resume_flag = command_line.resume_flag,
    .draft_flag = command_line.draft_flag,
    .resume_key = application.support.config.keyPath("session.resume"),
    .token = program_resume.token_variable,
    .model_command = reference.line(.model),
    .effort_command = reference.line(.effort),
    .levels = application.support.effort_levels,
    .mode_flags = command_line.mode_flags,
    .read_only_tools = read_only_tools,
    .termination_signals = signals: {
        var names: []const u8 = "";
        for (reference.termination_signals, 0..) |signal, index| {
            if (index != 0) names = names ++ ", ";
            if (index + 1 == reference.termination_signals.len) names = names ++ "or ";
            names = names ++ "SIG" ++ @tagName(signal);
        }
        break :signals names;
    },
    .stop_signal = "SIG" ++ @tagName(application.support.stop_signal),
    .report_pipe = application.report_environment,
    .stop_pipe = application.support.stop_environment,
    .model = application.support.environment.model,
    .effort = application.support.environment.effort,
    .bash = application.support.environment.bash,
    .nested = application.reference.nested,
});

const program_resume_section = std.fmt.comptimePrint(
    \\
    \\## Program resume
    \\
    \\A terminal that sets `{[token]s}` can start Drinky again after a restart, for example after
    \\a reboot. The Program Resume Protocol (OSC 7577) defines the token and the report. The config
    \\key `{[resume_key]s}` turns the resume on. Rex sets the token in each pane, but it resumes
    \\Drinky only with a trust rule in its `init.lua`. The `command` list of the rule holds the
    \\absolute path of the executable, `"{[resume_flag]s}"`, and
    \\`rex.match.under("~/.drinky/sessions")`. Rex never matches a program name to a path.
    \\
    \\- With resume on and the token set, Drinky sends the terminal a report at startup.
    \\  Drinky sends another report when the session file path changes. The report gives the
    \\  command `<executable> {[resume_flag]s} <file>` and the working directory. The executable
    \\  is the absolute path of the running program. Without a session file, Drinky tells the
    \\  terminal to forget the command.
    \\- A quit with Ctrl+D or Ctrl+C tells the terminal to forget the command. A signal or the loss
    \\  of the terminal keeps the command.
    \\- A resume returns the conversation, the waiting messages, and the last saved draft. Drinky
    \\  saves the draft after a pause in typing, and not during a sign-in.
    \\- A turn that the restart stopped ends as a failed turn. Ctrl+N continues the work unless
    \\  the restart stopped a handoff.
    \\  A tool call can change files before Drinky saves its result. Drinky warns before a rewind
    \\  that drops a call with possible file changes.
    \\
, .{
    .token = program_resume.token_variable,
    .resume_key = application.support.config.keyPath("session.resume"),
    .resume_flag = command_line.resume_flag,
});

pub fn compose(gpa: std.mem.Allocator) error{OutOfMemory}![]u8 {
    var output: std.Io.Writer.Allocating = .init(gpa);
    errdefer output.deinit();
    write(&output.writer) catch return error.OutOfMemory;
    return output.toOwnedSlice();
}

fn write(writer: *std.Io.Writer) std.Io.Writer.Error!void {
    try writer.writeAll(head);
    for (reference.summaries) |summary| {
        try writer.print("- `/{s}` \u{2014} {s}.", .{ summary.name, summary.summary });
        if (summary.alias.len > 0)
            try writer.print(" The line `{s}` runs it too.", .{summary.alias});
        if (summary.tail.len > 0)
            try writer.print(" It takes {s} as trailing text.", .{summary.tail});
        try writer.writeByte('\n');
    }
    try writer.writeAll(commands_tail);
    try writer.writeAll(keys_head);
    for (reference.key_hints) |hint| try writer.print("- {s}\n", .{hint});
    try writer.writeAll(keys_tail);
    try writer.writeAll(sign_in);
    try writer.writeAll(subagents);
    try writer.writeAll(command_line_section);
    try writer.writeAll(program_resume_section);
}

test "the native reference lists each command and each intro key hint" {
    try std.testing.checkAllAllocationFailures(
        core.testing.no_resize_allocator,
        checkReference,
        .{},
    );
}

fn checkReference(gpa: std.mem.Allocator) !void {
    const text = try compose(gpa);
    defer gpa.free(text);
    const keys = std.mem.find(u8, text, "## Key bindings").?;
    for (reference.summaries) |summary| {
        const row = try gpa.print("- `/{s}` — {s}.", .{ summary.name, summary.summary });
        defer gpa.free(row);
        try std.testing.expect(std.mem.find(u8, text[0..keys], row) != null);
    }
    for (reference.key_hints) |hint| {
        const row = try gpa.print("- {s}\n", .{hint});
        defer gpa.free(row);
        try std.testing.expect(std.mem.find(u8, text[keys..], row) != null);
    }
    try std.testing.expect(std.mem.find(
        u8,
        text,
        "Tab completes a unique command prefix. It adds no space and does not run the command.",
    ) != null);
    try std.testing.expect(std.mem.find(
        u8,
        text,
        "Exact commands, aliases, and `/skill:name`",
    ) != null);
    try std.testing.expect(std.mem.find(
        u8,
        text,
        "Tab can complete `/new`, but Enter requires the full name.",
    ) != null);
    try std.testing.expect(std.mem.find(
        u8,
        text,
        "Drinky refuses unknown and ambiguous prefixes as unknown commands.",
    ) != null);
    try std.testing.expect(std.mem.find(
        u8,
        text,
        "Prefix matching includes only commands available during a turn.",
    ) != null);
}
