const std = @import("std");

const accounts = @import("accounts");
const core = @import("core");
const providers = @import("providers");
const tools = @import("tools");

const discovery = @import("discovery/root.zig");
const Settings = @import("Settings.zig");
const Reports = @import("Reports.zig");
const testing = @import("testing.zig");

const Config = @This();

path: []const u8,
timeouts: accounts.Registry.Timeouts = accounts.Registry.timeouts_default,
servers: []const accounts.Servers.Server = &.{},
retry: core.Retry = .{},
bash: tools.Context.Bash = .{},
window_pages: usize = Settings.window_pages_default,
verbose: bool = (Settings{}).verbose,
mcp_access: bool = (Settings{}).mcp_access,
gauge: Settings.Gauge = .{},
animation: Settings.Animation = (Settings{}).animation,
session_resume: bool = (File.Session{}).@"resume",
session_retain: bool = (File.Session{}).retain,
session_retention_days: usize = session_retention_days_default,
effort_default: ?core.Provider.Effort = null,
user_instructions: discovery.instructions.Result,
required_skills: []const RequiredSkill = &.{},
effort_dropped: ?[]const u8 = null,
animation_dropped: ?[]const u8 = null,
bash_timeout_ms_dropped: ?u64 = null,
window_pages_dropped: ?usize = null,
gauge_dropped: ?Settings.Gauge = null,
session_retention_days_dropped: ?usize = null,
unknown_keys: []const []const u8 = &.{},
unknown_keys_omitted: bool = false,
load_error: ?LoadError = null,

pub const RequiredSkill = struct {
    glob: []const u8,
    skill: []const u8,
};

pub const ReportOptions = struct {
    effort: core.Provider.Effort,
    required_capped: bool,
};

const LoadError = std.Io.Dir.ReadFileAllocError || std.json.ParseError(std.json.Scanner) ||
    @typeInfo(@typeInfo(@TypeOf(discovery.instructions.load)).@"fn".return_type.?)
        .error_union.error_set;

const File = struct {
    user_instructions: []const File.UserInstruction = &.{},
    required_skills: []const File.RequiredSkill = &.{},
    request: Request = .{},
    bash: Bash = .{},
    interface: Interface = .{},
    session: Session = .{},
    servers: Servers = .{},
    default_effort: ?JsonString = null,

    const JsonString = struct {
        value: []const u8,

        pub fn jsonParseFromValue(
            allocator: std.mem.Allocator,
            source: std.json.Value,
            options: std.json.ParseOptions,
        ) !JsonString {
            _ = options;
            return switch (source) {
                .string => |value| .{ .value = try allocator.dupe(u8, value) },
                else => error.UnexpectedToken,
            };
        }
    };

    const UserInstruction = struct {
        path: JsonString,
    };

    const RequiredSkill = struct {
        glob: JsonString,
        skill: JsonString,
    };

    const Request = Section(request_fields);

    const Bash = struct {
        output_lines_max: usize = bash_default.lines_max,
        output_bytes_max: usize = bash_default.bytes_max,
        timeout_ms: u64 = bash_default.timeout_ms,
    };

    const Interface = struct {
        window_pages: usize = Settings.window_pages_default,
        verbose: bool = (Settings{}).verbose,
        mcp_access: bool = (Settings{}).mcp_access,
        gauge_percent_warning: f64 = gauge_default.percent_warning,
        gauge_percent_error: f64 = gauge_default.percent_error,
        animation: JsonString = .{ .value = @tagName((Settings{}).animation) },
    };

    const Session = struct {
        @"resume": bool = false,
        retain: bool = false,
        retention_days: usize = session_retention_days_default,
    };

    const Servers = struct {
        entries: []const Named = &.{},

        const Entry = struct {
            base_url: JsonString,
            efforts: Efforts = .{},
        };

        const Named = struct { name: []const u8, entry: Entry };

        pub fn jsonParseFromValue(
            allocator: std.mem.Allocator,
            source: std.json.Value,
            options: std.json.ParseOptions,
        ) !Servers {
            const object = switch (source) {
                .object => |object| object,
                else => return error.UnexpectedToken,
            };
            var named: std.ArrayList(Named) = .empty;
            for (object.keys(), object.values()) |name, value| {
                if (!accounts.Servers.validName(name)) continue;
                const entry = try std.json.innerParseFromValue(Entry, allocator, value, options);
                if (std.mem.trimEnd(u8, entry.base_url.value, "/").len == 0)
                    return error.MissingField;
                try named.append(allocator, .{
                    .name = try allocator.dupe(u8, name),
                    .entry = entry,
                });
            }
            return .{ .entries = try named.toOwnedSlice(allocator) };
        }
    };

    const Efforts = Section(effort_fields);
};

const DataOptions = struct {
    directory: []const u8,
    path: []const u8,
    data: []const u8,
};

const SectionField = struct {
    name: [:0]const u8,
    type: type,
    default_value_ptr: *const anyopaque,
};

const transport_timeouts_default: providers.Transport.Timeouts = .{};
const retry_default: core.Retry = .{};
const bash_default: tools.Context.Bash = .{};
const gauge_default: Settings.Gauge = .{};
const session_retention_days_default: usize = 7;
const session_retention_days_min: usize = 1;
const session_retention_days_max: usize = 365;

const unknown_keys_max = 16;

const vendors = std.enums.values(accounts.Account.Vendor);
const efforts = std.enums.values(core.Provider.Effort);

const effort_fields: []const SectionField = fields: {
    var list: []const SectionField = &.{};
    for (efforts) |level| {
        list = list ++ [_]SectionField{sectionField(?File.JsonString, @tagName(level), null)};
    }
    break :fields list;
};

pub const server_account = accounts.Account.table[accounts.Account.server_row].id;

const request_fields: []const SectionField = fields: {
    var list: []const SectionField = &.{
        sectionField(u64, "connect_timeout_ms", transport_timeouts_default.connect_ms),
    };
    for (vendors) |vendor| {
        const idle_ms = accounts.Registry.waits.get(vendor).idle_ms;
        list = list ++ [_]SectionField{sectionField(u64, idleName(vendor), idle_ms)};
    }
    break :fields list ++ [_]SectionField{
        sectionField(u32, "attempts_max", retry_default.attempts_max),
        sectionField(u64, "delay_ms_initial", retry_default.backoff.delay_ms_initial),
        sectionField(u64, "delay_ms_max", retry_default.backoff.delay_ms_max),
    };
};

const Key = struct {
    path: []const u8,
    description: []const u8,
};

const vendor_keys: []const Key = keys: {
    var list: []const Key = &.{};
    for (vendors) |vendor| {
        list = list ++ [_]Key{.{
            .path = "request." ++ idleName(vendor),
            .description = "The time that Drinky waits between two streamed " ++
                vendor.label() ++ " events. " ++ accounts.Registry.waits.get(vendor).idle_note,
        }};
    }
    break :keys list;
};

const effort_keys: []const Key = keys: {
    var list: []const Key = &.{};
    for (efforts) |level| {
        list = list ++ [_]Key{.{
            .path = "servers.<name>.efforts." ++ @tagName(level),
            .description = "The word that Drinky sends to the server for the effort level " ++
                @tagName(level) ++ ". Once one level has a word, the models of the server " ++
                "offer only the levels with a word. Drinky then folds every other level onto " ++
                "the nearest one.",
        }};
    }
    break :keys list;
};

const keys = [_]Key{
    .{
        .path = "user_instructions",
        .description = std.fmt.comptimePrint(
            "The instruction files that Drinky loads into every system prompt, in this order. " ++
                "Drinky loads at most {d} files, {d} KiB in total, and {d} KiB from one file.",
            .{
                discovery.instructions.files_max,
                discovery.instructions.source_kibibytes_max,
                discovery.instructions.file_kibibytes_max,
            },
        ),
    },
    .{
        .path = "user_instructions[].path",
        .description = "The path of one instruction file. A relative path resolves against " ++
            "the directory of this file.",
    },
    .{
        .path = "required_skills",
        .description = std.fmt.comptimePrint(
            "The skills that a file requires. Before the write tool or the edit tool " ++
                "changes a file that an entry matches, the whole skill file of that entry " ++
                "must be in the conversation. Drinky applies at most {d} entries.",
            .{tools.SkillGuard.rules_max},
        ),
    },
    .{
        .path = "required_skills[].glob",
        .description = "The path pattern of one entry. Drinky measures it against the path " ++
            "relative to the working directory, and against the absolute path. A `*` and a " ++
            "`?` match inside one path segment, and a `**` segment matches across segments.",
    },
    .{
        .path = "required_skills[].skill",
        .description = "The name of the skill that the pattern requires. Drinky reports a " ++
            "name that no discovered skill carries, and applies no rule for it.",
    },
    .{
        .path = "request.connect_timeout_ms",
        .description = "The time that Drinky waits for the head of a provider reply. " ++
            "One window of this size also bounds a model fetch.",
    },
    .{
        .path = "request.attempts_max",
        .description = "The number of times that Drinky sends one request before it fails.",
    },
    .{
        .path = "request.delay_ms_initial",
        .description = "The wait before the second attempt. Each further wait doubles it.",
    },
    .{
        .path = "request.delay_ms_max",
        .description = "The upper bound on one wait between attempts. It caps the doubling " ++
            "above. Drinky does not retry when a retry-after header or an error body asks " ++
            "for a longer wait.",
    },
    .{
        .path = "bash.output_lines_max",
        .description = "The whole lines that Drinky keeps from the tail of a command's output.",
    },
    .{
        .path = "bash.output_bytes_max",
        .description = "The bytes that Drinky keeps from the tail of a command's output.",
    },
    .{
        .path = "bash.timeout_ms",
        .description = std.fmt.comptimePrint(
            "The time that a command runs before Drinky stops it. A per-call argument " ++
                "overrides it. Every command runs under a limit, so the value must be from " ++
                "{d} to {d}. Drinky reports a value it cannot use and keeps the default.",
            .{ tools.Context.Bash.timeout_ms_min, tools.Context.Bash.timeout_ms_max },
        ),
    },
    .{
        .path = "interface.verbose",
        .description = "The initial detail preference of the frontend.",
    },
    .{
        .path = "interface.mcp_access",
        .description = "The initial MCP access preference of the frontend.",
    },
    .{
        .path = "interface.window_pages",
        .description = std.fmt.comptimePrint(
            "The window page count of the frontend. The count must be from {d} to {d}. " ++
                "Drinky reports a value it cannot use and keeps the default.",
            .{ Settings.window_pages_min, Settings.window_pages_max },
        ),
    },
    .{
        .path = "interface.gauge_percent_warning",
        .description = std.fmt.comptimePrint(
            "The warning threshold of the frontend gauge. The share must be from {d} to {d}. " ++
                "It must not pass the error threshold. Drinky reports an invalid pair and " ++
                "keeps both compiled shares.",
            .{ Settings.Gauge.percent_min, Settings.Gauge.percent_max },
        ),
    },
    .{
        .path = "interface.gauge_percent_error",
        .description = std.fmt.comptimePrint(
            "The error threshold of the frontend gauge. The share must be from {d} to {d}. " ++
                "Drinky reports an invalid pair and keeps both compiled shares.",
            .{ Settings.Gauge.percent_min, Settings.Gauge.percent_max },
        ),
    },
    .{
        .path = "interface.animation",
        .description = "The frame animation of the frontend while Drinky works. It takes one " ++
            "of: " ++ animation_names ++ ". Drinky reports a name that it does not know and " ++
            "keeps the default.",
    },
    .{
        .path = "session.resume",
        .description = "The program resume switch. While it is true, a terminal that supports " ++
            "program resume can start the session again after a restart. Drinky then saves the " ++
            "session in a file in `~/.drinky/sessions/`. While it and `session.retain` are " ++
            "false, Drinky creates no new session file.",
    },
    .{
        .path = "session.retain",
        .description = "The retain switch. While it is true, Drinky keeps the session file of " ++
            "each conversation that a quit or a clear ends. Drinky then saves every " ++
            "interactive session in `~/.drinky/sessions/`, also while " ++
            "`session.resume` is false. The files serve an analysis of past sessions. " ++
            "`session.retention_days` still limits their age. A clear reads this key again.",
    },
    .{
        .path = "session.retention_days",
        .description = std.fmt.comptimePrint(
            "The number of days that a session file stays after its last save. Each start " ++
                "that resumes no session deletes an older file that no instance uses. The " ++
                "count must be from {d} to {d}. Drinky reports a value it cannot use and keeps " ++
                "the default.",
            .{ session_retention_days_min, session_retention_days_max },
        ),
    },
    .{
        .path = "servers",
        .description = std.fmt.comptimePrint(
            "The servers that the `" ++ server_account ++ "` account reaches, one entry for " ++
                "each name. A name takes from 1 to {d} letters, digits, or the characters " ++
                "`-._~:`. Drinky ignores an entry with another name and reports its key as " ++
                "unknown. A model of a server reads `" ++ server_account ++ "/<name>/<model>`.",
            .{accounts.Servers.name_bytes_max},
        ),
    },
    .{
        .path = "servers.<name>.base_url",
        .description = "The base URL of the server, such as `http://127.0.0.1:8080/v1`. Below " ++
            "it, the server must serve the OpenAI Responses API at the path `responses` and " ++
            "the OpenAI model list at the path `models`. Drinky drops a trailing slash. A " ++
            "server offers only the saved model list of its current base URL.",
    },
    .{
        .path = "default_effort",
        .description = "The reasoning effort that a session starts on. Drinky folds a level " ++
            "that the model does not support onto the nearest one it does. Only a new " ++
            "project reads it.",
    },
} ++ vendor_keys ++ effort_keys;

const Leaf = struct {
    path: []const u8,
    type_name: []const u8,
    default_text: ?[]const u8,
};

fn idleName(comptime vendor: accounts.Account.Vendor) [:0]const u8 {
    return @tagName(vendor) ++ "_idle_timeout_ms";
}

fn sectionField(comptime T: type, comptime name: [:0]const u8, comptime default: T) SectionField {
    return .{ .name = name, .type = T, .default_value_ptr = &default };
}

fn Section(comptime fields: []const SectionField) type {
    var names: [fields.len][]const u8 = undefined;
    var types: [fields.len]type = undefined;
    var attributes: [fields.len]std.lang.Type.Struct.FieldAttributes = undefined;
    for (fields, &names, &types, &attributes) |field, *name, *field_type, *attribute| {
        name.* = field.name;
        field_type.* = field.type;
        attribute.* = .{ .default_value_ptr = field.default_value_ptr };
    }
    return @Struct(.auto, null, &names, &types, &attributes);
}

fn isSection(comptime T: type) bool {
    return @typeInfo(T) == .@"struct" and T != File.JsonString and T != File.Servers;
}

fn isObjectSlice(comptime T: type) bool {
    return switch (@typeInfo(T)) {
        .pointer => |pointer| pointer.size == .slice and isSection(pointer.child),
        else => false,
    };
}

fn jsonTypeName(comptime T: type) []const u8 {
    const inner = switch (@typeInfo(T)) {
        .optional => |optional| optional.child,
        else => T,
    };
    const unsupported = "the config field type " ++ @typeName(inner) ++ " has no JSON type";
    return switch (@typeInfo(inner)) {
        .bool => "boolean",
        .int => "integer",
        .float => "number",
        .pointer => "array",
        .@"struct" => if (inner == File.JsonString)
            "string"
        else if (inner == File.Servers)
            "object"
        else
            @compileError(unsupported),
        else => @compileError(unsupported),
    };
}

fn maybeDefaultText(comptime T: type, comptime index: usize) ?[]const u8 {
    const info = @typeInfo(T).@"struct";
    const field_type = info.field_types[index];
    const value = info.field_attrs[index].defaultValue(field_type) orelse return null;
    return switch (@typeInfo(field_type)) {
        .bool => if (value) "true" else "false",
        .int, .float => std.fmt.comptimePrint("{d}", .{value}),
        .@"struct" => if (field_type == File.JsonString)
            value.value
        else if (field_type == File.Servers)
            if (value.entries.len == 0) "empty" else @compileError("expected an empty default")
        else
            @compileError("expected a JSON string default"),
        .optional => if (value == null) "unset" else @compileError("expected a null default"),
        .pointer => if (value.len == 0) "empty" else @compileError("expected an empty default"),
        else => @compileError(
            "the config field " ++ info.field_names[index] ++ " has no printable default",
        ),
    };
}

fn defaultText(comptime T: type, comptime index: usize) []const u8 {
    return maybeDefaultText(T, index) orelse @compileError(
        "the config field " ++ @typeInfo(T).@"struct".field_names[index] ++ " declares no default",
    );
}

const leaves: []const Leaf = blk: {
    @setEvalBranchQuota(20_000);
    var list: []const Leaf = &.{};
    const file = @typeInfo(File).@"struct";
    for (file.field_names, file.field_types, 0..) |name, field_type, index| {
        if (field_type == File.Servers) {
            list = list ++ [_]Leaf{.{
                .path = name,
                .type_name = jsonTypeName(field_type),
                .default_text = defaultText(File, index),
            }};
            const entry = @typeInfo(File.Servers.Entry).@"struct";
            for (entry.field_names, entry.field_types, 0..) |leaf, leaf_type, leaf_index| {
                const path = name ++ ".<name>." ++ leaf;
                if (isSection(leaf_type)) {
                    const nested = @typeInfo(leaf_type).@"struct";
                    for (nested.field_names, nested.field_types, 0..) |inner, inner_type, at| {
                        list = list ++ [_]Leaf{.{
                            .path = path ++ "." ++ inner,
                            .type_name = jsonTypeName(inner_type),
                            .default_text = defaultText(leaf_type, at),
                        }};
                    }
                    continue;
                }
                list = list ++ [_]Leaf{.{
                    .path = path,
                    .type_name = jsonTypeName(leaf_type),
                    .default_text = maybeDefaultText(File.Servers.Entry, leaf_index),
                }};
            }
            continue;
        }
        if (isSection(field_type)) {
            const section = @typeInfo(field_type).@"struct";
            for (section.field_names, section.field_types, 0..) |leaf, leaf_type, leaf_index| {
                if (isSection(leaf_type)) {
                    const nested = @typeInfo(leaf_type).@"struct";
                    for (nested.field_names, nested.field_types, 0..) |inner, inner_type, at| {
                        list = list ++ [_]Leaf{.{
                            .path = name ++ "." ++ leaf ++ "." ++ inner,
                            .type_name = jsonTypeName(inner_type),
                            .default_text = defaultText(leaf_type, at),
                        }};
                    }
                    continue;
                }
                list = list ++ [_]Leaf{.{
                    .path = name ++ "." ++ leaf,
                    .type_name = jsonTypeName(leaf_type),
                    .default_text = defaultText(field_type, leaf_index),
                }};
            }
            continue;
        }
        list = list ++ [_]Leaf{.{
            .path = name,
            .type_name = jsonTypeName(field_type),
            .default_text = defaultText(File, index),
        }};
        if (isObjectSlice(field_type)) {
            const child = @typeInfo(field_type).pointer.child;
            const entry = @typeInfo(child).@"struct";
            for (entry.field_names, entry.field_types, 0..) |leaf, leaf_type, leaf_index| {
                list = list ++ [_]Leaf{.{
                    .path = name ++ "[]." ++ leaf,
                    .type_name = jsonTypeName(leaf_type),
                    .default_text = maybeDefaultText(child, leaf_index),
                }};
            }
        }
    }
    break :blk list;
};

const key_lines = blk: {
    @setEvalBranchQuota(20_000);
    var text: []const u8 = "";
    var used: [keys.len]bool = @splat(false);
    for (leaves) |leaf| {
        var found = false;
        for (keys, 0..) |key, index| {
            if (!std.mem.eql(u8, key.path, leaf.path)) continue;
            if (used[index]) @compileError("the config document repeats the key " ++ key.path);
            used[index] = true;
            found = true;
            const requirement = if (leaf.default_text) |default|
                ", default: " ++ default ++ "."
            else
                ", required.";
            text = text ++ "- `" ++ leaf.path ++ "` — " ++ leaf.type_name ++
                requirement ++ " " ++ key.description ++ "\n";
        }
        if (!found)
            @compileError("the config document has no entry for the key " ++ leaf.path);
    }
    for (used, keys) |matched, key| {
        if (!matched)
            @compileError("the config document describes the unknown key " ++ key.path);
    }
    break :blk text;
};

fn joinNames(comptime list: []const []const u8) []const u8 {
    comptime {
        var text: []const u8 = "";
        for (list, 0..) |name, index| {
            if (index > 0) text = text ++ ", ";
            text = text ++ name;
        }
        return text;
    }
}

const effort_levels = joinNames(@typeInfo(core.Provider.Effort).@"enum".field_names);
const animation_names = joinNames(@typeInfo(Settings.Animation).@"enum".field_names);

const settings_lines = lines: {
    var text: []const u8 = "";
    for (&accounts.Account.table) |*row| {
        const setting = row.setting() orelse continue;
        text = text ++ "- `" ++ row.id ++ "`: " ++ setting ++ "\n";
    }
    break :lines text;
};

const example =
    \\{
    \\  "user_instructions": [{ "path": "instructions.md" }],
    \\  "required_skills": [{ "glob": "**/*.zig", "skill": "zig-style" }],
    \\  "request": { "attempts_max": 5 },
    \\  "bash": { "timeout_ms": 300000 },
    \\  "interface": { "window_pages": 12, "verbose": false },
    \\  "default_effort": "high"
    \\}
;

const keys_section = "\n### Keys\n\n" ++ key_lines;

pub fn document(
    self: *const Config,
    gpa: std.mem.Allocator,
    effort_default: core.Provider.Effort,
) ![]u8 {
    return gpa.print(
        \\## Config file
        \\
        \\Drinky reads {s} at startup and at each clear of the conversation. A
        \\change to that file applies at the next clear or start, and never to the conversation
        \\that runs now. Tell the user so. `session.retain` is the exception, because the value
        \\that a clear reads decides whether the clear keeps the old conversation. A clear keeps
        \\the current detail and MCP access preferences of the frontend, so `interface.verbose`
        \\and `interface.mcp_access` apply only at the next start. `session.resume`,
        \\`session.retention_days`, and `default_effort` also apply only at the next start.
        \\
        \\The file is optional, so create it when it is absent. Any subset of the keys below is
        \\valid, and an absent key keeps its default. A dot shows a nested JSON object. Empty
        \\brackets show each array entry. Drinky ignores a key that it does not know, so a typo has
        \\no effect. The next start or clear still succeeds and records an event that names each
        \\ignored key. A file that Drinky cannot parse also lets the start or the clear succeed.
        \\Drinky then uses the default value of each key and records an event that names the
        \\error. The file holds no secret.
        \\Only the key file account reads its setting from the environment:
        \\
        \\{s}{s}
        \\### Models and effort
        \\
        \\- This file names no model. Drinky learns every model from the provider, and the user
        \\  fetches that list through the frontend. Drinky remembers the model of each
        \\  account per project in a separate state file.
        \\- A linked Git worktree shares the project of its main checkout when the shared Git
        \\  directory is the `.git` directory of that checkout.
        \\- `default_effort` takes one of: {s}. Without the key, Drinky uses {s}.
        \\- Drinky remembers the effort level of each project in that same state file, and that
        \\  memory outranks this file. An explicit effort change updates a project that
        \\  Drinky already ran in.
        \\
        \\### Example
        \\
        \\```json
        \\{s}
        \\```
        \\
    , .{
        self.path,
        settings_lines,
        keys_section,
        effort_levels,
        @tagName(effort_default),
        example,
    });
}

pub fn keyPath(comptime path: []const u8) []const u8 {
    comptime for (leaves) |leaf| {
        if (std.mem.eql(u8, leaf.path, path)) break;
    } else @compileError("the config has no key " ++ path);
    return path;
}

pub fn deinit(self: *Config, gpa: std.mem.Allocator) void {
    gpa.free(self.path);
    freeServers(gpa, self.servers);
    self.user_instructions.deinit();
    for (self.required_skills) |required| {
        gpa.free(required.glob);
        gpa.free(required.skill);
    }
    gpa.free(self.required_skills);
    if (self.effort_dropped) |name| gpa.free(name);
    if (self.animation_dropped) |name| gpa.free(name);
    for (self.unknown_keys) |key| gpa.free(key);
    gpa.free(self.unknown_keys);
}

pub fn reports(
    self: *const Config,
    gpa: std.mem.Allocator,
    options: ReportOptions,
) error{OutOfMemory}!Reports {
    var result: Reports = .{ .subject = .config };
    errdefer result.deinit(gpa);
    if (self.effort_dropped) |dropped| try result.add(gpa, &.{ .effort_unknown = .{
        .value = dropped,
        .used = options.effort,
    } });
    if (self.animation_dropped) |dropped| try result.add(gpa, &.{ .animation_unknown = .{
        .value = dropped,
        .used = self.animation,
    } });
    if (self.bash_timeout_ms_dropped) |dropped| try result.add(gpa, &.{ .bash_timeout_ignored = .{
        .value = dropped,
        .min = tools.Context.Bash.timeout_ms_min,
        .max = tools.Context.Bash.timeout_ms_max,
        .used = self.bash.timeout_ms,
    } });
    if (self.window_pages_dropped) |dropped| try result.add(gpa, &.{ .window_pages_ignored = .{
        .value = dropped,
        .min = Settings.window_pages_min,
        .max = Settings.window_pages_max,
        .used = self.window_pages,
    } });
    if (self.gauge_dropped) |dropped| try result.add(gpa, &.{ .gauge_ignored = .{
        .dropped = dropped,
        .used = self.gauge,
        .min = Settings.Gauge.percent_min,
        .max = Settings.Gauge.percent_max,
    } });
    if (self.session_retention_days_dropped) |dropped|
        try result.add(gpa, &.{ .session_retention_ignored = .{
            .value = dropped,
            .min = session_retention_days_min,
            .max = session_retention_days_max,
            .used = self.session_retention_days,
        } });
    if (options.required_capped) try result.add(gpa, &.{ .required_skills_capped = .{
        .path = self.path,
        .limit = tools.SkillGuard.rules_max,
    } });
    if (self.load_error) |err| try result.add(gpa, &.{ .config_unread = .{
        .path = self.path,
        .cause = @errorName(err),
    } });
    for (self.unknown_keys) |key| try result.add(gpa, &.{ .config_key_unknown = .{
        .path = self.path,
        .key = key,
    } });
    if (self.unknown_keys_omitted) try result.add(gpa, &.{ .config_keys_omitted = self.path });
    return result;
}

pub fn load(
    gpa: std.mem.Allocator,
    io: std.Io,
    directories: *const accounts.json_store.Directories,
) !Config {
    const path = try accounts.json_store.locate(gpa, directories, .config);
    defer gpa.free(path);
    const directory = std.Io.Dir.path.dirname(path).?;
    const cwd = std.Io.Dir.cwd();
    const data = cwd.readFileAlloc(io, path, gpa, .unlimited) catch |err| switch (err) {
        error.FileNotFound => return defaults(gpa, path, null),
        error.OutOfMemory => return error.OutOfMemory,
        else => return defaults(gpa, path, err),
    };
    defer gpa.free(data);
    const data_options: DataOptions = .{ .directory = directory, .path = path, .data = data };
    return loadFromData(gpa, io, &data_options) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return defaults(gpa, path, err),
    };
}

fn defaults(gpa: std.mem.Allocator, path: []const u8, load_error: ?LoadError) !Config {
    return .{
        .path = try gpa.dupe(u8, path),
        .user_instructions = .init(gpa, .user),
        .load_error = load_error,
    };
}

fn loadFromData(gpa: std.mem.Allocator, io: std.Io, options: *const DataOptions) !Config {
    const source = try std.json.parseFromSlice(
        std.json.Value,
        gpa,
        options.data,
        .{ .parse_numbers = false },
    );
    defer source.deinit();
    const parsed = try std.json.parseFromValue(
        File,
        gpa,
        source.value,
        .{ .ignore_unknown_fields = true },
    );
    defer parsed.deinit();
    const request = parsed.value.request;
    const bash = parsed.value.bash;
    const interface = parsed.value.interface;
    const session = parsed.value.session;
    const servers = try serversOf(gpa, &parsed.value.servers);
    errdefer freeServers(gpa, servers);

    var path_buffer: [discovery.instructions.files_max + 1][]const u8 = undefined;
    const path_count = @min(parsed.value.user_instructions.len, path_buffer.len);
    const configured_paths = parsed.value.user_instructions[0..path_count];
    for (path_buffer[0..path_count], configured_paths) |*path, configured| {
        path.* = configured.path.value;
    }
    var user_instructions = try discovery.instructions.load(gpa, io, &.{
        .directory = options.directory,
        .paths = path_buffer[0..path_count],
    });
    errdefer user_instructions.deinit();

    var required: std.ArrayList(RequiredSkill) = .empty;
    errdefer {
        for (required.items) |item| {
            gpa.free(item.glob);
            gpa.free(item.skill);
        }
        required.deinit(gpa);
    }
    for (parsed.value.required_skills) |configured| {
        const owned_glob = try gpa.dupe(u8, configured.glob.value);
        errdefer gpa.free(owned_glob);
        const owned_skill = try gpa.dupe(u8, configured.skill.value);
        errdefer gpa.free(owned_skill);
        try required.append(gpa, .{ .glob = owned_glob, .skill = owned_skill });
    }

    var effort_dropped: ?[]const u8 = null;
    errdefer if (effort_dropped) |name| gpa.free(name);
    const effort_default = try resolveEnum(
        core.Provider.Effort,
        gpa,
        &effort_dropped,
        if (parsed.value.default_effort) |name| name.value else null,
    );
    var animation_dropped: ?[]const u8 = null;
    errdefer if (animation_dropped) |name| gpa.free(name);
    const animation = try resolveEnum(
        Settings.Animation,
        gpa,
        &animation_dropped,
        interface.animation.value,
    ) orelse (Settings{}).animation;
    var bash_timeout_ms_dropped: ?u64 = null;
    const bash_timeout_ms = resolveBashTimeout(&bash_timeout_ms_dropped, bash.timeout_ms);
    var window_pages_dropped: ?usize = null;
    const window_pages = resolveWindowPages(&window_pages_dropped, interface.window_pages);
    var gauge_dropped: ?Settings.Gauge = null;
    const gauge = resolveGauge(&gauge_dropped, &interface);
    var session_retention_days_dropped: ?usize = null;
    const session_retention_days = resolveRetentionDays(
        &session_retention_days_dropped,
        session.retention_days,
    );
    var unknown: std.ArrayList([]const u8) = .empty;
    errdefer {
        for (unknown.items) |key| gpa.free(key);
        unknown.deinit(gpa);
    }
    const unknown_keys_omitted = try collectUnknownKeys(gpa, &source.value, &unknown);
    const owned_path = try gpa.dupe(u8, options.path);
    errdefer gpa.free(owned_path);
    const unknown_keys = try unknown.toOwnedSlice(gpa);
    errdefer {
        for (unknown_keys) |key| gpa.free(key);
        gpa.free(unknown_keys);
    }
    const required_skills = try required.toOwnedSlice(gpa);
    return .{
        .path = owned_path,
        .timeouts = timeoutsOf(&request),
        .servers = servers,
        .retry = .{
            .attempts_max = request.attempts_max,
            .backoff = .{
                .delay_ms_initial = request.delay_ms_initial,
                .delay_ms_max = request.delay_ms_max,
            },
        },
        .bash = .{
            .lines_max = bash.output_lines_max,
            .bytes_max = bash.output_bytes_max,
            .timeout_ms = bash_timeout_ms,
        },
        .window_pages = window_pages,
        .verbose = interface.verbose,
        .mcp_access = interface.mcp_access,
        .gauge = gauge,
        .animation = animation,
        .session_resume = session.@"resume",
        .session_retain = session.retain,
        .session_retention_days = session_retention_days,
        .effort_default = effort_default,
        .user_instructions = user_instructions,
        .required_skills = required_skills,
        .effort_dropped = effort_dropped,
        .animation_dropped = animation_dropped,
        .bash_timeout_ms_dropped = bash_timeout_ms_dropped,
        .window_pages_dropped = window_pages_dropped,
        .gauge_dropped = gauge_dropped,
        .session_retention_days_dropped = session_retention_days_dropped,
        .unknown_keys = unknown_keys,
        .unknown_keys_omitted = unknown_keys_omitted,
    };
}

fn serversOf(
    gpa: std.mem.Allocator,
    configured: *const File.Servers,
) error{OutOfMemory}![]const accounts.Servers.Server {
    const servers = try gpa.alloc(accounts.Servers.Server, configured.entries.len);
    var ready: usize = 0;
    errdefer {
        for (servers[0..ready]) |*server| freeServer(gpa, server);
        gpa.free(servers);
    }
    for (servers, configured.entries) |*server, *named| {
        server.* = try serverOf(gpa, named);
        ready += 1;
    }
    return servers;
}

fn serverOf(
    gpa: std.mem.Allocator,
    named: *const File.Servers.Named,
) error{OutOfMemory}!accounts.Servers.Server {
    var server: accounts.Servers.Server = .{ .name = "", .base_url = "" };
    errdefer freeServer(gpa, &server);
    server.name = try gpa.dupe(u8, named.name);
    server.base_url = try gpa.dupe(u8, std.mem.trimEnd(u8, named.entry.base_url.value, "/"));
    inline for (efforts) |level| {
        if (@field(named.entry.efforts, @tagName(level))) |word| {
            if (word.value.len > 0) server.efforts.set(level, try gpa.dupe(u8, word.value));
        }
    }
    return server;
}

fn freeServers(gpa: std.mem.Allocator, servers: []const accounts.Servers.Server) void {
    for (servers) |*server| freeServer(gpa, server);
    gpa.free(servers);
}

fn freeServer(gpa: std.mem.Allocator, server: *const accounts.Servers.Server) void {
    gpa.free(server.name);
    gpa.free(server.base_url);
    for (efforts) |level| {
        if (server.efforts.get(level)) |word| gpa.free(word);
    }
}

fn timeoutsOf(request: *const File.Request) accounts.Registry.Timeouts {
    var timeouts: accounts.Registry.Timeouts = undefined;
    inline for (vendors) |vendor| {
        timeouts.set(vendor, .{
            .connect_ms = request.connect_timeout_ms,
            .idle_ms = @field(request, idleName(vendor)),
        });
    }
    return timeouts;
}

fn collectUnknownKeys(
    gpa: std.mem.Allocator,
    source: *const std.json.Value,
    out: *std.ArrayList([]const u8),
) !bool {
    std.debug.assert(source.* == .object);
    for (source.object.keys(), source.object.values()) |name, *value| {
        var known = false;
        const file = @typeInfo(File).@"struct";
        inline for (file.field_names, file.field_types) |field_name, field_type| {
            if (std.mem.eql(u8, field_name, name)) {
                known = true;
                if (comptime isSection(field_type)) {
                    if (try collectUnknownSection(field_type, gpa, value, name, out)) return true;
                } else if (comptime isObjectSlice(field_type)) {
                    const child = @typeInfo(field_type).pointer.child;
                    if (try collectUnknownEntries(child, gpa, value, name, out)) return true;
                } else if (comptime field_type == File.Servers) {
                    if (try collectUnknownServers(gpa, value, name, out)) return true;
                }
            }
        }
        if (!known and try appendUnknownKey(gpa, out, "{s}", .{name})) return true;
    }
    return false;
}

fn collectUnknownSection(
    comptime T: type,
    gpa: std.mem.Allocator,
    source: *const std.json.Value,
    name: []const u8,
    out: *std.ArrayList([]const u8),
) !bool {
    std.debug.assert(source.* == .object);
    for (source.object.keys(), source.object.values()) |field, *value| {
        if (!hasField(T, field)) {
            if (try appendUnknownKey(gpa, out, "{s}.{s}", .{ name, field })) return true;
            continue;
        }
        const section = @typeInfo(T).@"struct";
        inline for (section.field_names, section.field_types) |field_name, field_type| {
            if (comptime isSection(field_type)) {
                if (std.mem.eql(u8, field_name, field)) {
                    const path = try gpa.print("{s}.{s}", .{ name, field });
                    defer gpa.free(path);
                    if (try collectUnknownLeaves(field_type, gpa, value, path, out)) return true;
                }
            }
        }
    }
    return false;
}

fn collectUnknownServers(
    gpa: std.mem.Allocator,
    source: *const std.json.Value,
    name: []const u8,
    out: *std.ArrayList([]const u8),
) !bool {
    std.debug.assert(source.* == .object);
    for (source.object.keys(), source.object.values()) |server, *value| {
        if (!accounts.Servers.validName(server)) {
            if (try appendUnknownKey(gpa, out, "{s}.{s}", .{ name, server })) return true;
            continue;
        }
        const path = try gpa.print("{s}.{s}", .{ name, server });
        defer gpa.free(path);
        if (try collectUnknownSection(File.Servers.Entry, gpa, value, path, out)) return true;
    }
    return false;
}

fn collectUnknownLeaves(
    comptime T: type,
    gpa: std.mem.Allocator,
    source: *const std.json.Value,
    name: []const u8,
    out: *std.ArrayList([]const u8),
) !bool {
    std.debug.assert(source.* == .object);
    for (source.object.keys()) |field| {
        if (hasField(T, field)) continue;
        if (try appendUnknownKey(gpa, out, "{s}.{s}", .{ name, field })) return true;
    }
    return false;
}

fn collectUnknownEntries(
    comptime T: type,
    gpa: std.mem.Allocator,
    source: *const std.json.Value,
    name: []const u8,
    out: *std.ArrayList([]const u8),
) !bool {
    std.debug.assert(source.* == .array);
    for (source.array.items, 0..) |*entry, index| {
        std.debug.assert(entry.* == .object);
        for (entry.object.keys()) |field| {
            if (hasField(T, field)) continue;
            if (try appendUnknownKey(
                gpa,
                out,
                "{s}[{d}].{s}",
                .{ name, index, field },
            )) return true;
        }
    }
    return false;
}

fn hasField(comptime T: type, name: []const u8) bool {
    for (@typeInfo(T).@"struct".field_names) |field_name| {
        if (std.mem.eql(u8, field_name, name)) return true;
    }
    return false;
}

fn appendUnknownKey(
    gpa: std.mem.Allocator,
    out: *std.ArrayList([]const u8),
    comptime format: []const u8,
    args: anytype,
) !bool {
    if (out.items.len == unknown_keys_max) return true;
    const path = try gpa.print(format, args);
    errdefer gpa.free(path);
    try out.append(gpa, path);
    return false;
}

fn resolveEnum(
    comptime T: type,
    gpa: std.mem.Allocator,
    dropped: *?[]const u8,
    name: ?[]const u8,
) error{OutOfMemory}!?T {
    const level = name orelse return null;
    if (std.meta.stringToEnum(T, level)) |resolved| return resolved;
    dropped.* = try gpa.dupe(u8, level);
    return null;
}

fn resolveBashTimeout(dropped: *?u64, configured: u64) u64 {
    if (configured >= tools.Context.Bash.timeout_ms_min and
        configured <= tools.Context.Bash.timeout_ms_max)
        return configured;
    dropped.* = configured;
    return bash_default.timeout_ms;
}

fn resolveWindowPages(dropped: *?usize, configured: usize) usize {
    if (configured >= Settings.window_pages_min and configured <= Settings.window_pages_max)
        return configured;
    dropped.* = configured;
    return Settings.window_pages_default;
}

fn resolveRetentionDays(dropped: *?usize, configured: usize) usize {
    if (configured >= session_retention_days_min and configured <= session_retention_days_max)
        return configured;
    dropped.* = configured;
    return session_retention_days_default;
}

fn resolveGauge(dropped: *?Settings.Gauge, configured: *const File.Interface) Settings.Gauge {
    const gauge: Settings.Gauge = .{
        .percent_warning = configured.gauge_percent_warning,
        .percent_error = configured.gauge_percent_error,
    };
    if (isShare(gauge.percent_warning) and isShare(gauge.percent_error) and
        gauge.percent_warning <= gauge.percent_error) return gauge;
    dropped.* = gauge;
    return gauge_default;
}

fn isShare(percent: f64) bool {
    return percent >= Settings.Gauge.percent_min and percent <= Settings.Gauge.percent_max;
}

test "load reads the request section" {
    var config = try loadDataForTest(
        \\{ "request": { "connect_timeout_ms": 1000,
        \\  "anthropic_idle_timeout_ms": 2000, "openai_idle_timeout_ms": 3000,
        \\  "google_idle_timeout_ms": 4000, "xai_idle_timeout_ms": 4500,
        \\  "openrouter_idle_timeout_ms": 5500, "deepseek_idle_timeout_ms": 6000,
        \\  "attempts_max": 5, "delay_ms_initial": 100, "delay_ms_max": 900 } }
    );
    defer config.deinit(std.testing.allocator);
    try std.testing.expectEqual(@as(u64, 1000), config.timeouts.get(.anthropic).connect_ms);
    try std.testing.expectEqual(@as(u64, 1000), config.timeouts.get(.openai).connect_ms);
    try std.testing.expectEqual(@as(u64, 1000), config.timeouts.get(.xai).connect_ms);
    try std.testing.expectEqual(@as(u64, 1000), config.timeouts.get(.google).connect_ms);
    try std.testing.expectEqual(@as(u64, 1000), config.timeouts.get(.deepseek).connect_ms);
    try std.testing.expectEqual(@as(u64, 1000), config.timeouts.get(.openrouter).connect_ms);
    try std.testing.expectEqual(@as(u64, 2000), config.timeouts.get(.anthropic).idle_ms);
    try std.testing.expectEqual(@as(u64, 3000), config.timeouts.get(.openai).idle_ms);
    try std.testing.expectEqual(@as(u64, 4500), config.timeouts.get(.xai).idle_ms);
    try std.testing.expectEqual(@as(u64, 4000), config.timeouts.get(.google).idle_ms);
    try std.testing.expectEqual(@as(u64, 5500), config.timeouts.get(.openrouter).idle_ms);
    try std.testing.expectEqual(@as(u64, 6000), config.timeouts.get(.deepseek).idle_ms);
    try std.testing.expectEqual(@as(u32, 5), config.retry.attempts_max);
    try std.testing.expectEqual(@as(u64, 100), config.retry.backoff.delay_ms_initial);
    try std.testing.expectEqual(@as(u64, 900), config.retry.backoff.delay_ms_max);
}

fn loadDataForTest(data: []const u8) !Config {
    var config = try loadFileForTest(data);
    errdefer config.deinit(std.testing.allocator);
    try std.testing.expectEqual(@as(?LoadError, null), config.load_error);
    return config;
}

fn expectLoadError(expected: LoadError, data: []const u8) !void {
    var config = try loadFileForTest(data);
    defer config.deinit(std.testing.allocator);
    try std.testing.expectEqual(@as(?LoadError, expected), config.load_error);
}

fn loadFileForTest(data: []const u8) !Config {
    var tree: testing.Tree = try .init();
    defer tree.deinit();
    try tree.write(".drinky/config.json", data);
    return loadForTest(std.testing.allocator, std.testing.io, tree.root);
}

fn loadForTest(gpa: std.mem.Allocator, io: std.Io, home: []const u8) !Config {
    return load(gpa, io, &.{ .working_directory = home, .home = home });
}

test "load reads the bash section" {
    var config = try loadDataForTest(
        \\{ "bash": { "output_lines_max": 17, "output_bytes_max": 4096,
        \\  "timeout_ms": 1500 } }
    );
    defer config.deinit(std.testing.allocator);
    try std.testing.expectEqual(@as(usize, 17), config.bash.lines_max);
    try std.testing.expectEqual(@as(usize, 4096), config.bash.bytes_max);
    try std.testing.expectEqual(@as(u64, 1500), config.bash.timeout_ms);
    try std.testing.expect(config.bash_timeout_ms_dropped == null);
}

test "load reads the interface section" {
    var config = try loadDataForTest(
        \\{ "interface": { "window_pages": 3, "gauge_percent_warning": 60,
        \\  "gauge_percent_error": 80 } }
    );
    defer config.deinit(std.testing.allocator);
    try std.testing.expectEqual(@as(usize, 3), config.window_pages);
    try std.testing.expectEqual(@as(f64, 60), config.gauge.percent_warning);
    try std.testing.expectEqual(@as(f64, 80), config.gauge.percent_error);
    try std.testing.expect(config.window_pages_dropped == null);
    try std.testing.expect(config.gauge_dropped == null);

    var empty = try loadDataForTest("{}");
    defer empty.deinit(std.testing.allocator);
    try std.testing.expectEqual(Settings.window_pages_default, empty.window_pages);
    try std.testing.expectEqual(gauge_default.percent_warning, empty.gauge.percent_warning);
    try std.testing.expectEqual(gauge_default.percent_error, empty.gauge.percent_error);
    try std.testing.expect(empty.window_pages_dropped == null);
    try std.testing.expect(empty.gauge_dropped == null);
}

test "verbosity and MCP access default to off and accept both boolean values" {
    const cases = [_]struct { data: []const u8, verbose: bool = false, mcp_access: bool = false }{
        .{ .data = "{}" },
        .{ .data = "{\"interface\":{}}" },
        .{ .data = "{\"interface\":{\"window_pages\":3}}" },
        .{ .data = "{\"interface\":{\"verbose\":true}}", .verbose = true },
        .{ .data = "{\"interface\":{\"verbose\":false}}" },
        .{ .data = "{\"interface\":{\"mcp_access\":true}}", .mcp_access = true },
        .{ .data = "{\"interface\":{\"mcp_access\":false}}" },
    };
    for (cases) |case| {
        var config = try loadDataForTest(case.data);
        defer config.deinit(std.testing.allocator);
        try std.testing.expectEqual(case.verbose, config.verbose);
        try std.testing.expectEqual(case.mcp_access, config.mcp_access);
        try std.testing.expectEqual(@as(usize, 0), config.unknown_keys.len);
    }
}

test "the removed transcript setting reports an unknown key without migration" {
    var config = try loadDataForTest(
        "{\"interface\":{\"transcript_mode\":\"compact\",\"window_pages\":3}}",
    );
    defer config.deinit(std.testing.allocator);
    try std.testing.expect(!config.verbose);
    try std.testing.expectEqual(@as(usize, 3), config.window_pages);
    try std.testing.expectEqualStrings("interface.transcript_mode", config.unknown_keys[0]);
    var report = try config.reports(std.testing.allocator, .{
        .effort = .high,
        .required_capped = false,
    });
    defer report.deinit(std.testing.allocator);
    try std.testing.expectEqual(@as(usize, 1), report.events().len);
    try std.testing.expectEqualStrings(
        "interface.transcript_mode",
        report.events()[0].config_key_unknown.key,
    );
}

test "verbosity rejects nonboolean values through the existing config error" {
    try expectLoadError(error.UnexpectedToken, "{\"interface\":{\"verbose\":\"false\"}}");
}

test "load reads the session section, and resume and retain stay off without their keys" {
    var config = try loadDataForTest(
        \\{ "session": { "resume": true, "retain": true, "retention_days": 30 } }
    );
    defer config.deinit(std.testing.allocator);
    try std.testing.expect(config.session_resume);
    try std.testing.expect(config.session_retain);
    try std.testing.expectEqual(@as(usize, 30), config.session_retention_days);

    var empty = try loadDataForTest("{}");
    defer empty.deinit(std.testing.allocator);
    try std.testing.expect(!empty.session_resume);
    try std.testing.expect(!empty.session_retain);
    try std.testing.expectEqual(session_retention_days_default, empty.session_retention_days);
}

test "a session retention outside its range keeps the default and is reported" {
    const gpa = std.testing.allocator;
    const cases = [_]struct { configured: usize, used: usize }{
        .{ .configured = 0, .used = session_retention_days_default },
        .{ .configured = session_retention_days_min, .used = session_retention_days_min },
        .{ .configured = session_retention_days_max, .used = session_retention_days_max },
        .{ .configured = session_retention_days_max + 1, .used = session_retention_days_default },
    };
    for (cases) |case| {
        const data = try gpa.print(
            "{{ \"session\": {{ \"retention_days\": {d} }} }}",
            .{case.configured},
        );
        defer gpa.free(data);
        var config = try loadDataForTest(data);
        defer config.deinit(gpa);
        try std.testing.expectEqual(case.used, config.session_retention_days);
        var report = try config.reports(gpa, .{ .effort = .high, .required_capped = false });
        defer report.deinit(gpa);
        if (case.used == case.configured) {
            try std.testing.expectEqual(@as(usize, 0), report.events().len);
            continue;
        }
        try std.testing.expectEqual(@as(usize, 1), report.events().len);
        const ignored = report.events()[0].session_retention_ignored;
        try std.testing.expectEqual(@as(u64, case.configured), ignored.value);
        try std.testing.expectEqual(@as(u64, case.used), ignored.used);
    }
}

test "a page count outside its range keeps the default and is reported" {
    const gpa = std.testing.allocator;
    const cases = [_]struct { configured: usize, used: usize }{
        .{ .configured = 0, .used = Settings.window_pages_default },
        .{ .configured = Settings.window_pages_min, .used = Settings.window_pages_min },
        .{ .configured = Settings.window_pages_max, .used = Settings.window_pages_max },
        .{ .configured = Settings.window_pages_max + 1, .used = Settings.window_pages_default },
    };
    for (cases) |case| {
        const data = try gpa.print(
            "{{ \"interface\": {{ \"window_pages\": {d} }} }}",
            .{case.configured},
        );
        defer gpa.free(data);
        var config = try loadDataForTest(data);
        defer config.deinit(gpa);
        try std.testing.expectEqual(case.used, config.window_pages);
        var report = try config.reports(gpa, .{ .effort = .high, .required_capped = false });
        defer report.deinit(gpa);
        if (case.used == case.configured) {
            try std.testing.expectEqual(@as(usize, 0), report.events().len);
            continue;
        }
        try std.testing.expectEqual(@as(usize, 1), report.events().len);
        const ignored = report.events()[0].window_pages_ignored;
        try std.testing.expectEqual(@as(u64, case.configured), ignored.value);
        try std.testing.expectEqual(@as(u64, case.used), ignored.used);
    }
}

test "gauge shares Drinky cannot use fall back to the compiled pair and are reported" {
    const cases = [_][]const u8{
        \\{ "interface": { "gauge_percent_warning": -20, "gauge_percent_error": 90 } }
        ,
        \\{ "interface": { "gauge_percent_warning": 75, "gauge_percent_error": 250 } }
        ,
        \\{ "interface": { "gauge_percent_warning": 75, "gauge_percent_error": 1e999 } }
        ,
        \\{ "interface": { "gauge_percent_warning": "nan", "gauge_percent_error": 90 } }
        ,
        \\{ "interface": { "gauge_percent_warning": 90, "gauge_percent_error": 40 } }
        ,
    };
    for (cases) |data| {
        var config = try loadDataForTest(data);
        defer config.deinit(std.testing.allocator);
        try std.testing.expectEqual(gauge_default.percent_warning, config.gauge.percent_warning);
        try std.testing.expectEqual(gauge_default.percent_error, config.gauge.percent_error);
        try std.testing.expect(config.gauge_dropped != null);
    }

    var config = try loadDataForTest(
        \\{ "interface": { "gauge_percent_warning": 90, "gauge_percent_error": 40 } }
    );
    defer config.deinit(std.testing.allocator);
    try std.testing.expectEqual(@as(f64, 90), config.gauge_dropped.?.percent_warning);
    try std.testing.expectEqual(@as(f64, 40), config.gauge_dropped.?.percent_error);

    var edges = try loadDataForTest(
        \\{ "interface": { "gauge_percent_warning": 0, "gauge_percent_error": 100 } }
    );
    defer edges.deinit(std.testing.allocator);
    try std.testing.expect(edges.gauge_dropped == null);
    var equal = try loadDataForTest(
        \\{ "interface": { "gauge_percent_warning": 50, "gauge_percent_error": 50 } }
    );
    defer equal.deinit(std.testing.allocator);
    try std.testing.expectEqual(@as(f64, 50), equal.gauge.percent_warning);
    try std.testing.expect(equal.gauge_dropped == null);
}

test "a command timeout Drinky cannot use falls back to the default and is reported" {
    const cases = [_]u64{
        0,
        tools.Context.Bash.timeout_ms_min - 1,
        tools.Context.Bash.timeout_ms_max + 1,
    };
    for (cases) |configured| {
        const data = try std.testing.allocator.print(
            "{{ \"bash\": {{ \"timeout_ms\": {d} }} }}",
            .{configured},
        );
        defer std.testing.allocator.free(data);
        var config = try loadDataForTest(data);
        defer config.deinit(std.testing.allocator);
        try std.testing.expectEqual(bash_default.timeout_ms, config.bash.timeout_ms);
        try std.testing.expectEqual(@as(?u64, configured), config.bash_timeout_ms_dropped);
    }

    const edges = [_]u64{ tools.Context.Bash.timeout_ms_min, tools.Context.Bash.timeout_ms_max };
    for (edges) |configured| {
        const data = try std.testing.allocator.print(
            "{{ \"bash\": {{ \"timeout_ms\": {d} }} }}",
            .{configured},
        );
        defer std.testing.allocator.free(data);
        var config = try loadDataForTest(data);
        defer config.deinit(std.testing.allocator);
        try std.testing.expectEqual(configured, config.bash.timeout_ms);
        try std.testing.expect(config.bash_timeout_ms_dropped == null);
    }
}

test "a configured number that no counter can hold is a load error" {
    try expectLoadError(error.Overflow,
        \\{ "bash": { "timeout_ms": -1 } }
    );
    try expectLoadError(error.Overflow,
        \\{ "request": { "anthropic_idle_timeout_ms": 99999999999999999999 } }
    );
    try expectLoadError(error.Overflow,
        \\{ "bash": { "timeout_ms": 1.8446744073709552e19 } }
    );
    try expectLoadError(error.Overflow,
        \\{ "request": { "openai_idle_timeout_ms": 18446744073709551616.0 } }
    );

    var config = try loadDataForTest(
        \\{ "bash": { "timeout_ms": 3e5 } }
    );
    defer config.deinit(std.testing.allocator);
    try std.testing.expectEqual(@as(u64, 300_000), config.bash.timeout_ms);
    try std.testing.expect(config.bash_timeout_ms_dropped == null);
}

test "load fills missing fields and sections from defaults" {
    var partial = try loadDataForTest(
        \\{ "request": { "attempts_max": 7 } }
    );
    defer partial.deinit(std.testing.allocator);
    try std.testing.expectEqual(@as(u32, 7), partial.retry.attempts_max);
    try std.testing.expectEqual(
        accounts.Registry.timeouts_default.get(.anthropic).connect_ms,
        partial.timeouts.get(.anthropic).connect_ms,
    );
    try std.testing.expectEqual(
        retry_default.backoff.delay_ms_initial,
        partial.retry.backoff.delay_ms_initial,
    );
    try std.testing.expectEqual(bash_default.lines_max, partial.bash.lines_max);
    try std.testing.expectEqual(bash_default.bytes_max, partial.bash.bytes_max);
    try std.testing.expectEqual(bash_default.timeout_ms, partial.bash.timeout_ms);

    var empty = try loadDataForTest("{}");
    defer empty.deinit(std.testing.allocator);
    for (std.enums.values(accounts.Account.Vendor)) |vendor| {
        try std.testing.expectEqual(
            accounts.Registry.timeouts_default.get(vendor),
            empty.timeouts.get(vendor),
        );
    }
    try std.testing.expectEqual(retry_default.attempts_max, empty.retry.attempts_max);
    try std.testing.expectEqual(@as(usize, 0), empty.user_instructions.files().len);
}

test "load reads the required skills in file order" {
    var config = try loadDataForTest(
        \\{ "required_skills": [{ "glob": "**/*.zig", "skill": "zig-style" },
        \\  { "glob": "src/**/*.ts", "skill": "ts-style" }] }
    );
    defer config.deinit(std.testing.allocator);
    try std.testing.expectEqual(@as(usize, 2), config.required_skills.len);
    try std.testing.expectEqualStrings("**/*.zig", config.required_skills[0].glob);
    try std.testing.expectEqualStrings("zig-style", config.required_skills[0].skill);
    try std.testing.expectEqualStrings("src/**/*.ts", config.required_skills[1].glob);
    try std.testing.expectEqualStrings("ts-style", config.required_skills[1].skill);

    try expectLoadError(error.MissingField,
        \\{ "required_skills": [{ "glob": "**/*.zig" }] }
    );
    try expectLoadError(error.UnexpectedToken,
        \\{ "required_skills": [{ "glob": "**/*.zig", "skill": ["zig-style"] }] }
    );

    var empty = try loadDataForTest("{}");
    defer empty.deinit(std.testing.allocator);
    try std.testing.expectEqual(@as(usize, 0), empty.required_skills.len);
}

test "load resolves default_effort, dropping an unknown level" {
    var config = try loadDataForTest(
        \\{ "default_effort": "max" }
    );
    defer config.deinit(std.testing.allocator);
    try std.testing.expectEqual(core.Provider.Effort.max, config.effort_default.?);
    try std.testing.expect(config.effort_dropped == null);

    var dropped = try loadDataForTest(
        \\{ "default_effort": "enormous" }
    );
    defer dropped.deinit(std.testing.allocator);
    try std.testing.expect(dropped.effort_default == null);
    try std.testing.expectEqualStrings("enormous", dropped.effort_dropped.?);

    var empty = try loadDataForTest("{}");
    defer empty.deinit(std.testing.allocator);
    try std.testing.expect(empty.effort_default == null);
    try std.testing.expect(empty.effort_dropped == null);
}

test "load resolves the animation, and an unknown name keeps the default and is reported" {
    var config = try loadDataForTest(
        \\{ "interface": { "animation": "sweep" } }
    );
    defer config.deinit(std.testing.allocator);
    try std.testing.expectEqual(Settings.Animation.sweep, config.animation);
    try std.testing.expect(config.animation_dropped == null);

    var empty = try loadDataForTest("{}");
    defer empty.deinit(std.testing.allocator);
    try std.testing.expectEqual((Settings{}).animation, empty.animation);
    try std.testing.expect(empty.animation_dropped == null);

    var dropped = try loadDataForTest(
        \\{ "interface": { "animation": "bounce" } }
    );
    defer dropped.deinit(std.testing.allocator);
    try std.testing.expectEqual((Settings{}).animation, dropped.animation);
    var report = try dropped.reports(std.testing.allocator, .{
        .effort = .high,
        .required_capped = false,
    });
    defer report.deinit(std.testing.allocator);
    try std.testing.expectEqual(@as(usize, 1), report.events().len);
    const unknown = report.events()[0].animation_unknown;
    try std.testing.expectEqualStrings("bounce", unknown.value);
    try std.testing.expectEqual((Settings{}).animation, unknown.used);
}

test "a configured name must be a JSON string" {
    try expectLoadError(error.UnexpectedToken,
        \\{ "user_instructions": { "path": "instructions.md" } }
    );
    try expectLoadError(error.UnexpectedToken,
        \\{ "user_instructions": [{ "path": ["one.md", "two.md"] }] }
    );
    try expectLoadError(error.UnexpectedToken,
        \\{ "user_instructions": [{ "path": [105, 110, 115, 116, 114] }] }
    );
    try expectLoadError(error.MissingField,
        \\{ "user_instructions": [{}] }
    );
}

test "load applies the known keys and reports the unknown ones" {
    var config = try loadDataForTest(
        \\{ "request": { "connect_timeout_ms": 42, "connect_timeout": 9 },
        \\  "user_instructions": [{ "path": "missing.md", "pth": "other.md" }],
        \\  "future": { "x": 1 }, "default_effot": "high" }
    );
    defer config.deinit(std.testing.allocator);
    try std.testing.expectEqual(@as(u64, 42), config.timeouts.get(.anthropic).connect_ms);
    try std.testing.expectEqual(@as(usize, 4), config.unknown_keys.len);
    try std.testing.expectEqualStrings("request.connect_timeout", config.unknown_keys[0]);
    try std.testing.expectEqualStrings("user_instructions[0].pth", config.unknown_keys[1]);
    try std.testing.expectEqualStrings("future", config.unknown_keys[2]);
    try std.testing.expectEqualStrings("default_effot", config.unknown_keys[3]);
    try std.testing.expect(!config.unknown_keys_omitted);
}

test "load reads the servers in order, drops a trailing slash, and reports unknown keys" {
    var config = try loadDataForTest(
        \\{ "servers": {
        \\    "llama": { "base_url": "http://studio.tailnet.ts.net:8080/v1/",
        \\      "efforts": { "low": "low", "high": "", "max": "xhigh", "medum": "medium" } },
        \\    "ll/ama": { "base_url": "http://a/v1" },
        \\    "mlx": { "base_url": "http://studio.tailnet.ts.net:8000/v1", "api": "messages" } },
        \\  "local": { "base_url": "http://studio.tailnet.ts.net:8080/v1" } }
    );
    defer config.deinit(std.testing.allocator);
    try std.testing.expectEqual(@as(usize, 2), config.servers.len);
    const llama = &config.servers[0];
    try std.testing.expectEqualStrings("llama", llama.name);
    try std.testing.expectEqualStrings("http://studio.tailnet.ts.net:8080/v1", llama.base_url);
    try std.testing.expectEqualStrings("low", llama.efforts.get(.low).?);
    try std.testing.expectEqualStrings("xhigh", llama.efforts.get(.max).?);
    try std.testing.expect(llama.efforts.get(.high) == null);
    try std.testing.expect(llama.efforts.get(.medium) == null);
    try std.testing.expectEqualStrings("mlx", config.servers[1].name);
    try std.testing.expect(config.servers[1].levels().eql(.full));
    try std.testing.expectEqual(@as(usize, 4), config.unknown_keys.len);
    try std.testing.expectEqualStrings("servers.llama.efforts.medum", config.unknown_keys[0]);
    try std.testing.expectEqualStrings("servers.ll/ama", config.unknown_keys[1]);
    try std.testing.expectEqualStrings("servers.mlx.api", config.unknown_keys[2]);
    try std.testing.expectEqualStrings("local", config.unknown_keys[3]);
}

test "a server without a base URL leaves the whole file unread" {
    try expectLoadError(error.MissingField, "{ \"servers\": { \"llama\": {} } }");
    try expectLoadError(
        error.MissingField,
        "{ \"servers\": { \"llama\": { \"base_url\": \"/\" } } }",
    );
}

test "the unknown-key report is bounded" {
    var data: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer data.deinit();
    try data.writer.writeAll("{");
    for (0..unknown_keys_max + 5) |index| {
        if (index > 0) try data.writer.writeAll(",");
        try data.writer.print("\"key{d}\":1", .{index});
    }
    try data.writer.writeAll("}");

    var config = try loadDataForTest(data.written());
    defer config.deinit(std.testing.allocator);
    try std.testing.expectEqual(@as(usize, unknown_keys_max), config.unknown_keys.len);
    try std.testing.expect(config.unknown_keys_omitted);
}

test "the scan reaches an entry past the instruction-file cap" {
    var data: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer data.deinit();
    try data.writer.writeAll(
        \\{ "user_instructions": [
    );
    for (0..discovery.instructions.files_max + 1) |index| {
        try data.writer.print("{{\"path\":\"f{d}.md\"}},", .{index});
    }
    try data.writer.writeAll(
        \\{ "path": "last.md", "typo": 1 }] }
    );

    var config = try loadDataForTest(data.written());
    defer config.deinit(std.testing.allocator);
    try std.testing.expectEqual(@as(usize, 1), config.unknown_keys.len);
    try std.testing.expectEqualStrings(
        std.fmt.comptimePrint(
            "user_instructions[{d}].typo",
            .{discovery.instructions.files_max + 1},
        ),
        config.unknown_keys[0],
    );
    try std.testing.expect(!config.unknown_keys_omitted);
}

test "the config document names the file, each key, and each limit, and its example loads clean" {
    const gpa = std.testing.allocator;
    var config = try loadDataForTest("{}");
    defer config.deinit(gpa);

    const text = try config.document(gpa, .xhigh);
    defer gpa.free(text);
    try std.testing.expect(std.mem.find(u8, text, config.path) != null);
    for (leaves) |leaf| {
        const line = try gpa.print("- `{s}` — {s}", .{ leaf.path, leaf.type_name });
        defer gpa.free(line);
        try std.testing.expect(std.mem.find(u8, text, line) != null);
    }
    const stated_keys = [_][]const u8{
        std.fmt.comptimePrint(
            "- `bash.timeout_ms` — integer, default: {d}.",
            .{bash_default.timeout_ms},
        ),
        "- `default_effort` — string, default: unset.",
        "- `interface.verbose` — boolean, default: false.",
        "- `interface.animation` — string, default: orbit.",
        "- `session.resume` — boolean, default: false.",
        "- `session.retain` — boolean, default: false.",
        std.fmt.comptimePrint(
            "- `session.retention_days` — integer, default: {d}.",
            .{session_retention_days_default},
        ),
        "- `user_instructions[].path` — string, required.",
    };
    for (stated_keys) |line| try std.testing.expect(std.mem.find(u8, text, line) != null);
    try std.testing.expect(std.mem.find(u8, text, effort_levels) != null);
    try std.testing.expect(std.mem.find(u8, text, "uses xhigh.") != null);
    for (&accounts.Account.table) |*row| {
        const setting = row.setting() orelse continue;
        const line = try gpa.print("- `{s}`: {s}\n", .{ row.id, setting });
        defer gpa.free(line);
        try std.testing.expect(std.mem.find(u8, text, line) != null);
    }
    try std.testing.expect(std.mem.find(u8, text, std.fmt.comptimePrint(
        "count must be from {d} to {d}",
        .{ Settings.window_pages_min, Settings.window_pages_max },
    )) != null);
    try std.testing.expect(std.mem.find(u8, text, std.fmt.comptimePrint(
        "at most {d} files",
        .{discovery.instructions.files_max},
    )) != null);

    var from_example = try loadDataForTest(example);
    defer from_example.deinit(gpa);
    try std.testing.expectEqual(@as(usize, 0), from_example.unknown_keys.len);
    try std.testing.expect(from_example.effort_dropped == null);
    try std.testing.expectEqual(core.Provider.Effort.high, from_example.effort_default.?);
    try std.testing.expectEqual(@as(u32, 5), from_example.retry.attempts_max);
    try std.testing.expectEqual(@as(u64, 300_000), from_example.bash.timeout_ms);
    try std.testing.expectEqual(@as(usize, 12), from_example.window_pages);
    try std.testing.expect(!from_example.verbose);
}

test "load resolves user instruction paths against the config directory in order" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var tree: testing.Tree = try .init();
    defer tree.deinit();

    var drinky_directory = try tree.tmp.dir.createDirPathOpen(io, ".drinky", .{});
    defer drinky_directory.close(io);
    try drinky_directory.writeFile(io, .{
        .sub_path = "config.json",
        .data =
        \\{ "user_instructions": [
        \\  { "path": "second\u002emd" },
        \\  { "path": "first.md" },
        \\  { "path": "missing.md" }
        \\] }
        ,
    });
    try drinky_directory.writeFile(io, .{ .sub_path = "first.md", .data = "First.\n" });
    try drinky_directory.writeFile(io, .{ .sub_path = "second.md", .data = "Second.\n" });
    const home = tree.root;

    var config = try loadForTest(gpa, io, home);
    defer config.deinit(gpa);
    const files = config.user_instructions.files();
    try std.testing.expectEqual(@as(usize, 2), files.len);
    const second_path = try std.Io.Dir.path.join(gpa, &.{ home, ".drinky", "second.md" });
    defer gpa.free(second_path);
    const first_path = try std.Io.Dir.path.join(gpa, &.{ home, ".drinky", "first.md" });
    defer gpa.free(first_path);
    try std.testing.expectEqualStrings(second_path, files[0].path);
    try std.testing.expectEqualStrings("Second.\n", files[0].content);
    try std.testing.expectEqualStrings(first_path, files[1].path);
    try std.testing.expectEqualStrings("First.\n", files[1].content);
    const events = config.user_instructions.reports.events();
    try std.testing.expectEqual(@as(usize, 1), events.len);
    const missing = events[0].instruction_report.problem.missing;
    try std.testing.expect(std.mem.endsWith(u8, missing, "missing.md"));
}

test "load accepts an absolute path to user instructions" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var tree: testing.Tree = try .init();
    defer tree.deinit();

    var drinky_directory = try tree.tmp.dir.createDirPathOpen(io, ".drinky", .{});
    defer drinky_directory.close(io);
    try tree.write("instructions.md", "Use the configured absolute path.");
    const instructions_path = try tree.path("instructions.md");
    const config_data = try std.json.Stringify.valueAlloc(gpa, .{
        .user_instructions = &.{.{ .path = instructions_path }},
    }, .{});
    defer gpa.free(config_data);
    try drinky_directory.writeFile(io, .{ .sub_path = "config.json", .data = config_data });
    const home = tree.root;

    var config = try loadForTest(gpa, io, home);
    defer config.deinit(gpa);
    const files = config.user_instructions.files();
    try std.testing.expectEqualStrings(instructions_path, files[0].path);
    try std.testing.expectEqualStrings("Use the configured absolute path.", files[0].content);
}

test "an absent config file loads the built-in defaults" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var tree: testing.Tree = try .init();
    defer tree.deinit();

    const home = tree.root;
    var config = try loadForTest(gpa, io, home);
    defer config.deinit(gpa);
    try std.testing.expectEqual(
        accounts.Registry.timeouts_default.get(.anthropic).connect_ms,
        config.timeouts.get(.anthropic).connect_ms,
    );
    try std.testing.expectEqual(@as(usize, 0), config.user_instructions.files().len);
    try std.testing.expectEqual(@as(usize, 0), config.user_instructions.reports.events().len);
    try std.testing.expect(!config.verbose);
}

test "a file that Drinky cannot parse keeps every default and its error" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var tree: testing.Tree = try .init();
    defer tree.deinit();
    var drinky_directory = try tree.tmp.dir.createDirPathOpen(io, ".drinky", .{});
    defer drinky_directory.close(io);
    const home = tree.root;

    const cases = [_]struct { data: []const u8, err: LoadError }{
        .{ .data = "{ \"bash\": { \"timeout_ms\": 5000, } }", .err = error.SyntaxError },
        .{ .data = "{ \"bash\": { \"timeout_ms\": true } }", .err = error.UnexpectedToken },
        .{ .data = "{ \"bash\": { \"timeout_ms\": -1 } }", .err = error.Overflow },
    };
    for (cases) |case| {
        try drinky_directory.writeFile(io, .{ .sub_path = "config.json", .data = case.data });
        var config = try loadForTest(gpa, io, home);
        defer config.deinit(gpa);
        try std.testing.expectEqual(@as(?LoadError, case.err), config.load_error);
        try std.testing.expectEqual(bash_default.timeout_ms, config.bash.timeout_ms);
        try std.testing.expect(!config.verbose);
        try std.testing.expect(std.mem.endsWith(u8, config.path, "config.json"));
    }
}

fn checkLoadAllocationFailure(gpa: std.mem.Allocator, io: std.Io, home: []const u8) !void {
    var config = try loadForTest(gpa, io, home);
    defer config.deinit(gpa);
    try std.testing.expectEqual(@as(usize, 1), config.user_instructions.files().len);
    try std.testing.expectEqual(@as(usize, 1), config.user_instructions.reports.events().len);
    try std.testing.expect(config.effort_dropped != null);
    try std.testing.expect(config.animation_dropped != null);
    try std.testing.expectEqual(@as(usize, 4), config.unknown_keys.len);
    try std.testing.expectEqualStrings("xhigh", config.servers[0].efforts.get(.high).?);
    var reports_result = try config.reports(gpa, .{ .effort = .xhigh, .required_capped = false });
    defer reports_result.deinit(gpa);
    const text = try config.document(gpa, .xhigh);
    defer gpa.free(text);
}

test "the config load frees every partial allocation" {
    const io = std.testing.io;
    var tree: testing.Tree = try .init();
    defer tree.deinit();

    var drinky_directory = try tree.tmp.dir.createDirPathOpen(io, ".drinky", .{});
    defer drinky_directory.close(io);
    try drinky_directory.writeFile(io, .{ .sub_path = "first.md", .data = "First.\n" });
    try drinky_directory.writeFile(io, .{
        .sub_path = "config.json",
        .data =
        \\{ "user_instructions": [{ "path": "first.md" }, { "path": "missing.md" }],
        \\  "future": { "openai-api-key": "nope" }, "default_effort": "nope",
        \\  "unknown": 1, "interface": { "transcript_mode": "unknown", "animation": "nope" },
        \\  "servers": { "llama": { "base_url": "http://studio:8080/v1/",
        \\    "efforts": { "low": "low", "high": "xhigh", "medum": "x" } } } }
        ,
    });
    const home = tree.root;

    try std.testing.checkAllAllocationFailures(
        core.testing.no_resize_allocator,
        checkLoadAllocationFailure,
        .{ io, home },
    );
}
