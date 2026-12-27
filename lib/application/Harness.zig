const std = @import("std");

const accounts = @import("accounts");
const core = @import("core");
const tools = @import("tools");

const Config = @import("Config.zig");
const describe = @import("describe.zig");
const discovery = @import("discovery/root.zig");
const Reports = @import("Reports.zig");
const sandbox = @import("sandbox.zig");
const system_prompt = @import("system_prompt.zig");

const Harness = @This();

directories: accounts.json_store.Directories,
environ: std.process.Environ,
surface: discovery.skills.Skill.Surface,
frontend: Frontend,
executable: ?[]const u8,
loaded: Loaded,
skill_guard: tools.SkillGuard,
tool_registry: tools.Registry,

const reference = @import("reference.zig");

pub const Options = struct {
    directories: accounts.json_store.Directories,
    environ: std.process.Environ,
    surface: discovery.skills.Skill.Surface,
    frontend: Frontend,
    executable: ?[]const u8 = null,
    mode: tools.RunMode,
};

pub const Frontend = struct {
    instructions: []const u8,
    reference: []const u8,
    context_warning: @FieldType(core.Session.Options, "context_warning"),
};

pub const Loaded = struct {
    config: Config,
    project_instructions: discovery.instructions.Result,
    skill_registry: discovery.skills.Registry,
    required_missing: std.ArrayList(Config.RequiredSkill),
    required_capped: bool,
    sandbox_arena: std.heap.ArenaAllocator,
    sandbox_policy: ?tools.Sandbox,
    sandbox_reports: Reports,
    system: []const u8,
    document: ?[]const u8,

    pub fn deinit(self: *Loaded, gpa: std.mem.Allocator) void {
        if (self.document) |document| gpa.free(document);
        gpa.free(self.system);
        self.sandbox_arena.deinit();
        self.required_missing.deinit(gpa);
        self.skill_registry.deinit();
        self.project_instructions.deinit();
        self.config.deinit(gpa);
    }
};

pub fn init(self: *Harness, gpa: std.mem.Allocator, io: std.Io, options: *const Options) !void {
    const instructions = try gpa.dupe(u8, options.frontend.instructions);
    errdefer gpa.free(instructions);
    const frontend_reference = try gpa.dupe(u8, options.frontend.reference);
    errdefer gpa.free(frontend_reference);
    const executable = if (options.executable) |path| try gpa.dupe(u8, path) else null;
    errdefer if (executable) |path| gpa.free(path);
    self.directories = options.directories;
    self.environ = options.environ;
    self.surface = options.surface;
    self.frontend = .{
        .instructions = instructions,
        .reference = frontend_reference,
        .context_warning = options.frontend.context_warning,
    };
    self.executable = executable;
    self.skill_guard = .{ .working_directory = options.directories.working_directory };
    self.tool_registry = .{
        .mode = options.mode,
        .host = .{ .io = io, .environ = options.environ, .executable = executable },
        .skill_guard = &self.skill_guard,
    };
    self.loaded = try self.load(gpa, io, &self.skill_guard);
    self.link();
}

pub fn deinit(self: *Harness, gpa: std.mem.Allocator) void {
    self.loaded.deinit(gpa);
    if (self.executable) |path| gpa.free(path);
    gpa.free(self.frontend.reference);
    gpa.free(self.frontend.instructions);
}

pub fn replace(
    self: *Harness,
    gpa: std.mem.Allocator,
    io: std.Io,
    loaded: Loaded,
    guard: *const tools.SkillGuard,
) void {
    self.skill_guard.replace(io, guard.rules());
    self.loaded.deinit(gpa);
    self.loaded = loaded;
    self.link();
}

pub fn session(
    self: *Harness,
    gpa: std.mem.Allocator,
    io: std.Io,
    sink: core.Session.Sink,
) core.Session {
    return .init(gpa, io, &.{
        .sink = sink,
        .runner = self.tool_registry.runner(),
        .tools = self.tool_registry.offered(),
        .handoff_request = "Write a self-contained handoff addressed to the next agent. " ++
            "Include the original goal, user decisions, constraints, completed work, " ++
            "relevant files, verification results, outstanding questions and next steps. " ++
            "Reply with the handoff only. Do not call tools.",
        .context_warning = self.frontend.context_warning,
    });
}

fn link(self: *Harness) void {
    const host = &self.tool_registry.host;
    host.bash = self.loaded.config.bash;
    host.document = self.loaded.document;
    host.sandbox = if (self.loaded.sandbox_policy) |*policy| policy else null;
}

pub fn load(
    self: *const Harness,
    gpa: std.mem.Allocator,
    io: std.Io,
    guard: *tools.SkillGuard,
) error{ OutOfMemory, Canceled }!Loaded {
    const directories = &self.directories;
    const cwd = directories.working_directory;
    var config = try Config.load(gpa, io, directories);
    errdefer config.deinit(gpa);
    if (self.tool_registry.mode == .isolated) return .{
        .config = config,
        .project_instructions = .init(gpa, .project),
        .skill_registry = .init(gpa),
        .required_missing = .empty,
        .required_capped = false,
        .sandbox_arena = .init(gpa),
        .sandbox_policy = null,
        .sandbox_reports = .{ .subject = .sandbox },
        .system = try system_prompt.isolated(gpa, &.{
            .current_time = std.Io.Clock.real.now(io),
            .frontend_instructions = self.frontend.instructions,
            .user_instructions = config.user_instructions.files(),
        }),
        .document = null,
    };
    var project_instructions = try discovery.instructions.discover(gpa, io, cwd);
    errdefer project_instructions.deinit();

    const user_skills = try std.Io.Dir.path.resolve(
        gpa,
        &.{ cwd, directories.home, ".agents", "skills" },
    );
    defer gpa.free(user_skills);
    var skill_registry = try discovery.skills.discover(gpa, io, &.{
        .user_root = user_skills,
        .project_start = cwd,
        .project_root = project_instructions.projectRoot(),
    });
    errdefer skill_registry.deinit();
    var required_missing: std.ArrayList(Config.RequiredSkill) = .empty;
    errdefer required_missing.deinit(gpa);
    const required_capped = try resolveRequiredSkills(gpa, &.{
        .config = &config,
        .skill_registry = &skill_registry,
        .guard = guard,
        .missing = &required_missing,
    });
    var sandbox_arena: std.heap.ArenaAllocator = .init(gpa);
    errdefer sandbox_arena.deinit();
    const setup = try sandbox.policy(sandbox_arena.allocator(), io, &.{
        .directories = directories,
        .root = project_instructions.projectRoot() orelse cwd,
        .environ = self.environ,
    });
    const system = try system_prompt.compose(gpa, &.{
        .current_time = std.Io.Clock.real.now(io),
        .frontend_instructions = self.frontend.instructions,
        .working_directory = cwd,
        .commands = if (self.tool_registry.mode == .read_only) null else .{
            .bash_timeout_ms = config.bash.timeout_ms,
            .sandbox = if (setup.sandbox) |*policy| policy else null,
        },
        .user_instructions = config.user_instructions.files(),
        .project_instructions = &project_instructions,
        .skills = skill_registry.items(),
        .required_skills = guard.rules(),
        .surface = self.surface,
    });
    errdefer gpa.free(system);
    const document = try describe.compose(gpa, &.{
        .config = &config,
        .effort_default = reference.effort_default,
        .frontend_reference = self.frontend.reference,
    });
    return .{
        .config = config,
        .project_instructions = project_instructions,
        .skill_registry = skill_registry,
        .required_missing = required_missing,
        .required_capped = required_capped,
        .sandbox_arena = sandbox_arena,
        .sandbox_policy = setup.sandbox,
        .sandbox_reports = setup.reports,
        .system = system,
        .document = document,
    };
}

fn resolveRequiredSkills(
    gpa: std.mem.Allocator,
    resolution: *const struct {
        config: *const Config,
        skill_registry: *const discovery.skills.Registry,
        guard: *tools.SkillGuard,
        missing: *std.ArrayList(Config.RequiredSkill),
    },
) error{OutOfMemory}!bool {
    for (resolution.config.required_skills) |required| {
        const target = resolution.skill_registry.get(required.skill) orelse {
            try resolution.missing.append(gpa, required);
            continue;
        };
        resolution.guard.add(.{
            .glob = required.glob,
            .skill = target.name,
            .source = target.path,
        }) catch |err| switch (err) {
            error.TooManyRules => return true,
        };
    }
    return false;
}
