const std = @import("std");
const accounts = @import("accounts");
const core = @import("core");
const tools = @import("tools");
const Config = @import("Config.zig");
const sandbox = @import("sandbox.zig");

const Options = struct {
    config: *const Config,
    effort_default: core.Provider.Effort,
    frontend_reference: []const u8,
};

const head =
    "# Drinky\n\nDrinky is a coding agent. This document describes the harness.\n" ++
    "Answer a question about Drinky from this document.\n\n";

const discovery = std.fmt.comptimePrint(
    \\
    \\## Discovery
    \\
    \\Drinky discovers project instructions and skills at startup and at each clear of the
    \\conversation. An isolated run skips this discovery. Drinky watches no directory.
    \\Drinky reads new files and changes to instruction files or skill front matter at the
    \\next clear or start. Drinky loads the body of a skill on demand, so an edit inside a
    \\`SKILL.md` body reaches the conversation that runs now.
    \\
    \\- Instructions: each exact-case `AGENTS.md` file from the Git root down to the working
    \\  directory, in that order. Outside a repository Drinky reads that one directory.
    \\- Skills: `~/.agents/skills/`, then `.agents/skills/` from the Git root down to the working
    \\  directory. Outside a repository Drinky looks in that one directory.
    \\- Drinky searches each skills directory at any depth for a `SKILL.md` file, and it follows a
    \\  directory symbolic link.
    \\- The front matter of a `SKILL.md` file carries a `name` and a `description`. Drinky
    \\  advertises both, and it loads the instructions on demand.
    \\- `user-invocable` defaults to `true`. It does not affect the skill list in the system
    \\  prompt or the rules for required skills.
    \\- `disable-model-invocation: true` in the front matter keeps a skill out of the skill list
    \\  in the system prompt. An explicit skill invocation can still load it.
    \\- A `drinky-run: hidden` entry in the `metadata` map of the front matter keeps a skill out
    \\  of the skill list in the system prompt of a run. This entry has no effect in a session.
    \\- Drinky reads `metadata` only as a block map, with one indented `key: value` line for each
    \\  entry. Drinky ignores a value on the `metadata:` line itself and reports it.
    \\- Drinky skips and reports a `SKILL.md` file above the window of one `read` call. The
    \\  window is {d} lines or {d} KiB, so one call always holds a whole skill.
    \\- On a name clash a project skill wins over a user skill, and the closest copy wins over a
    \\  copy farther up.
    \\- The `user_instructions` key adds instruction files that no walk finds, and the
    \\  `required_skills` key pairs a path pattern with a skill.
    \\
, .{ tools.read.lines_max, @divExact(tools.read.bytes_max, 1024) });

const servers = std.fmt.comptimePrint(
    \\
    \\## Servers
    \\
    \\The `{[account]s}` account reaches the servers that the user runs, such as llama.cpp or
    \\oMLX, on localhost or at any other address. Each entry of `{[servers]s}` names one server.
    \\
    \\- Each server must serve the OpenAI Responses API at the path `responses` below its base
    \\  URL. It must list its models in the OpenAI format at the path `models`. Drinky supports
    \\  no other API for a server.
    \\- Without an entry in `{[servers]s}`, Drinky refuses the account.
    \\- Each server takes its own key. A server without authentication takes any text as its
    \\  key. The account is signed in while one server has a key.
    \\- A model of a server reads `{[account]s}/<server>/<model>`. A request names the model
    \\  without the server name.
    \\- The model list of a server holds each model that the server lists, and each alias in the
    \\  `alias` or `aliases` field of its row. A request names the alias. When the server answers
    \\  with the model of the row, Drinky reports no model substitution.
    \\- Drinky skips a model name with a character other than a letter, a digit, or one of
    \\  `-._~:/`. It also skips a name that is longer than {[name_max]d} bytes together with the
    \\  server name. llama.cpp names a model by its file path unless `--alias` names it.
    \\- Drinky reads the context window from `max_model_len`, `context_length`, or `meta.n_ctx`
    \\  in the model list.
    \\- A server offers only the saved model list of its current base URL. After a change of
    \\  `{[base_url]s}`, the user fetches the list of that server again.
    \\- Each request names the effort. The `servers.<name>.efforts` keys map a level to the word
    \\  of the server. A chat template can refuse a word. For example, a llama.cpp template can
    \\  take only low, high, and xhigh.
    \\- The key check and the model fetch contact only the server, and never models.dev.
    \\
, .{
    .account = Config.server_account,
    .servers = Config.keyPath("servers"),
    .base_url = Config.keyPath("servers.<name>.base_url"),
    .name_max = accounts.Model.name_bytes_max,
});

const sandbox_rules = std.fmt.comptimePrint(
    \\
    \\## Sandbox
    \\
    \\On macOS, Drinky starts each command of the `bash` tool and each subagent through
    \\`/usr/bin/sandbox-exec`. The `write` and `edit` tools check the same rules. A tool can write
    \\only to these places:
    \\
    \\- The Git root, or the working directory outside a repository.
    \\- The Git directory of the root, also when it is outside the root, such as the shared
    \\  directory of a worktree.
    \\- The temporary directory in `TMPDIR` and `/tmp`.
    \\- The cache directory of the user below `/var/folders/`. Clang and Swift keep their module
    \\  caches there.
    \\- `~/.cache/zig` and `~/.npm`.
    \\- The directories in the sandbox file `~/.drinky/sandbox.json`.
    \\- `auth.json`, `models.json`, and their lock files in `~/.drinky/`.
    \\- `config.json` in `~/.drinky/`, so that the agent can change the config file for the user.
    \\
    \\Each subagent can also write its own session file, lock file, and temporary file.
    \\Its `bash` commands have the same access. Drinky reserves `{s}` for the random file name
    \\in the subagent sandbox. Do not set this variable.
    \\
    \\A command fails with `Operation not permitted` when it writes elsewhere, and the `write` and
    \\`edit` tools refuse such a path. Reads and the network stay open. Programs with the setuid
    \\bit, such as `ps` and `sudo`, do not start. A program that starts its own sandbox fails, so
    \\`swift build` needs `--disable-sandbox`. Drinky starts no second sandbox when it already runs
    \\in one, such as in a subagent. Its commands then stay in the outer sandbox. The
    \\sandbox guards against mistakes of the agent, not against a hostile agent. On other systems,
    \\Drinky runs the tools without a sandbox and does not read the sandbox file. For protection
    \\against a hostile agent or an untrusted repository, run Drinky in a container or a virtual
    \\machine.
    \\
    \\The `writable_directories` key of the sandbox file adds writable directories:
    \\
    \\```json
    \\{{ "writable_directories": ["~/.cargo", "~/go", "~/Library/Caches/go-build"] }}
    \\```
    \\
    \\- An entry is an absolute path or starts with `~/`.
    \\- Drinky resolves symbolic links. An entry can name a directory that does not exist yet.
    \\- Drinky reads at most {d} entries.
    \\- Drinky skips an invalid entry and reports each problem of the file. An unreadable file
    \\  adds no directory.
    \\- Drinky reads the file at startup and at each clear of the conversation, so a change takes
    \\  effect at the next clear or start. An isolated run does not read the file.
    \\- Only the user can change the sandbox file. The tools cannot write it, also inside a
    \\  writable directory.
    \\- `config.json` holds no writable directories.
    \\
, .{ tools.Sandbox.RunFiles.environment, sandbox.writable_directories_max });

const accounts_head =
    \\
    \\## Accounts
    \\
    \\The key account of a provider takes the models.dev identifier of the provider, as in
    \\`anthropic`, and bills per token. A login account adds its route or its product to that
    \\identifier, as in `openai-codex` or `anthropic-claude`. A consumer subscription, such as
    \\Claude Pro, ChatGPT, or SuperGrok, signs in through a login account. The `anthropic-console`
    \\login bills per token. The `server` account reaches the servers of the config. A model under
    \\an account reads `<account>/<model>`. Each account signs in through one method:
    \\
    \\
;

const accounts_tail =
    \\
    \\Drinky saves the tokens of each login and each key in `~/.drinky/auth.json`. No account reads
    \\a credential from the environment. Drinky ignores an entry under an unknown account identifier
    \\and keeps it. A sign-out removes the credentials of the account or server. Drinky then tries
    \\to remove its saved model list from `models.json`. If that fails, Drinky does not restore
    \\the credentials.
    \\
    \\The `openai-chatgpt` account uses the ChatGPT plan through the OpenAI API. A replacement
    \\login in `auth.json` can belong to a different user or workspace. An ordinary request
    \\can use that login when the current access token expires. A retry, a resumed session,
    \\or a subagent can also use it.
    \\
    \\Drinky saves the host ID in `auth.json` before it opens the browser. A sign-out keeps
    \\the host ID.
    \\
    \\Logins with the same issued client ID and verified subject share a registration.
    \\When you sign out, Drinky tries to revoke the latest saved refresh token for that
    \\registration, even after reauthorization. Drinky then removes the local registration
    \\even if revocation fails. If Drinky cannot confirm revocation, you can disconnect
    \\Drinky in ChatGPT Settings.
    \\
    \\If `auth.json` no longer holds that registration, Drinky releases only the copy in
    \\this instance. The same rule applies if the saved refresh token changes during revocation.
    \\In both cases, Drinky leaves `auth.json` and the saved model list unchanged.
    \\
    \\If Drinky gets an error when it loads the credential of the saved account at startup, it keeps
    \\the saved choice. Drinky selects no other account.
    \\
    \\Drinky must save a login with a refresh token before it can use the credential. If the
    \\credential becomes unusable, Drinky stops the turn or model fetch. It keeps the account,
    \\model, saved credential, and saved model list. If `auth.json` exists, it must contain a valid
    \\JSON object that Drinky can read and write.
    \\
    \\If the provider replaces a refresh token and Drinky cannot save the new credential, Drinky
    \\discards the new credential. The old refresh token can be invalid. Even after a file system
    \\repair, you must sign in again if no saved credential works.
    \\
    \\Drinky checks a new key with the provider before it saves the key. A saved key that the
    \\provider later rejects stays saved until a replacement or a sign-out.
    \\
;

const files_head =
    \\
    \\## Files
    \\
    \\Drinky keeps its files in `~/.drinky/`:
    \\
    \\
;

const files_tail =
    \\- `sessions/`: The session files.
    \\
    \\The saved output of a cut `bash` command is in an owner-only file. The file is in `TMPDIR`
    \\when that path is absolute, and otherwise in `/tmp`.
    \\Drinky also reads the instruction files and the skills of the Discovery section.
    \\
;

const session_files = std.fmt.comptimePrint(
    \\
    \\## Session files
    \\
    \\A session file in `~/.drinky/sessions/` holds one session. Only the owner can read a session
    \\file. Drinky creates a missing directory with access for the owner only.
    \\
    \\- The file holds the model conversation, the transcript, the prompts of the turns, the waiting
    \\  messages, and the draft. It also holds the account, the selected server, the model, the
    \\  effort, the context tokens, and the detail and raw text preferences.
    \\- Drinky saves the file after each reply, each tool call, and each change through a command.
    \\  The file holds no reply that streams.
    \\- With a session file, Drinky saves each pending call before it can change files. If the save
    \\  fails, Drinky skips the call and reports the failure to the model.
    \\- The file exists only while the session holds work: a conversation, a draft, or a waiting
    \\  message. Without `{[retain]s}`, a quit deletes the file. A signal or the loss of the
    \\  terminal keeps it.
    \\- With `{[retain]s}`, Drinky omits the draft from the file of the original conversation.
    \\  A clear or a rewind starts a new file. After a rewind, the new file keeps the turns
    \\  before the chosen turn.
    \\- A clear, a rewind, a prompt removal, or a quit can require a session file change.
    \\  If Drinky cannot save or delete the file, it refuses the action. The conversation and
    \\  the draft stay. Retry the action after storage recovers.
    \\- Each run reads `{[retain]s}` at startup. A subagent can save its own file even if the
    \\  parent saves none. A resume of a read-only or isolated run starts an interactive
    \\  session with the usual tools.
    \\- An instance locks its file through a lock file with the suffix `.lock`. When it closes the
    \\  session, it removes only its own lock file. An interactive session uses a new random name
    \\  for the temporary file at each save. A run uses one random name for all its saves.
    \\- Drinky keeps the result of a manual or automatic resume out of the transcript.
    \\  If the file is missing, locked, unreadable, damaged, edited, or incompatible, Drinky
    \\  starts a new session. It does not create or replace the requested file. If the config
    \\  calls for a session file, Drinky uses a new path.
    \\- A resume uses the account, the model, and the effort of the session while they are still
    \\  available. It keeps the selected server even without a model. It does not change the saved
    \\  choices.
    \\
, .{ .retain = Config.keyPath("session.retain") });

const tool_processes =
    \\
    \\## Tool processes
    \\
    \\- Drinky waits until the `bash` command ends and every process closes the combined output. A
    \\  background process that keeps the output open holds the call.
    \\- The time limit, the output limit, a stop for the user, and a cancel stop every process that
    \\  Drinky finds in the process tree of a `bash` command. This also covers a process in another
    \\  process group. A cancel also stops the process tree of a subagent.
    \\- A process that leaves the process tree before the stop can escape, for example a daemon.
    \\  When such a process keeps the output open, the call ends only at its time limit or at a
    \\  cancel.
    \\
;

const repository =
    \\
    \\## Repository
    \\
    \\The source of Drinky is at https://github.com/clebert/drinky. Read the source for a question
    \\that this document does not answer.
    \\
;

pub fn compose(gpa: std.mem.Allocator, options: *const Options) error{OutOfMemory}![]u8 {
    const configuration = try options.config.document(gpa, options.effort_default);
    defer gpa.free(configuration);
    var output: std.Io.Writer.Allocating = .init(gpa);
    errdefer output.deinit();
    write(&output.writer, options, configuration) catch return error.OutOfMemory;
    return output.toOwnedSlice();
}

fn write(
    writer: *std.Io.Writer,
    options: *const Options,
    configuration: []const u8,
) std.Io.Writer.Error!void {
    try writer.writeAll(head);
    try writer.writeAll(std.mem.trimEnd(u8, options.frontend_reference, "\r\n"));
    try writer.writeAll("\n\n");
    try writer.writeAll(configuration);
    try writeAccounts(writer);
    try writer.writeAll(servers);
    try writeFiles(writer);
    try writer.writeAll(session_files);
    try writer.writeAll(tool_processes);
    try writer.writeAll(discovery);
    try writer.writeAll(sandbox_rules);
    try writeSystemHeaders(writer);
    try writer.writeAll(repository);
}

fn writeAccounts(writer: *std.Io.Writer) !void {
    try writer.writeAll(accounts_head);
    for (&accounts.Account.table) |*account| {
        const method = switch (account.credential) {
            .login => "an OAuth login in the browser",
            .key => "a key that the user enters",
        };
        try writer.print("- `{s}`: {s}.\n", .{ account.id, method });
    }
    try writer.writeAll(accounts_tail);
}

fn writeFiles(writer: *std.Io.Writer) !void {
    try writer.writeAll(files_head);
    for (std.enums.values(accounts.json_store.Name)) |name| {
        const purpose: []const u8, const saved: bool = switch (name) {
            .auth => .{
                "The account credentials and the host ID for `openai-chatgpt`.",
                true,
            },
            .config => .{ "The config file.", false },
            .metadata => .{
                "The models.dev facts of the models, such as context windows, under the " ++
                    "models.dev identifier of each provider.",
                true,
            },
            .models => .{ "The saved model list of each account and each server.", true },
            .sandbox => .{ "The sandbox file with the writable directories.", false },
            .state => .{
                "The saved choices of each project: the account, the model of each account, " ++
                    "and the effort.",
                true,
            },
        };
        const file_name = accounts.json_store.fileName(name);
        try writer.print("- `{s}`: {s}", .{ file_name, purpose });
        if (saved)
            try writer.print(" Drinky saves it under the lock file `{s}.lock`.", .{file_name});
        if (name == .auth) try writer.print(
            " Drinky uses `{s}.<account>.lock` to refresh one login at a time for that account." ++
                " A sign-out of `openai-chatgpt` uses the same lock.",
            .{file_name},
        );
        try writer.writeByte('\n');
    }
    try writer.writeAll(files_tail);
}

fn writeSystemHeaders(writer: *std.Io.Writer) !void {
    try writer.writeAll(
        \\
        \\## Fixed system block
        \\
        \\Each request of the accounts below starts with a fixed system block before the system
        \\prompt:
        \\
        \\
    );
    for (&accounts.Account.table) |*account| {
        const header = account.systemHeader() orelse continue;
        try writer.print("- `{s}`: `{s}`\n", .{ account.id, header });
    }
    try writer.writeAll(
        \\
        \\These accounts sign in through the OAuth app of Claude Code. Drinky sends the block of the
        \\Claude Code client, because these credentials reach every model only with it. Anthropic
        \\does not document this behavior, so it can change. The model reads the block too. The
        \\system prompt after it names Drinky as the harness. The other accounts send no such block.
        \\
    );
}

test "the shared reference separates frontend text from config and preserves discovery facts" {
    const gpa = std.testing.allocator;
    var config: Config = .{
        .path = try gpa.dupe(u8, "/unused/config.json"),
        .user_instructions = .init(gpa, .user),
    };
    defer config.deinit(gpa);
    const text = try compose(gpa, &.{
        .config = &config,
        .effort_default = .xhigh,
        .frontend_reference = "## Client controls\n\nClient-specific controls.\n",
    });
    defer gpa.free(text);
    const frontend = std.mem.find(u8, text, "## Client controls").?;
    const configuration = std.mem.find(u8, text, "## Config file").?;
    try std.testing.expectEqualStrings(".\n\n", text[configuration - 3 .. configuration]);
    const discovery_index = std.mem.find(u8, text, "## Discovery").?;
    const repository_index = std.mem.find(u8, text, "## Repository").?;
    try std.testing.expect(frontend < configuration);
    try std.testing.expect(configuration < discovery_index and discovery_index < repository_index);
    try std.testing.expect(std.mem.find(u8, text, config.path) != null);
    const window = try gpa.print("{d} lines or {d} KiB", .{
        tools.read.lines_max, @divExact(tools.read.bytes_max, 1024),
    });
    defer gpa.free(window);
    const discovery_text = text[discovery_index..repository_index];
    try std.testing.expect(std.mem.find(u8, discovery_text, window) != null);
}

test "the fixed system block section names each account that sends the block" {
    const gpa = std.testing.allocator;
    var output: std.Io.Writer.Allocating = .init(gpa);
    defer output.deinit();
    try writeSystemHeaders(&output.writer);
    const text = output.written();
    const line = "`: `You are Claude Code, Anthropic's official CLI for Claude.`\n";
    try std.testing.expect(std.mem.find(u8, text, "- `anthropic-claude" ++ line) != null);
    try std.testing.expect(std.mem.find(u8, text, "- `anthropic-console" ++ line) != null);
    try std.testing.expect(std.mem.find(u8, text, "- `anthropic`") == null);
    try std.testing.expect(std.mem.find(u8, text, "thinkingmachines") == null);
}

test "the account section names the sign-in method of each account" {
    const gpa = std.testing.allocator;
    var output: std.Io.Writer.Allocating = .init(gpa);
    defer output.deinit();
    try writeAccounts(&output.writer);
    const text = output.written();
    const rows = [_][]const u8{
        "- `anthropic-claude`: an OAuth login in the browser.\n",
        "- `openai-chatgpt`: an OAuth login in the browser.\n",
        "- `openai`: a key that the user enters.\n",
        "- `server`: a key that the user enters.\n",
    };
    for (rows) |row| try std.testing.expect(std.mem.find(u8, text, row) != null);
}
