const std = @import("std");
const core = @import("core");
const providers = @import("providers");
const tools = @import("tools");
const accounts = @import("accounts");
const controller = @import("Controller.zig");

pub const Controller = controller.Handle;
pub const Options = controller.Options;
pub const Startup = controller.Startup;
pub const RunMode = tools.RunMode;
pub const Saving = @import("SessionFile.zig").Request;
pub const Frontend = @import("Harness.zig").Frontend;
pub const Command = controller.Command;
pub const Event = controller.Event;
pub const Sink = controller.Sink;
pub const Mail = controller.Mail;
pub const Mailbox = controller.Mailbox;
pub const Response = controller.Response;
pub const Refusal = controller.Refusal;
pub const StartupRefusal = controller.StartupRefusal;
pub const query = @import("query.zig");
pub const SkillLoaded = core.Session.Event.SkillLoaded;

pub const Snapshot = @import("Snapshot.zig");
pub const State = @import("State.zig");
pub const model_list = @import("model_list.zig");
pub const Record = @import("Record.zig");
pub const Live = @import("Live.zig");
pub const Statistics = @import("Surface.zig").Statistics;
pub const Settings = @import("Settings.zig");
pub const Choice = @import("Choice.zig");
pub const Usage = core.Provider.Usage;
pub const Quota = core.Provider.Quota;
pub const Credits = core.Provider.Credits;
pub const Effort = core.Provider.Effort;
pub const Failure = core.Provider.Failure;
pub const Outcome = core.Session.Outcome;
pub const ToolOutput = core.Tool.Output;
pub const ToolCondition = core.Tool.Condition;
pub const ToolDescription = tools.Registry.Description;
pub const ToolPurpose = tools.Registry.Purpose;
pub const Directories = accounts.json_store.Directories;
pub const ServerName = accounts.Servers.Name;
pub const Transport = providers.Transport;
pub const Browser = accounts.oauth.login.Browser;
pub const Loopback = accounts.oauth.callback.Loopback;
pub const ReportWriter = tools.ReportPipe.Writer;
pub const report_environment = tools.ReportPipe.environment;
pub const report_names_max = tools.ReportPipe.names_max;
pub const ToolProgress = core.Tool.Progress;
pub const ToolAgent = core.Tool.Agent;
pub const branch_bytes_max = @import("project.zig").head_bytes_max;
pub const reference = @import("reference.zig");
pub const support = struct {
    pub const effort_levels = core.Provider.effort_levels;
    pub const read_only_tool_names = tools.Registry.read_only_names;
    pub const startsSubagent = tools.Registry.startsSubagent;
    pub const repeat = core.text.repeat;
    pub const pluralSuffix = core.text.pluralSuffix;
    pub const timeout = core.timeout.run;
    pub const duration = core.text.duration;
    pub const entryNoun = tools.walk.entryNoun;
    pub const diagnostic = @import("escape.zig").diagnostic;
    pub const display = @import("escape.zig").display;
    pub const paths = struct {
        pub const relativeTo = tools.format.relativeTo;
        pub const contains = tools.format.contains;
    };
    pub const environment = struct {
        pub const model = tools.Context.model_variable;
        pub const effort = tools.Context.effort_variable;
        pub const bash = tools.bash.marker_variable;
    };
    pub const config = struct {
        pub const keyPath = @import("Config.zig").keyPath;
        pub const server_account = @import("Config.zig").server_account;
        pub const server_name_bytes_max = accounts.Servers.name_bytes_max;
    };
    pub const outOfMemory = core.fatal.outOfMemory;
    pub const stopCommands = tools.process.stopCommands;
    pub const stopForUser = tools.process.stopForUser;
    pub const stop_signal = tools.process.stop_signal;
    pub const stop_environment = tools.process.stop_environment;
    pub const openStopPipe = tools.ReportPipe.openInherited;
};

pub const testing = @import("testing.zig");

test {
    std.testing.refAllDecls(@This());
    _ = @import("Config.zig");
    _ = @import("describe.zig");
    _ = @import("discovery/root.zig");
    _ = @import("escape.zig");
    _ = @import("system_prompt.zig");
    _ = @import("Transcript.zig");
    _ = @import("reducer.zig");
    _ = @import("SessionFile.zig");
}
