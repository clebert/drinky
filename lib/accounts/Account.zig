const std = @import("std");

const providers = @import("providers");

const Metadata = @import("Metadata.zig");

const Account = @This();

id: []const u8,
vendor: Vendor,
dialect: Dialect,
credential: Credential,
model_source: ModelSource,
metadata_provider: ?Metadata.Provider,
usage: Usage,

pub const Vendor = enum {
    anthropic,
    openai,
    xai,
    openrouter,
    deepseek,
    thinkingmachines,
    server,
    mistral,

    pub fn label(self: Vendor) []const u8 {
        return switch (self) {
            .anthropic => "Anthropic",
            .openai => "OpenAI",
            .xai => "xAI",
            .openrouter => "OpenRouter",
            .deepseek => "DeepSeek",
            .thinkingmachines => "Thinking Machines",
            .server => "server",
            .mistral => "Mistral AI",
        };
    }
};

const Dialect = union(enum) {
    responses: Responses,
    messages: Messages,

    const Responses = struct {
        base_url: BaseUrl,
        codex: bool = false,
        switches: providers.Responses.Switches = .{},
    };

    const Messages = struct {
        base_url: []const u8,
        identity: providers.Messages.Identity,
        switches: providers.Messages.Switches = .{},
    };
};

const BaseUrl = union(enum) {
    fixed: []const u8,
    configured,
};

pub const Credential = union(enum) {
    login: Login,
    key,
};

pub const Login = enum { claude, console, chatgpt, codex, grok };

const ModelSource = enum {
    messages,
    chatgpt,
    codex,
    responses,
    tinker,
    mistral,
    openrouter,
    server,
};

const Usage = union(enum) {
    none,
    head,
    xai_billing: []const u8,
    openrouter_credits: []const u8,
    deepseek_balance: []const u8,
};

const xai_billing_url = "https://cli-chat-proxy.grok.com/v1/billing?format=credits";
const openrouter_credits_url = "https://openrouter.ai/api/v1/credits";
const deepseek_balance_url = "https://api.deepseek.com/user/balance";

const anthropic_base_url = "https://api.anthropic.com/v1";
const openai_base_url = "https://api.openai.com/v1";
const tinker_base_url = "https://tinker.thinkingmachines.dev/services/tinker-prod/anthropic/api/v1";

pub const table = [_]Account{
    .{
        .id = "anthropic-claude",
        .vendor = .anthropic,
        .dialect = .{ .messages = .{ .base_url = anthropic_base_url, .identity = .subscription } },
        .credential = .{ .login = .claude },
        .model_source = .messages,
        .metadata_provider = .anthropic,
        .usage = .head,
    },
    .{
        .id = "anthropic-console",
        .vendor = .anthropic,
        .dialect = .{ .messages = .{ .base_url = anthropic_base_url, .identity = .console } },
        .credential = .{ .login = .console },
        .model_source = .messages,
        .metadata_provider = .anthropic,
        .usage = .none,
    },
    .{
        .id = "anthropic",
        .vendor = .anthropic,
        .dialect = .{ .messages = .{ .base_url = anthropic_base_url, .identity = .api_key } },
        .credential = .key,
        .model_source = .messages,
        .metadata_provider = .anthropic,
        .usage = .none,
    },
    .{
        .id = "openai-chatgpt",
        .vendor = .openai,
        .dialect = .{ .responses = .{
            .base_url = .{ .fixed = openai_base_url },
            .switches = .{ .chatgpt = true },
        } },
        .credential = .{ .login = .chatgpt },
        .model_source = .chatgpt,
        .metadata_provider = .openai_chatgpt,
        .usage = .head,
    },
    .{
        .id = "openai-codex",
        .vendor = .openai,
        .dialect = .{ .responses = .{
            .base_url = .{ .fixed = "https://chatgpt.com/backend-api/codex" },
            .codex = true,
            .switches = .{ .system_message = true },
        } },
        .credential = .{ .login = .codex },
        .model_source = .codex,
        .metadata_provider = .openai_codex,
        .usage = .head,
    },
    .{
        .id = "openai",
        .vendor = .openai,
        .dialect = .{ .responses = .{
            .base_url = .{ .fixed = openai_base_url },
            .switches = .{ .system_message = true },
        } },
        .credential = .key,
        .model_source = .responses,
        .metadata_provider = .openai,
        .usage = .none,
    },
    .{
        .id = "xai-grok",
        .vendor = .xai,
        .dialect = .{ .responses = .{ .base_url = .{ .fixed = "https://api.x.ai/v1" } } },
        .credential = .{ .login = .grok },
        .model_source = .responses,
        .metadata_provider = .xai,
        .usage = .{ .xai_billing = xai_billing_url },
    },
    .{
        .id = "xai",
        .vendor = .xai,
        .dialect = .{ .responses = .{ .base_url = .{ .fixed = "https://api.x.ai/v1" } } },
        .credential = .key,
        .model_source = .responses,
        .metadata_provider = .xai,
        .usage = .none,
    },
    .{
        .id = "openrouter",
        .vendor = .openrouter,
        .dialect = .{ .responses = .{
            .base_url = .{ .fixed = "https://openrouter.ai/api/v1" },
            .switches = .{ .plain_reasoning = true, .require_parameters = true },
        } },
        .credential = .key,
        .model_source = .openrouter,
        .metadata_provider = null,
        .usage = .{ .openrouter_credits = openrouter_credits_url },
    },
    .{
        .id = "deepseek",
        .vendor = .deepseek,
        .dialect = .{ .responses = .{
            .base_url = .{ .fixed = "https://api.deepseek.com/v1" },
            .switches = .{ .plain_reasoning = true },
        } },
        .credential = .key,
        .model_source = .responses,
        .metadata_provider = .deepseek,
        .usage = .{ .deepseek_balance = deepseek_balance_url },
    },
    .{
        .id = "thinkingmachines",
        .vendor = .thinkingmachines,
        .dialect = .{ .messages = .{
            .base_url = tinker_base_url,
            .identity = .api_key,
            .switches = .{ .unsigned_thinking = true },
        } },
        .credential = .key,
        .model_source = .tinker,
        .metadata_provider = .thinkingmachines,
        .usage = .none,
    },
    .{
        .id = "server",
        .vendor = .server,
        .dialect = .{ .responses = .{
            .base_url = .configured,
            .switches = .{ .plain_reasoning = true, .empty_message = true },
        } },
        .credential = .key,
        .model_source = .server,
        .metadata_provider = null,
        .usage = .none,
    },
    .{
        .id = "mistral",
        .vendor = .mistral,
        .dialect = .{ .responses = .{
            .base_url = .{ .fixed = "https://api.mistral.ai/v1" },
            .switches = .{ .plain_reasoning = true },
        } },
        .credential = .key,
        .model_source = .mistral,
        .metadata_provider = .mistral,
        .usage = .none,
    },
};

comptime {
    for (&table) |*row| {
        const login: ?Login = switch (row.credential) {
            .login => |flow| flow,
            .key => null,
        };
        const fetchable = switch (row.model_source) {
            .messages => row.dialect == .messages and
                (row.credential == .key or login == .claude or login == .console),
            .chatgpt => login == .chatgpt,
            .codex => login == .codex,
            .responses => row.credential == .key or login == .grok,
            .tinker => row.dialect == .messages and row.credential == .key,
            .mistral => row.dialect == .responses and row.credential == .key,
            .openrouter, .server => row.credential == .key,
        };
        if (!fetchable) {
            @compileError("The model source of a row must match its dialect and its credential.");
        }
        if (row.model_source == .openrouter and row.vendor != .openrouter) {
            @compileError("Only an OpenRouter row can take the OpenRouter model list.");
        }
        const merged = switch (row.model_source) {
            .messages, .chatgpt, .codex, .responses, .tinker, .mistral => true,
            .openrouter, .server => false,
        };
        if (merged != (row.metadata_provider != null)) {
            @compileError("A row names a models.dev provider exactly when it merges its list.");
        }
        const configured = switch (row.dialect) {
            .responses => |responses| responses.base_url == .configured,
            .messages => false,
        };
        if (configured != (row.hostsServers() and row.vendor == .server)) {
            @compileError("Only the server row takes a configured base URL and the server lists.");
        }
    }
}

pub const server_row: usize = for (&table, 0..) |*row, position| {
    if (row.hostsServers()) break position;
} else unreachable;

pub fn index(id: []const u8) ?usize {
    for (&table, 0..) |*account, position| {
        if (std.mem.eql(u8, account.id, id)) return position;
    }
    return null;
}

pub fn hostsServers(self: *const Account) bool {
    return switch (self.model_source) {
        .server => true,
        .messages, .chatgpt, .codex, .responses, .tinker, .mistral, .openrouter => false,
    };
}

pub fn hasLogin(self: *const Account) bool {
    return self.credential == .login;
}

pub fn requiresOutputLimit(self: *const Account) bool {
    return switch (self.dialect) {
        .messages => true,
        .responses => false,
    };
}

pub fn systemHeader(self: *const Account) ?[]const u8 {
    return switch (self.dialect) {
        .messages => |messages| messages.identity.systemHeader(),
        .responses => null,
    };
}

test "a key uses its models.dev provider id and a login names its route or product" {
    for (&table, 0..) |*account, position| {
        const expected = switch (account.credential) {
            .key => @tagName(account.vendor),
            .login => |flow| switch (flow) {
                .claude => "anthropic-claude",
                .console => "anthropic-console",
                .chatgpt => "openai-chatgpt",
                .codex => "openai-codex",
                .grok => "xai-grok",
            },
        };
        const provider: ?[]const u8 = switch (account.credential) {
            .key => switch (account.vendor) {
                .anthropic, .openai, .xai, .deepseek, .thinkingmachines, .mistral => account.id,
                .openrouter, .server => null,
            },
            .login => |flow| switch (flow) {
                .claude, .console => "anthropic",
                .chatgpt => "openai-chatgpt",
                .codex => "openai-codex",
                .grok => "xai",
            },
        };
        try std.testing.expectEqualStrings(expected, account.id);
        try std.testing.expectEqual(position, index(account.id).?);
        const named: ?[]const u8 = if (account.metadata_provider) |known| known.id() else null;
        try std.testing.expectEqualDeep(provider, named);
    }
    try std.testing.expectEqual(@as(usize, 13), table.len);
    try std.testing.expect(index("anthropic_claude") == null);
    try std.testing.expect(index("anthropic-claude/claude-fable-5-1") == null);
    try std.testing.expect(index("") == null);
}

test "each Responses row takes the switches of its vendor, and only openai-codex is Codex" {
    for (&table) |*account| {
        const options = switch (account.dialect) {
            .responses => |responses| responses,
            .messages => continue,
        };
        const plain = switch (account.vendor) {
            .openrouter, .deepseek, .mistral, .server => true,
            .anthropic, .openai, .xai, .thinkingmachines => false,
        };
        const routed = switch (account.vendor) {
            .openrouter => true,
            .anthropic, .openai, .xai, .deepseek, .thinkingmachines, .mistral, .server => false,
        };
        const system_message = switch (account.vendor) {
            .openai => account.model_source != .chatgpt,
            .anthropic, .xai, .openrouter, .deepseek, .thinkingmachines, .mistral, .server => false,
        };
        const empty_message = switch (account.vendor) {
            .server => true,
            .anthropic, .openai, .xai, .openrouter, .deepseek, .thinkingmachines, .mistral => false,
        };
        const switches = options.switches;
        try std.testing.expectEqual(account.model_source == .chatgpt, switches.chatgpt);
        try std.testing.expectEqual(plain, switches.plain_reasoning);
        try std.testing.expectEqual(routed, switches.require_parameters);
        try std.testing.expectEqual(system_message, switches.system_message);
        try std.testing.expectEqual(empty_message, switches.empty_message);
        try std.testing.expectEqual(std.mem.eql(u8, account.id, "openai-codex"), options.codex);
    }
}

test "only Thinking Machines replays unsigned thinking" {
    for (&table) |*account| {
        const options = switch (account.dialect) {
            .messages => |messages| messages,
            .responses => continue,
        };
        const unsigned = account.vendor == .thinkingmachines;
        try std.testing.expectEqual(unsigned, options.switches.unsigned_thinking);
    }
}

test "a usage source belongs to the plan and the pool accounts alone" {
    for (&table) |*account| {
        const expected: std.meta.Tag(Usage) = switch (account.credential) {
            .login => |flow| switch (flow) {
                .claude, .chatgpt, .codex => .head,
                .console => .none,
                .grok => .xai_billing,
            },
            .key => switch (account.vendor) {
                .openrouter => .openrouter_credits,
                .deepseek => .deepseek_balance,
                .anthropic, .openai, .xai, .thinkingmachines, .mistral, .server => .none,
            },
        };
        try std.testing.expectEqual(expected, std.meta.activeTag(account.usage));
    }
}
