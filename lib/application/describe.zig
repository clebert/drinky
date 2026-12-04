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

const discovery =
    \\
    \\## Discovery
    \\
    \\Drinky discovers the files below at startup and at each clear of the conversation. It
    \\watches no directory. A new file, a changed skill name, and a changed skill description
    \\all wait for the next clear or start. An instruction file goes into the system prompt
    \\then, so an edit to one waits too. Drinky loads the body of a skill on demand, so an edit
    \\inside a `SKILL.md` body reaches the conversation that runs now.
    \\
    \\- Instructions: each exact-case `AGENTS.md` file from the Git root down to the working
    \\  directory, in that order. Outside a repository Drinky reads that one directory.
    \\- Skills: `~/.agents/skills/`, then `.agents/skills/` from the Git root down to the working
    \\  directory. Outside a repository Drinky looks in that one directory.
    \\- Drinky searches each skills directory at any depth for a `SKILL.md` file, and it follows a
    \\  directory symbolic link.
    \\- The front matter of a `SKILL.md` file carries a `name` and a `description`. Drinky
    \\  advertises both, and it loads the instructions on demand.
    \\- `disable-model-invocation: true` in the front matter keeps a skill out of the skill list
    \\  in the system prompt. An explicit skill invocation can still load it.
    \\- A `drinky-run: hidden` entry in the `metadata` map of the front matter keeps a skill out
    \\  of the skill list in the system prompt of a run. A session still lists it.
    \\- Drinky reads `metadata` only as a block map, with one indented `key: value` line for each
    \\  entry. Drinky ignores a value on the `metadata:` line itself and reports it.
    \\
;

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
    \\- A server model has a price of zero.
    \\- Each request names the effort. The `servers.<name>.efforts` keys map a level to the word
    \\  of the server. A chat template can refuse a word. For example, a llama.cpp template can
    \\  take only low, high, and xhigh.
    \\- The key check and the model fetch contact only the server, and never the public
    \\  metadata.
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
    \\- `auth.json` and `models.json` in `~/.drinky/`, so that a subagent can save a refreshed
    \\  sign-in and drop the models of a rejected account.
    \\- `config.json` in `~/.drinky/`, so that the agent can change the config file for the user.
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
    \\  effect at the next clear or start.
    \\- Only the user can change the sandbox file. The tools cannot write it, also inside a
    \\  writable directory.
    \\- `config.json` holds no writable directories.
    \\
, .{sandbox.writable_directories_max});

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
    try writer.writeAll(servers);
    try writer.writeAll(discovery);
    try writeSkillRules(writer);
    try writer.writeAll(sandbox_rules);
    try writeSystemHeaders(writer);
    try writer.writeAll(repository);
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

fn writeSkillRules(writer: *std.Io.Writer) !void {
    try writer.print(
        \\- Drinky skips and reports a `SKILL.md` file above the window of one `read` call. The
        \\  window is {d} lines or {d} KiB, so one call always holds a whole skill.
        \\- On a name clash a project skill wins over a user skill, and the closest copy wins over a
        \\  copy farther up.
        \\- The `user_instructions` key adds instruction files that no walk finds, and the
        \\  `required_skills` key pairs a path pattern with a skill.
        \\
    , .{ tools.read.lines_max, @divExact(tools.read.bytes_max, 1024) });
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
    try std.testing.expect(std.mem.find(u8, text, "- `anthropic-plan" ++ line) != null);
    try std.testing.expect(std.mem.find(u8, text, "- `anthropic-api" ++ line) != null);
    try std.testing.expect(std.mem.find(u8, text, "anthropic-api-key") == null);
    try std.testing.expect(std.mem.find(u8, text, "thinkingmachines") == null);
}
