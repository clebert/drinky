const std = @import("std");
const application = @import("application");
const command_line = @import("command_line.zig");
const format = @import("format.zig");
const reference = @import("reference.zig");

const accounts = @import("accounts");
const core = @import("core");

const ui = @import("ui/root.zig");

const WriteError = std.Io.Writer.Error || error{OutOfMemory};

const retry_credential = "Retry to check for a saved replacement. If no saved credential works, " ++
    "use " ++ reference.line(.logout) ++ " and then " ++ reference.line(.login) ++
    " in the Drinky terminal. Skip " ++ reference.line(.logout) ++
    " if the account is already signed out.";
const check_credentials = "Check that ~/.drinky/auth.json is a valid JSON object that Drinky " ++
    "can read and write. A repair cannot recover an unsaved refresh token. " ++ retry_credential;
const metadata_unsaved = " Drinky could not save the public metadata because of error {s}.";
const servers_key = application.support.config.keyPath("servers");
const credential_reloaded = "Drinky reloaded the credential that another Drinky instance " ++
    "saved. ";

pub fn contextWarning(remaining: u64, buffer: *[80]u8) []const u8 {
    if (remaining < 1000) {
        const phrase = if (remaining == 1) "token remains" else "tokens remain";
        return std.mem.print(buffer, "Approximately {d} {s} in the context window.", .{
            remaining, phrase,
        }) catch unreachable;
    }
    const format_text = "Approximately {d},{d:0>3} tokens remain in the context window.";
    return std.mem.print(buffer, format_text, .{
        @divFloor(remaining, 1000), @mod(remaining, 1000),
    }) catch unreachable;
}

pub fn notice(
    gpa: std.mem.Allocator,
    value: *const application.State.Notice,
) error{OutOfMemory}!ui.Message {
    const failure = switch (value.*) {
        .event => |*report| return event(gpa, report),
        .resumed => return ui.Message.print(gpa, .information, "Drinky resumed the session.", .{}),
        .resume_failed => |*failed| failed,
    };
    const reason: []const u8, const cause: ?[]const u8 = switch (failure.reason) {
        .missing => .{ "the file is missing", null },
        .lock_unavailable => |name| .{ "the lock is unavailable", name },
        .unreadable => |name| .{ "the file is unreadable", name },
        .damaged => |name| .{ "the file is damaged", name },
        .incompatible => .{ "the file is incompatible", null },
    };
    const path = try application.support.display(gpa, failure.path);
    defer gpa.free(path);
    const warning = "Resume failed: {s}. Drinky started a new session.";
    if (cause) |name| return ui.Message.print(
        gpa,
        .warning,
        warning ++ " Drinky got error {s} for {s}.",
        .{ reason, name, path },
    );
    return ui.Message.print(gpa, .warning, warning ++ " File: {s}", .{ reason, path });
}

pub fn event(
    gpa: std.mem.Allocator,
    value: *const application.Record.Event,
) error{OutOfMemory}!ui.Message {
    var text: std.Io.Writer.Allocating = .init(gpa);
    defer text.deinit();
    writeEvent(gpa, &text.writer, value) catch return error.OutOfMemory;
    const classification = classify(value);
    const content = if (classification.file_report)
        try application.support.display(gpa, text.written())
    else
        try text.toOwnedSlice();
    return .{ .content = content, .severity = classification.severity };
}

fn writeFailure(
    writer: *std.Io.Writer,
    value: *const application.Record.Event.Failure,
) std.Io.Writer.Error!void {
    try writer.writeAll(failureSentence(value.reason));
    if (value.details) |details| try writer.print(" Details: {s}", .{details});
}

pub fn refusal(
    gpa: std.mem.Allocator,
    command: *const application.Command,
    value: *const application.Refusal,
) error{OutOfMemory}!?ui.Message {
    return switch (value.*) {
        .busy, .unknown_target, .stale, .unavailable => null,
        .signed_out => prerequisite(
            gpa,
            command,
            "Sign in with " ++ reference.line(.login),
        ),
        .no_model => prerequisite(
            gpa,
            command,
            "Select a model with " ++ reference.line(.model),
        ),
        .skill_unreadable => |unreadable| try ui.Message.print(
            gpa,
            .failure,
            "Drinky could not load the skill {s} because of error {t}.",
            .{ unreadable.name, unreadable.cause },
        ),
        .account_unloaded => |*unloaded| try accountUnloaded(gpa, unloaded, .session),
        .servers_missing => |account| try ui.Message.print(
            gpa,
            .warning,
            "Set {s} in ~/.drinky/config.json. Then run " ++ reference.line(.new) ++
                " to use {s}.",
            .{ servers_key, application.query.accountId(account) },
        ),
        .key_malformed => try ui.Message.print(
            gpa,
            .failure,
            "Remove the spaces, tabs, and line breaks from the key.",
            .{},
        ),
    };
}

pub fn accountUnloaded(
    gpa: std.mem.Allocator,
    unloaded: *const application.Refusal.Unloaded,
    comptime startup: std.meta.Tag(application.Startup),
) error{OutOfMemory}!ui.Message {
    const reason = " because of error {t}." ++ switch (startup) {
        .session => " Fix it and restart Drinky.",
        .run => "",
    };
    if (unloaded.server) |*server| return ui.Message.print(
        gpa,
        .failure,
        "Drinky could not load the key of {f}" ++ reason,
        .{
            format.Target{ .account = unloaded.account, .server = server.text() },
            unloaded.cause,
        },
    );
    return ui.Message.print(
        gpa,
        .failure,
        "Drinky could not load the {s} account" ++ reason,
        .{ application.query.accountId(unloaded.account), unloaded.cause },
    );
}

fn prerequisite(
    gpa: std.mem.Allocator,
    command: *const application.Command,
    comptime lead: []const u8,
) error{OutOfMemory}!?ui.Message {
    const action = switch (command.*) {
        .send_message, .invoke_skill, .retry => "send a message",
        .wait_message,
        .return_messages,
        .new_conversation,
        .select_account,
        .sign_out,
        .submit_callback,
        .submit_key,
        .fetch_models,
        .select_model,
        .set_effort,
        .remove_last_prompt,
        .rewind,
        .cancel,
        .stop_command,
        .resolve_context,
        .dismiss_offer,
        .dismiss_notice,
        .refresh_project,
        .report_session_file,
        .snapshot,
        .keep_interface,
        .end_session,
        => return null,
    };
    return try ui.Message.print(gpa, .failure, lead ++ " before you {s}.", .{action});
}

const Classification = struct {
    file_report: bool,
    severity: ui.Message.Severity,
};

fn classify(value: *const application.Record.Event) Classification {
    return switch (value.*) {
        .no_account,
        .account_active,
        .model_active,
        .effort_active,
        .use_changed,
        .effort_changed,
        .signed_in,
        .callback_received,
        .credential_reloaded,
        .key_check_canceled,
        .conversation_resent,
        .attempt_failed,
        .turn_canceled,
        .session_file,
        => .{ .file_report = false, .severity = .information },
        .browser_unopened,
        .callback_unexpected,
        .callback_invalid,
        .model_substituted,
        => .{ .file_report = false, .severity = .warning },
        .choices_busy,
        .choices_corrupt,
        .choices_unsaved,
        .credentials_unsaved,
        .callback_unreplayed,
        .sign_out_failed,
        .key_unchecked,
        .models_unfetched,
        .reply_truncated,
        .tool_rounds_exhausted,
        .request_failed,
        => .{ .file_report = false, .severity = .failure },
        .signed_out => |*signed_out| .{
            .file_report = false,
            .severity = switch (signed_out.local) {
                .released_stale => .warning,
                .removed => |removed| if (removed.models_remove_error != null or
                    revocationWarning(signed_out.revocation) != null)
                    .warning
                else
                    .information,
            },
        },
        .sign_in_failed => |sign_in| .{
            .file_report = false,
            .severity = if (sign_in.reason == .canceled) .information else .failure,
        },
        .key_rejected => |rejection| .{
            .file_report = false,
            .severity = switch (rejection.key) {
                .new => .failure,
                .saved => .information,
            },
        },
        .models_fetched => |fetched| .{
            .file_report = false,
            .severity = if (fetched.metadata_error != null or
                fetched.models_save_error != null or fetched.metadata_save_error != null)
                .failure
            else
                .warning,
        },
        .session_unsaved => .{ .file_report = true, .severity = .warning },
        .effort_unknown,
        .bash_timeout_ignored,
        .window_pages_ignored,
        .session_retention_ignored,
        .required_skills_capped,
        .config_unread,
        .config_key_unknown,
        .config_keys_omitted,
        .sandbox_report,
        .reports_omitted,
        => .{ .file_report = true, .severity = .failure },
        .instruction_report => |*report| .{
            .file_report = true,
            .severity = switch (report.problem) {
                .empty => .information,
                .duplicate,
                .too_large,
                .not_text,
                .unread,
                .count_capped,
                .total_capped,
                .marker_uninspected,
                .directory_unscanned,
                .scan_stopped,
                .scan_capped,
                .claude_ignored,
                .agent_ignored,
                .uninspected,
                .link_target_missing,
                .link_uninspected,
                .link_target_irregular,
                .irregular,
                .unopened,
                .open_uninspected,
                .unresolved,
                .outside,
                .paths_capped,
                .missing,
                => .failure,
            },
        },
        .skill_report => |*report| .{
            .file_report = true,
            .severity = switch (report.*) {
                .name_invalid,
                .name_missing,
                .name_differs,
                .description_shortened,
                .metadata_ignored,
                => .warning,
                .root_unscanned,
                .entry_skipped,
                .directory_unscanned,
                .link_unresolved,
                .link_unfollowed,
                .scan_capped,
                .paths_capped,
                .path_invalid,
                .too_large,
                .unread,
                .not_text,
                .too_long,
                .front_matter_missing,
                .front_matter_unclosed,
                .description_missing,
                .description_nul,
                .directory_invalid,
                .shadowed,
                .count_capped,
                => .failure,
            },
        },
    };
}

fn writeEvent(
    gpa: std.mem.Allocator,
    writer: *std.Io.Writer,
    value: *const application.Record.Event,
) WriteError!void {
    switch (value.*) {
        .no_account => try writer.writeAll("Select an account to sign in."),
        .account_active => |account| try writer.print(
            "{s} is already the active account.",
            .{application.query.accountId(account)},
        ),
        .model_active => |choice| try writer.print(
            "Drinky already uses {s}/{s}.",
            .{ application.query.accountId(choice.account), choice.model },
        ),
        .effort_active => |level| try writer.print("The effort level is already {t}.", .{level}),
        .use_changed => |use| try writeUse(writer, &use),
        .effort_changed => |level| try writer.print(
            "Drinky set the effort level to {t}.",
            .{level},
        ),
        .choices_busy => try writer.writeAll(
            "Drinky could not save the choices of this project because another Drinky " ++
                "instance is writing the state file. Drinky tries again at the next save.",
        ),
        .choices_corrupt => |path| try writer.print(
            "Drinky stopped saving the choices of this project because Drinky cannot read the " ++
                "file {s} as a JSON object. Delete that file to let the next start save again.",
            .{path},
        ),
        .choices_unsaved => |unsaved| try writer.print(
            "Drinky stopped saving the choices of this project to {s} because of error {s}.",
            .{ unsaved.path, unsaved.cause },
        ),
        .signed_in => |signed_in| {
            const target: format.Target = .{
                .account = signed_in.account,
                .server = signed_in.server,
            };
            const model = signed_in.model orelse
                return writer.print("Drinky signed in to {f}.", .{target});
            if (signed_in.server == null) try writer.print(
                "Drinky signed in and now uses {s}/{s}.",
                .{ application.query.accountId(signed_in.account), model },
            ) else try writer.print(
                "Drinky signed in to {f} and now uses {s}/{s}.",
                .{ target, application.query.accountId(signed_in.account), model },
            );
        },
        .sign_in_failed => |*sign_in| try writeSignInFailure(writer, sign_in),
        .credentials_unsaved => |unsaved| try writer.print(
            "Drinky could not save the credentials for {f}{s}{s} because of error {s}. " ++
                "The sign-in stays active until Drinky exits.",
            .{
                format.Target{ .account = unsaved.account, .server = unsaved.server },
                if (unsaved.path == null) "" else " to ",
                unsaved.path orelse "",
                unsaved.cause,
            },
        ),
        .browser_unopened => |account| try writer.print(
            "Drinky could not open the browser for the sign-in to {s}. Open the URL above.",
            .{application.query.accountId(account)},
        ),
        .callback_unexpected => |account| try writer.print(
            "The sign-in to {s} does not accept a callback URL. Complete the sign-in in the " ++
                "browser.",
            .{application.query.accountId(account)},
        ),
        .callback_invalid => |account| try writer.print(
            "The line is not the callback URL for the sign-in to {s}. " ++
                "Paste the complete callback URL from the browser.",
            .{application.query.accountId(account)},
        ),
        .callback_received => |account| try writer.print(
            "Drinky already received the response for the sign-in to {s}.",
            .{application.query.accountId(account)},
        ),
        .callback_unreplayed => |unreplayed| try writer.print(
            "Drinky could not replay the callback URL for the sign-in to {s} " ++
                "because of error {s}.",
            .{ application.query.accountId(unreplayed.account), unreplayed.cause },
        ),
        .sign_out_failed => |*failure| switch (failure.*) {
            .local => |cause| try writer.print(
                "Drinky could not sign out because of error {s}.",
                .{cause},
            ),
            .registration => |*registration| {
                try writer.print(
                    "Drinky could not remove the local registration for {s} because of error {s}.",
                    .{ application.query.accountId(registration.account), registration.cause },
                );
                if (registration.revocation == .confirmed)
                    try writer.writeAll("\nDrinky confirmed revocation.")
                else if (revocationWarning(registration.revocation)) |warning|
                    try writer.writeAll(warning);
            },
        },
        .signed_out => |*signed_out| try writeSignedOut(writer, signed_out),
        .credential_reloaded => |reload| {
            try writer.writeAll(credential_reloaded);
            switch (reload.next) {
                .retry_turn => try writer.writeAll("Try the turn again."),
                .send_message => try writer.writeAll("Send a new message."),
                .step => |step| try writeStep(writer, &.{
                    .account = reload.account,
                    .server = reload.server,
                }, step),
            }
        },
        .key_rejected => |rejection| try writer.writeAll(switch (rejection.key) {
            .new => "The provider rejected the key.",
            .saved => "Replace the key with " ++ reference.line(.login) ++ ".",
        }),
        .key_check_canceled => try writer.writeAll("You canceled the key check."),
        .key_unchecked => |unchecked| try writer.print(
            "Drinky could not check the key of {f} because of error {s}.",
            .{
                format.Target{ .account = unchecked.account, .server = unchecked.server },
                unchecked.cause,
            },
        ),
        .models_fetched => |*fetched| try writeFetched(writer, fetched),
        .models_unfetched => |unfetched| {
            try writer.print(
                "Drinky could not fetch the model list of {f} because of error {s}.",
                .{
                    format.Target{ .account = unfetched.account, .server = unfetched.server },
                    unfetched.cause,
                },
            );
            if (unfetched.credential_failure) |failure| try writer.writeAll(switch (failure) {
                .sign_in_required => " " ++ retry_credential,
                .storage => " " ++ check_credentials,
            });
            const cause = unfetched.metadata_save_error orelse return;
            try writer.print(metadata_unsaved ++ " The metadata serves this session.", .{cause});
        },
        .conversation_resent => try writer.writeAll("Drinky sent the conversation again."),
        .attempt_failed => |attempt| {
            var buffer: [24]u8 = undefined;
            const delay = application.support.duration(&buffer, @intCast(@min(
                attempt.delay_ms,
                std.math.maxInt(i64),
            )));
            try writer.print("Attempt {d} failed. {s} Drinky tries again in {s}.", .{
                attempt.attempt,
                failureSentence(attempt.reason),
                delay,
            });
            if (attempt.details) |details| try writer.print(" Details: {s}", .{details});
        },
        .model_substituted => |substitution| try writer.print(
            "The provider answered with the model \"{s}\" instead of the requested model " ++
                "\"{s}\".",
            .{ substitution.served, substitution.requested },
        ),
        .reply_truncated => try writer.writeAll(
            "The reply is incomplete. The model reached an output or context limit.",
        ),
        .turn_canceled => try writer.writeAll("You canceled the turn."),
        .tool_rounds_exhausted => try writer.writeAll(
            "The turn reached the limit for tool rounds.",
        ),
        .request_failed => |*failure| try writeFailure(writer, failure),
        .session_file => |maybe_path| if (maybe_path) |path|
            try writeSessionCommand(gpa, writer, path)
        else
            try writer.writeAll("This session has no file."),
        .session_unsaved => |unsaved| try writer.print(
            "Drinky could not save the session to {s} because of error {s}.",
            .{ unsaved.path, unsaved.cause },
        ),
        .effort_unknown => |unknown| try writer.print(
            "Drinky ignored the configured default effort level \"{s}\" because Drinky does " ++
                "not know that level. Drinky uses the effort level \"{t}\".",
            .{ unknown.value, unknown.used },
        ),
        .bash_timeout_ignored => |range| try writer.print(
            "Drinky ignored the configured command timeout {d} because the value must be from " ++
                "{d} to {d} milliseconds. Drinky uses the default timeout of {d} milliseconds.",
            .{ range.value, range.min, range.max, range.used },
        ),
        .window_pages_ignored => |range| try writer.print(
            "Drinky ignored the configured window page count {d} because the count must be " ++
                "from {d} to {d}. Drinky uses the default count of {d} pages.",
            .{ range.value, range.min, range.max, range.used },
        ),
        .session_retention_ignored => |range| try writer.print(
            "Drinky ignored the configured session retention of {d} days because the " ++
                "retention must be from {d} to {d} days. Drinky uses the default retention " ++
                "of {d} days.",
            .{ range.value, range.min, range.max, range.used },
        ),
        .required_skills_capped => |capped| try writer.print(
            "Drinky used only the first {d} required skills in {s}.",
            .{ capped.limit, capped.path },
        ),
        .config_unread => |unread| try writer.print(
            "Drinky could not read the config file {s} because of error {s}. Drinky uses " ++
                "the default value of each key.",
            .{ unread.path, unread.cause },
        ),
        .config_key_unknown => |unknown| try writer.print(
            "Drinky ignored the unknown config key \"{s}\" in {s}.",
            .{ unknown.key, unknown.path },
        ),
        .config_keys_omitted => |path| try writer.print(
            "Drinky omitted the remaining unknown config keys in {s}.",
            .{path},
        ),
        .instruction_report => |*report| try writeInstructionReport(writer, report),
        .skill_report => |*report| try writeSkillReport(gpa, writer, report),
        .sandbox_report => |*report| try writeSandboxReport(writer, report),
        .reports_omitted => |subject| try writer.print(
            "Drinky omitted the remaining messages about the {s}.",
            .{switch (subject) {
                .config => "config file",
                .instructions => "instruction files",
                .skills => "skill files",
                .sandbox => "sandbox file",
            }},
        ),
    }
}

fn writeSessionCommand(
    gpa: std.mem.Allocator,
    writer: *std.Io.Writer,
    path: []const u8,
) WriteError!void {
    try writer.writeAll("Session: drinky " ++ command_line.resume_flag ++ " ");
    for (path) |byte| switch (byte) {
        'a'...'z', 'A'...'Z', '0'...'9', '/', '.', '-', '_' => {},
        else => break,
    } else return writer.writeAll(path);

    const shown = try application.support.display(gpa, path);
    defer gpa.free(shown);
    if (std.mem.eql(u8, path, shown)) {
        try writer.writeByte('\'');
        for (path) |byte| switch (byte) {
            '\'' => try writer.writeAll("'\\''"),
            else => try writer.writeByte(byte),
        };
    } else {
        try writer.writeAll("$'");
        for (path) |byte| switch (byte) {
            '\'', '\\', 0...0x1f, 0x7f...0xff => try writer.print("\\x{x:0>2}", .{byte}),
            else => try writer.writeByte(byte),
        };
    }
    try writer.writeByte('\'');
}

fn writeSandboxReport(
    writer: *std.Io.Writer,
    report: *const application.Record.Event.SandboxReport,
) std.Io.Writer.Error!void {
    switch (report.*) {
        .unread => |unread| try writer.print(
            "Drinky could not read the sandbox file {s} because of error {s}. The tools can " ++
                "write to no directory from that file.",
            .{ unread.path, unread.cause },
        ),
        .key_unknown => |unknown| try writer.print(
            "Drinky ignored the unknown key \"{s}\" in the sandbox file {s}.",
            .{ unknown.key, unknown.path },
        ),
        .entry_invalid => |invalid| try writer.print(
            "Drinky ignored the writable directory \"{s}\" in {s} because {s}.",
            .{ invalid.entry, invalid.path, switch (invalid.reason) {
                .relative => "the path must start with / or ~/",
                .nul => "the path contains a NUL character",
            } },
        ),
        .entries_capped => |capped| try writer.print(
            "Drinky used only the first {d} writable directories in {s}.",
            .{ capped.limit, capped.path },
        ),
    }
}

fn writeUse(
    writer: *std.Io.Writer,
    use: *const application.Record.Event.Use,
) std.Io.Writer.Error!void {
    switch (use.*) {
        .model => |choice| try writer.print(
            "Drinky now uses {s}/{s}.",
            .{ application.query.accountId(choice.account), choice.model },
        ),
        .account => |next| {
            const target: format.Target = .{ .account = next.account, .server = next.server };
            try writer.print("Drinky now uses {f}. ", .{target});
            try writeStep(writer, &target, next.step);
        },
    }
}

fn writeStep(
    writer: *std.Io.Writer,
    target: *const format.Target,
    step: application.Record.Event.Step,
) std.Io.Writer.Error!void {
    switch (step) {
        .select_model => try writer.print(
            "Select a model of {f} with " ++ reference.line(.model) ++ ".",
            .{target},
        ),
        .fetch_models => try writer.print(
            "Fetch the model list of {f} with " ++ reference.line(.model) ++ ".",
            .{target},
        ),
    }
}

fn writeSignedOut(
    writer: *std.Io.Writer,
    signed_out: *const application.Record.Event.SignedOut,
) std.Io.Writer.Error!void {
    const target: format.Target = .{ .account = signed_out.account, .server = signed_out.server };
    var models_remove_error: ?[]const u8 = null;
    switch (signed_out.local) {
        .removed => |removed| {
            try writer.print("Drinky signed out of {f}.", .{target});
            models_remove_error = removed.models_remove_error;
        },
        .released_stale => try writer.print(
            "This instance released only the old registration for {f}.",
            .{target},
        ),
    }
    switch (signed_out.next) {
        .unchanged => {},
        .none => try writer.writeAll(" Select an account to sign in."),
        .use => |*use| {
            try writer.writeByte(' ');
            try writeUse(writer, use);
        },
    }
    if (models_remove_error) |cause| try writer.print(
        "\nDrinky could not remove the saved model list of {f} because of error {s}.",
        .{ target, cause },
    );
    if (revocationWarning(signed_out.revocation)) |warning| try writer.writeAll(warning);
}

fn revocationWarning(
    revocation: @FieldType(application.Record.Event.SignedOut, "revocation"),
) ?[]const u8 {
    const disconnect = " You can disconnect in ChatGPT Settings.";
    return switch (revocation orelse return null) {
        .not_targeted, .confirmed => null,
        .unconfirmed => "\nDrinky cannot confirm revocation." ++ disconnect,
        .unavailable => "\nDrinky could not start a task for revocation." ++ disconnect,
    };
}

fn writeSignInFailure(
    writer: *std.Io.Writer,
    sign_in: *const application.Record.Event.SignInFailure,
) std.Io.Writer.Error!void {
    try writer.writeAll(switch (sign_in.reason) {
        .canceled => return writer.print(
            "You canceled the sign-in to {f}.",
            .{format.Target{ .account = sign_in.account, .server = sign_in.server }},
        ),
        .callback_timeout => "Drinky stopped the sign-in because the browser did not " ++
            "respond in time.",
        .callback_too_large => "Drinky could not sign in because the browser response was " ++
            "too large.",
        .callback_timeout_unavailable => "Drinky could not sign in because it could not set " ++
            "a browser time limit.",
        .not_authorized => "The provider did not authorize Drinky. Start the sign-in again.",
        .device_code_expired => "Drinky stopped the sign-in because the authorization did " ++
            "not arrive in time.",
        .state_mismatch => "The response belongs to another sign-in. Start the sign-in again.",
        .invalid_saved_entry => return writer.print(
            "The {s} entry in ~/.drinky/auth.json is invalid. " ++
                "Close all Drinky instances before you edit the file. Back up the file. " ++
                "Rename only that key to an unused name. Reopen Drinky and retry " ++
                reference.line(.login) ++ ".",
            .{application.query.accountId(sign_in.account)},
        ),
        .grant_rejected => "The provider rejected the authorization. Start the sign-in again.",
        .service_unavailable => "The provider credential service is not available. " ++
            "Try the sign-in again later.",
        .failed => return writer.print(
            "Drinky could not sign in because of error {s}.",
            .{sign_in.cause},
        ),
    });
}

fn writeFetched(
    writer: *std.Io.Writer,
    fetched: *const application.Record.Event.Fetch,
) std.Io.Writer.Error!void {
    try writer.print(
        "Drinky fetched the model list of {f}.",
        .{format.Target{ .account = fetched.account, .server = fetched.server }},
    );
    if (fetched.metadata_error) |cause| try writer.print(
        " Drinky could not fetch the public metadata because of error {s}.",
        .{cause},
    );
    if (fetched.models_save_error) |cause| try writer.print(
        " Drinky could not save the model list because of error {s}.",
        .{cause},
    );
    if (fetched.metadata_save_error) |cause| try writer.print(metadata_unsaved, .{cause});
    const list_unsaved = fetched.models_save_error != null;
    const metadata_kept = fetched.metadata_save_error != null;
    try writer.writeAll(if (list_unsaved and metadata_kept)
        " Both serve this session."
    else if (list_unsaved)
        " The list serves this session."
    else if (metadata_kept)
        " The metadata serves this session."
    else
        "");
    if (fetched.count == 0) return writer.writeAll(if (fetched.server != null)
        " The server offers no model now."
    else
        " The account offers no model now.");
    if (fetched.metadata_error != null and !list_unsaved) try writer.print(
        " The account offers {d} model{s} now.",
        .{ fetched.count, application.support.pluralSuffix(fetched.count) },
    );
}

fn writeInstructionReport(
    writer: *std.Io.Writer,
    report: *const application.Record.Event.InstructionReport,
) std.Io.Writer.Error!void {
    const noun = switch (report.scope) {
        .user => "user instruction",
        .project => "project instruction",
    };
    switch (report.problem) {
        .duplicate => |path| try writer.print(
            "Drinky skipped the {s} file {s} because Drinky already loaded the same file.",
            .{ noun, path },
        ),
        .empty => |path| try writer.print(
            "Drinky skipped the {s} file {s} because the file is empty.",
            .{ noun, path },
        ),
        .too_large => |capped| try writer.print(
            "Drinky skipped the {s} file {s} because the file is larger than {d} KiB.",
            .{ noun, capped.path, capped.limit },
        ),
        .not_text => |path| try writer.print(
            "Drinky skipped the {s} file {s} because the file is not UTF-8 text.",
            .{ noun, path },
        ),
        .unread => |failed| try writer.print(
            "Drinky could not read the {s} file {s} because of error {s}.",
            .{ noun, failed.path, failed.cause },
        ),
        .count_capped => |capped| try writer.print(
            "Drinky skipped the {s} file {s} because Drinky already loaded {d} files.",
            .{ noun, capped.path, capped.limit },
        ),
        .total_capped => |capped| try writer.print(
            "Drinky skipped the {s} file {s} to keep the total at or below {d} KiB.",
            .{ noun, capped.path, capped.limit },
        ),
        .marker_uninspected => |failed| try writer.print(
            "Drinky could not inspect the repository marker {s} because of error {s}.",
            .{ failed.path, failed.cause },
        ),
        .directory_unscanned => |failed| try writer.print(
            "Drinky could not scan the directory {s} for AGENTS.md because of error {s}.",
            .{ failed.path, failed.cause },
        ),
        .scan_stopped => |failed| try writer.print(
            "Drinky stopped the scan for AGENTS.md in {s} because of error {s}.",
            .{ failed.path, failed.cause },
        ),
        .scan_capped => |capped| try writer.print(
            "Drinky stopped the scan for AGENTS.md in {s} after {d} entries.",
            .{ capped.path, capped.limit },
        ),
        .claude_ignored => |path| try writer.print(
            "Drinky ignored the CLAUDE.md file {s}. Add or link a project instruction file " ++
                "named AGENTS.md in the same directory.",
            .{path},
        ),
        .agent_ignored => |path| try writer.print(
            "Drinky ignored the AGENT.md file {s}. Rename the file to AGENTS.md if the file " ++
                "contains project instructions.",
            .{path},
        ),
        .uninspected => |failed| try writer.print(
            "Drinky could not inspect the {s} path {s} because of error {s}.",
            .{ noun, failed.path, failed.cause },
        ),
        .link_target_missing => |path| try writer.print(
            "Drinky skipped the {s} file {s} because the symbolic-link target does not exist.",
            .{ noun, path },
        ),
        .link_uninspected => |failed| try writer.print(
            "Drinky could not inspect the symbolic-link target of the {s} file {s} because of " ++
                "error {s}.",
            .{ noun, failed.path, failed.cause },
        ),
        .link_target_irregular => |path| try writer.print(
            "Drinky skipped the {s} file {s} because the symbolic-link target is not a regular " ++
                "file.",
            .{ noun, path },
        ),
        .irregular => |path| try writer.print(
            "Drinky skipped the {s} path {s} because the path is not a regular file.",
            .{ noun, path },
        ),
        .unopened => |failed| try writer.print(
            "Drinky could not open the {s} file {s} because of error {s}.",
            .{ noun, failed.path, failed.cause },
        ),
        .open_uninspected => |failed| try writer.print(
            "Drinky could not inspect the open {s} file {s} because of error {s}.",
            .{ noun, failed.path, failed.cause },
        ),
        .unresolved => |failed| try writer.print(
            "Drinky could not resolve the {s} file {s} because of error {s}.",
            .{ noun, failed.path, failed.cause },
        ),
        .outside => |path| try writer.print(
            "Drinky skipped the {s} file {s} because the file resolves outside the project " ++
                "boundary.",
            .{ noun, path },
        ),
        .paths_capped => |limit| try writer.print(
            "Drinky skipped the remaining {s} files because Drinky already inspected {d} entries.",
            .{ noun, limit },
        ),
        .missing => |path| try writer.print(
            "Drinky skipped the {s} path {s} because the path does not exist.",
            .{ noun, path },
        ),
    }
}

fn writeSkillReport(
    gpa: std.mem.Allocator,
    writer: *std.Io.Writer,
    report: *const application.Record.Event.SkillReport,
) WriteError!void {
    switch (report.*) {
        .root_unscanned => |failed| try writer.print(
            "Drinky could not scan the skill directory {s} because of error {s}.",
            .{ failed.path, failed.cause },
        ),
        .entry_skipped => |failed| try writer.print(
            "Drinky skipped one entry in {s} because of error {s}.",
            .{ failed.path, failed.cause },
        ),
        .directory_unscanned => |skip| try writer.print(
            "Drinky could not scan the skill directory {s}/{s} because of error {s}.",
            .{ skip.root, skip.path, skip.cause },
        ),
        .link_unresolved => |skip| try writer.print(
            "Drinky could not resolve the symbolic link {s}/{s} because of error {s}.",
            .{ skip.root, skip.path, skip.cause },
        ),
        .link_unfollowed => |skip| try writer.print(
            "Drinky could not follow the symbolic link {s}/{s} because of error {s}.",
            .{ skip.root, skip.path, skip.cause },
        ),
        .scan_capped => |capped| try writer.print(
            "Drinky stopped the skill scan in {s} after {d} entries.",
            .{ capped.path, capped.limit },
        ),
        .paths_capped => |capped| try writer.print(
            "Drinky used only the first {d} SKILL.md paths in {s}.",
            .{ capped.limit, capped.path },
        ),
        .path_invalid => |path| {
            const shown = try application.support.diagnostic(gpa, path);
            defer gpa.free(shown);
            try writer.print(
                "Drinky skipped the skill path {s} because it is not valid UTF-8.",
                .{shown},
            );
        },
        .too_large => |capped| try writer.print(
            "Drinky skipped {s} because the skill file is larger than {d} bytes.",
            .{ capped.path, capped.limit },
        ),
        .unread => |failed| try writer.print(
            "Drinky could not read the skill file {s} because of error {s}.",
            .{ failed.path, failed.cause },
        ),
        .not_text => |path| try writer.print(
            "Drinky skipped {s} because the skill file is not UTF-8 text.",
            .{path},
        ),
        .too_long => |capped| try writer.print(
            "Drinky skipped {s} because the skill file has more than {d} lines.",
            .{ capped.path, capped.limit },
        ),
        .front_matter_missing => |path| try writer.print(
            "Drinky skipped {s} because the YAML front matter is missing.",
            .{path},
        ),
        .front_matter_unclosed => |path| try writer.print(
            "Drinky skipped {s} because the YAML front matter is not closed.",
            .{path},
        ),
        .description_missing => |path| try writer.print(
            "Drinky skipped {s} because the skill description is missing or empty.",
            .{path},
        ),
        .description_nul => |path| try writer.print(
            "Drinky skipped {s} because the skill description contains a NUL byte.",
            .{path},
        ),
        .name_invalid => |named| {
            const shown = try application.support.diagnostic(gpa, named.name);
            defer gpa.free(shown);
            try writer.print(
                "Drinky used the directory name for {s} because the skill name \"{s}\" is not " ++
                    "valid.",
                .{ named.path, shown },
            );
        },
        .name_missing => |path| try writer.print(
            "Drinky used the directory name for {s} because the skill name is missing.",
            .{path},
        ),
        .directory_invalid => |named| try writer.print(
            "Drinky skipped {s} because the directory name \"{s}\" is not a valid skill name.",
            .{ named.path, named.name },
        ),
        .name_differs => |difference| try writer.print(
            "The skill name \"{s}\" in {s} differs from the directory name \"{s}\".",
            .{ difference.name, difference.path, difference.directory },
        ),
        .description_shortened => |capped| try writer.print(
            "Drinky shortened the catalog description for {s} because it has more than " ++
                "{d} characters.",
            .{ capped.path, capped.limit },
        ),
        .metadata_ignored => |path| try writer.print(
            "Drinky ignored the metadata in {s} because the value is not a block map.",
            .{path},
        ),
        .shadowed => |shadowed| try writer.print(
            "Drinky ignored the skill \"{s}\" at {s} because {s} has priority.",
            .{ shadowed.name, shadowed.path, shadowed.winner },
        ),
        .count_capped => |limit| try writer.print(
            "Drinky loaded only the first {d} distinct skills.",
            .{limit},
        ),
    }
}

fn failureSentence(reason: application.Failure.Reason) []const u8 {
    return switch (reason) {
        .unauthorized => "The credential is missing or invalid.",
        .sign_in_required => "Drinky could not use the credential. " ++ retry_credential,
        .credential_storage => "Drinky could not read or save the credential. " ++
            check_credentials,
        .client_configuration => "The provider rejected the OAuth client configuration " ++
            "(invalid_client).",
        .rate_limited => "The provider limits the request rate.",
        .quota_exhausted => "The account has no quota left.",
        .usage_limit_reached => "The request reached a usage limit.",
        .account_unavailable => "Account information is temporarily unavailable.",
        .usage_unavailable => "Usage information is temporarily unavailable.",
        .overloaded => "The provider is overloaded.",
        .invalid_request => "The request is invalid.",
        .cyber_policy => "The provider blocked the request under its cybersecurity policy.",
        .context_overflow => "The conversation does not fit the context window of the model.",
        .network => "Drinky could not reach the provider.",
        .invalid_reply => "Drinky did not receive the complete reply of the model.",
        .empty_reply => "The model returned an empty reply.",
        .unsupported_reply => "Drinky cannot keep the reply because the model returned a " ++
            "refusal, a pause, or an unsupported result.",
        .too_many_tool_calls => "Drinky stopped the reply because it asked for too many tool " ++
            "calls.",
        .concurrency_unavailable => "Drinky could not start a task.",
        .interrupted => "Drinky stopped before the turn ended.",
    };
}

test "every fetch report states the writes that failed and an empty list" {
    const account = accounts.testing.anthropic;
    const fetched = "Drinky fetched the model list of anthropic.";
    const cases = [_]struct {
        event: application.Record.Event,
        severity: ui.Message.Severity,
        text: []const u8,
    }{
        .{
            .event = .{ .models_fetched = .{ .account = account, .count = 0 } },
            .severity = .warning,
            .text = fetched ++ " The account offers no model now.",
        },
        .{
            .event = .{ .models_fetched = .{
                .account = account,
                .count = 2,
                .metadata_save_error = "StoreBusy",
            } },
            .severity = .failure,
            .text = fetched ++ " Drinky could not save the public metadata because of error " ++
                "StoreBusy. The metadata serves this session.",
        },
        .{
            .event = .{ .models_fetched = .{
                .account = account,
                .count = 0,
                .metadata_error = "Timeout",
                .models_save_error = "StoreBusy",
            } },
            .severity = .failure,
            .text = fetched ++ " Drinky could not fetch the public metadata because of error " ++
                "Timeout. Drinky could not save the model list because of error StoreBusy. The " ++
                "list serves this session. The account offers no model now.",
        },
        .{
            .event = .{ .models_fetched = .{
                .account = account,
                .count = 2,
                .models_save_error = "StoreBusy",
                .metadata_save_error = "AccessDenied",
            } },
            .severity = .failure,
            .text = fetched ++ " Drinky could not save the model list because of error " ++
                "StoreBusy. Drinky could not save the public metadata because of error " ++
                "AccessDenied. Both serve this session.",
        },
        .{
            .event = .{ .models_fetched = .{
                .account = account,
                .count = 1,
                .metadata_error = "Timeout",
            } },
            .severity = .failure,
            .text = fetched ++ " Drinky could not fetch the public metadata because of error " ++
                "Timeout. The account offers 1 model now.",
        },
        .{
            .event = .{ .models_fetched = .{
                .account = account,
                .count = 2,
                .metadata_error = "Timeout",
            } },
            .severity = .failure,
            .text = fetched ++ " Drinky could not fetch the public metadata because of error " ++
                "Timeout. The account offers 2 models now.",
        },
        .{
            .event = .{ .models_unfetched = .{ .account = account, .cause = "ConnectionRefused" } },
            .severity = .failure,
            .text = "Drinky could not fetch the model list of anthropic because of " ++
                "error ConnectionRefused.",
        },
        .{
            .event = .{ .models_unfetched = .{
                .account = account,
                .cause = "ConnectionRefused",
                .metadata_save_error = "StoreBusy",
            } },
            .severity = .failure,
            .text = "Drinky could not fetch the model list of anthropic because of " ++
                "error ConnectionRefused. Drinky could not save the public metadata because of " ++
                "error StoreBusy. The metadata serves this session.",
        },
    };
    for (&cases) |*case| try expectEvent(&case.event, case.severity, case.text);
}

fn expectEvent(
    value: *const application.Record.Event,
    expected_severity: ui.Message.Severity,
    text: []const u8,
) !void {
    const message = try event(std.testing.allocator, value);
    defer message.deinit(std.testing.allocator);
    try std.testing.expectEqualStrings(text, message.content);
    try std.testing.expectEqual(expected_severity, message.severity);
}

test "an account change names the model, the model selection, or the model fetch" {
    const plan = accounts.testing.openai_codex;
    const key = accounts.testing.openai;
    const with_model: application.Record.Event.Use = .{ .model = .{
        .account = key,
        .model = "gpt-5.6-sol",
    } };
    const cases = [_]struct { event: application.Record.Event, text: []const u8 }{
        .{
            .event = .{ .use_changed = with_model },
            .text = "Drinky now uses openai/gpt-5.6-sol.",
        },
        .{
            .event = .{ .use_changed = .{ .account = .{ .account = key, .step = .select_model } } },
            .text = "Drinky now uses openai. Select a model of openai with /model.",
        },
        .{
            .event = .{ .signed_out = .{ .account = plan, .next = .unchanged } },
            .text = "Drinky signed out of openai-codex.",
        },
        .{
            .event = .{ .signed_out = .{ .account = plan, .next = .none } },
            .text = "Drinky signed out of openai-codex. Select an account to sign in.",
        },
        .{
            .event = .{ .signed_out = .{
                .account = plan,
                .next = .{ .use = with_model },
            } },
            .text = "Drinky signed out of openai-codex. Drinky now uses openai/gpt-5.6-sol.",
        },
        .{
            .event = .{ .signed_out = .{
                .account = plan,
                .next = .{ .use = .{ .account = .{ .account = key, .step = .fetch_models } } },
            } },
            .text = "Drinky signed out of openai-codex. Drinky now uses openai. " ++
                "Fetch the model list of openai with /model.",
        },
        .{
            .event = .{ .credential_reloaded = .{ .account = key, .next = .retry_turn } },
            .text = credential_reloaded ++ "Try the turn again.",
        },
        .{
            .event = .{ .credential_reloaded = .{
                .account = key,
                .next = .{ .step = .fetch_models },
            } },
            .text = credential_reloaded ++ "Fetch the model list of openai with /model.",
        },
        .{
            .event = .{ .key_rejected = .{ .account = key, .key = .saved } },
            .text = "Replace the key with /login.",
        },
        .{
            .event = .{ .key_check_canceled = key },
            .text = "You canceled the key check.",
        },
        .{
            .event = .{ .signed_in = .{ .account = plan, .model = null } },
            .text = "Drinky signed in to openai-codex.",
        },
    };
    for (&cases) |*case| try expectEvent(&case.event, .information, case.text);
}

test "logout distinguishes a missing target from a revocation task that could not start" {
    const account = accounts.testing.openai_chatgpt;
    try expectEvent(
        &.{ .signed_out = .{
            .account = account,
            .local = .released_stale,
            .revocation = .not_targeted,
            .next = .unchanged,
        } },
        .warning,
        "This instance released only the old registration for openai-chatgpt.",
    );
    try expectEvent(
        &.{ .signed_out = .{ .account = account, .revocation = .unavailable, .next = .unchanged } },
        .warning,
        "Drinky signed out of openai-chatgpt.\nDrinky could not start a task for revocation. " ++
            "You can disconnect in ChatGPT Settings.",
    );
    try expectEvent(
        &.{ .sign_out_failed = .{ .registration = .{
            .account = account,
            .cause = "BadCredentials",
            .revocation = .not_targeted,
        } } },
        .failure,
        "Drinky could not remove the local registration for openai-chatgpt " ++
            "because of error BadCredentials.",
    );
}

test "revocation changes sign-out severity but a local failure stays a failure" {
    const account = accounts.testing.openai_chatgpt;
    var success: application.Record.Event = .{ .signed_out = .{
        .account = account,
        .revocation = .confirmed,
        .next = .unchanged,
    } };
    var failure: application.Record.Event = .{ .sign_out_failed = .{ .registration = .{
        .account = account,
        .cause = "AccessDenied",
        .revocation = .confirmed,
    } } };
    const removed = "Drinky signed out of openai-chatgpt.";
    const retained = "Drinky could not remove the local registration for openai-chatgpt " ++
        "because of error AccessDenied.";
    try expectEvent(&success, .information, removed);
    try expectEvent(&failure, .failure, retained ++ "\nDrinky confirmed revocation.");

    success.signed_out.revocation = .unconfirmed;
    failure.sign_out_failed.registration.revocation = .unconfirmed;
    const warning = "\nDrinky cannot confirm revocation. You can disconnect in ChatGPT Settings.";
    try expectEvent(&success, .warning, removed ++ warning);
    try expectEvent(&failure, .failure, retained ++ warning);
}

test "a server event names the server after its account" {
    const account = accounts.testing.server;
    try expectEvent(
        &.{ .models_fetched = .{ .account = account, .server = "mlx", .count = 0 } },
        .warning,
        "Drinky fetched the model list of server/mlx. The server offers no model now.",
    );
    try expectEvent(
        &.{ .credential_reloaded = .{
            .account = account,
            .server = "a",
            .next = .{ .step = .fetch_models },
        } },
        .information,
        credential_reloaded ++ "Fetch the model list of server/a with /model.",
    );
    try expectEvent(
        &.{ .use_changed = .{ .account = .{
            .account = account,
            .server = "a",
            .step = .fetch_models,
        } } },
        .information,
        "Drinky now uses server/a. Fetch the model list of server/a with /model.",
    );
    try expectEvent(
        &.{ .use_changed = .{ .account = .{
            .account = account,
            .server = "a",
            .step = .select_model,
        } } },
        .information,
        "Drinky now uses server/a. Select a model of server/a with /model.",
    );
    try expectEvent(
        &.{ .signed_in = .{ .account = account, .server = "llama", .model = null } },
        .information,
        "Drinky signed in to server/llama.",
    );
    try expectEvent(
        &.{ .signed_in = .{ .account = account, .server = "llama", .model = "mlx/qwen4" } },
        .information,
        "Drinky signed in to server/llama and now uses server/mlx/qwen4.",
    );
    try expectEvent(
        &.{ .signed_out = .{
            .account = account,
            .server = "mlx",
            .next = .unchanged,
        } },
        .information,
        "Drinky signed out of server/mlx.",
    );
    try expectEvent(
        &.{ .signed_out = .{
            .account = account,
            .server = "mlx",
            .local = .{ .removed = .{ .models_remove_error = "StoreBusy" } },
            .next = .unchanged,
        } },
        .warning,
        "Drinky signed out of server/mlx.\n" ++
            "Drinky could not remove the saved model list of server/mlx " ++
            "because of error StoreBusy.",
    );
    try expectEvent(
        &.{ .key_unchecked = .{ .account = account, .server = "llama", .cause = "Timeout" } },
        .failure,
        "Drinky could not check the key of server/llama because of error Timeout.",
    );
}

test "a rejected or unchecked new key is a failure" {
    const key = accounts.testing.xai;
    try expectEvent(
        &.{ .key_rejected = .{ .account = key, .key = .new } },
        .failure,
        "The provider rejected the key.",
    );
    try expectEvent(
        &.{ .key_unchecked = .{ .account = key, .cause = "ModelListRequestFailed" } },
        .failure,
        "Drinky could not check the key of xai because of error ModelListRequestFailed.",
    );
}

test "an unsaved key names its path only when the store has one" {
    const key = accounts.testing.openai;
    const tail = " because of error AccessDenied. The sign-in stays active until Drinky exits.";
    try expectEvent(
        &.{ .credentials_unsaved = .{ .account = key, .path = null, .cause = "AccessDenied" } },
        .failure,
        "Drinky could not save the credentials for openai" ++ tail,
    );
    try expectEvent(
        &.{ .credentials_unsaved = .{
            .account = key,
            .path = "/auth.json",
            .cause = "AccessDenied",
        } },
        .failure,
        "Drinky could not save the credentials for openai to /auth.json" ++ tail,
    );
}

test "a sign-in failure names its cause, and a canceled sign-in is information" {
    const plan = accounts.testing.anthropic_claude;
    const cases = [_]struct {
        failure: application.Record.Event.SignInFailure,
        severity: ui.Message.Severity,
        text: []const u8,
    }{
        .{
            .failure = .{ .account = plan, .reason = .canceled, .cause = "Canceled" },
            .severity = .information,
            .text = "You canceled the sign-in to anthropic-claude.",
        },
        .{
            .failure = .{
                .account = plan,
                .reason = .not_authorized,
                .cause = "AuthorizationDenied",
            },
            .severity = .failure,
            .text = "The provider did not authorize Drinky. Start the sign-in again.",
        },
        .{
            .failure = .{ .account = plan, .reason = .failed, .cause = "BadTokenResponse" },
            .severity = .failure,
            .text = "Drinky could not sign in because of error BadTokenResponse.",
        },
    };
    for (&cases) |*case|
        try expectEvent(&.{ .sign_in_failed = case.failure }, case.severity, case.text);
}

test "OAuth failures ask for a retry before sign-out and storage failures explain the repair" {
    const retry = "Retry to check for a saved replacement. If no saved credential works, " ++
        "use /logout and then /login in the Drinky terminal. " ++
        "Skip /logout if the account is already signed out.";
    const repair = "Check that ~/.drinky/auth.json is a valid JSON object that Drinky can read " ++
        "and write. A repair cannot recover an unsaved refresh token. " ++ retry;
    const fetch = "Drinky could not fetch the model list of openai-codex because of error ";
    try expectEvent(
        &.{ .request_failed = .{ .reason = .sign_in_required, .details = null } },
        .failure,
        "Drinky could not use the credential. " ++ retry,
    );
    try expectEvent(
        &.{ .models_unfetched = .{
            .account = accounts.testing.openai_codex,
            .cause = "ModelListUnauthorized",
            .credential_failure = .sign_in_required,
        } },
        .failure,
        fetch ++ "ModelListUnauthorized. " ++ retry,
    );
    try expectEvent(
        &.{ .request_failed = .{ .reason = .credential_storage, .details = null } },
        .failure,
        "Drinky could not read or save the credential. " ++ repair,
    );
    try expectEvent(
        &.{ .models_unfetched = .{
            .account = accounts.testing.openai_codex,
            .cause = "CredentialStoreFailed",
            .credential_failure = .storage,
        } },
        .failure,
        fetch ++ "CredentialStoreFailed. " ++ repair,
    );
}

test "a failure and an attempt keep the reason sentence and add their details" {
    try expectEvent(
        &.{ .request_failed = .{
            .reason = .client_configuration,
            .details = "401 Unauthorized: User invalid.",
        } },
        .failure,
        "The provider rejected the OAuth client configuration (invalid_client). " ++
            "Details: 401 Unauthorized: User invalid.",
    );
    try expectEvent(
        &.{ .request_failed = .{ .reason = .unauthorized, .details = null } },
        .failure,
        "The credential is missing or invalid.",
    );
    try expectEvent(
        &.{ .request_failed = .{ .reason = .usage_limit_reached, .details = "App limit." } },
        .failure,
        "The request reached a usage limit. Details: App limit.",
    );
    try expectEvent(
        &.{ .request_failed = .{ .reason = .cyber_policy, .details = "Possible risk." } },
        .failure,
        "The provider blocked the request under its cybersecurity policy. Details: Possible risk.",
    );
    try expectEvent(
        &.{ .request_failed = .{ .reason = .network, .details = "Connection closed." } },
        .failure,
        "Drinky could not reach the provider. Details: Connection closed.",
    );
    try expectEvent(
        &.{ .attempt_failed = .{
            .attempt = 1,
            .reason = .account_unavailable,
            .details = "503 Service Unavailable: User unavailable.",
            .delay_ms = 500,
        } },
        .information,
        "Attempt 1 failed. Account information is temporarily unavailable. " ++
            "Drinky tries again in 500ms. Details: 503 Service Unavailable: User unavailable.",
    );
    try expectEvent(
        &.{ .request_failed = .{ .reason = .usage_unavailable, .details = null } },
        .failure,
        "Usage information is temporarily unavailable.",
    );
    try expectEvent(
        &.{ .attempt_failed = .{
            .attempt = 2,
            .reason = .overloaded,
            .details = "529 Overloaded: busy",
            .delay_ms = 1500,
        } },
        .information,
        "Attempt 2 failed. The provider is overloaded. Drinky tries again in 1.5s. " ++
            "Details: 529 Overloaded: busy",
    );
}

test "each report kind takes its severity" {
    const cases = [_]struct {
        event: application.Record.Event,
        severity: ui.Message.Severity,
    }{
        .{
            .event = .{ .skill_report = .{ .name_missing = "/s/SKILL.md" } },
            .severity = .warning,
        },
        .{
            .event = .{ .skill_report = .{ .name_differs = .{
                .path = "/s/SKILL.md",
                .name = "a",
                .directory = "b",
            } } },
            .severity = .warning,
        },
        .{
            .event = .{ .skill_report = .{ .description_shortened = .{
                .path = "/s/SKILL.md",
                .limit = 1024,
            } } },
            .severity = .warning,
        },
        .{
            .event = .{ .skill_report = .{ .metadata_ignored = "/s/SKILL.md" } },
            .severity = .warning,
        },
        .{
            .event = .{ .skill_report = .{ .description_missing = "/s/SKILL.md" } },
            .severity = .failure,
        },
        .{
            .event = .{ .skill_report = .{ .directory_invalid = .{
                .path = "/s/SKILL.md",
                .name = "Bad Name",
            } } },
            .severity = .failure,
        },
        .{
            .event = .{ .instruction_report = .{
                .scope = .project,
                .problem = .{ .empty = "/a" },
            } },
            .severity = .information,
        },
        .{
            .event = .{ .instruction_report = .{
                .scope = .project,
                .problem = .{ .duplicate = "/a" },
            } },
            .severity = .failure,
        },
        .{ .event = .{ .reports_omitted = .skills }, .severity = .failure },
        .{ .event = .{ .config_keys_omitted = "/config.json" }, .severity = .failure },
    };
    for (&cases) |*case| {
        const message = try event(std.testing.allocator, &case.event);
        defer message.deinit(std.testing.allocator);
        try std.testing.expectEqual(case.severity, message.severity);
    }
}

test "a sandbox report names the file, and a skipped directory names its reason" {
    const path = "/home/.drinky/sandbox.json";
    const cases = [_]struct {
        report: application.Record.Event.SandboxReport,
        text: []const u8,
    }{
        .{
            .report = .{ .unread = .{ .path = path, .cause = "SyntaxError" } },
            .text = "Drinky could not read the sandbox file /home/.drinky/sandbox.json because " ++
                "of error SyntaxError. The tools can write to no directory from that file.",
        },
        .{
            .report = .{ .entry_invalid = .{
                .path = path,
                .entry = "cargo",
                .reason = .relative,
            } },
            .text = "Drinky ignored the writable directory \"cargo\" in " ++
                "/home/.drinky/sandbox.json because the path must start with / or ~/.",
        },
        .{
            .report = .{ .entry_invalid = .{ .path = path, .entry = "/a", .reason = .nul } },
            .text = "Drinky ignored the writable directory \"/a\" in /home/.drinky/sandbox.json " ++
                "because the path contains a NUL character.",
        },
        .{
            .report = .{ .entries_capped = .{ .path = path, .limit = 32 } },
            .text = "Drinky used only the first 32 writable directories in " ++
                "/home/.drinky/sandbox.json.",
        },
    };
    for (&cases) |*case|
        try expectEvent(&.{ .sandbox_report = case.report }, .failure, case.text);
}

test "a refusal names the action of its command, and a silent refusal holds no text" {
    const gpa = std.testing.allocator;
    const cases = [_]struct {
        command: application.Command,
        refusal: application.Refusal,
        text: ?[]const u8,
    }{
        .{
            .command = .{ .send_message = "Task." },
            .refusal = .signed_out,
            .text = "Sign in with /login before you send a message.",
        },
        .{
            .command = .retry,
            .refusal = .no_model,
            .text = "Select a model with /model before you send a message.",
        },
        .{
            .command = .{ .invoke_skill = .{ .name = "other", .arguments = "", .line = "" } },
            .refusal = .{ .skill_unreadable = .{ .name = "demo", .cause = error.FileNotFound } },
            .text = "Drinky could not load the skill demo because of error FileNotFound.",
        },
        .{
            .command = .{ .select_account = accounts.testing.server },
            .refusal = .{ .servers_missing = accounts.testing.server },
            .text = "Set servers in ~/.drinky/config.json. Then run /new to use server.",
        },
        .{
            .command = .{ .submit_key = .{
                .account = accounts.testing.xai,
                .value = "a b",
            } },
            .refusal = .key_malformed,
            .text = "Remove the spaces, tabs, and line breaks from the key.",
        },
        .{
            .command = .{ .select_account = accounts.testing.openai_codex },
            .refusal = .{ .account_unloaded = .{
                .account = accounts.testing.openai_codex,
                .cause = error.BadCredentials,
            } },
            .text = "Drinky could not load the openai-codex account because of error " ++
                "BadCredentials. Fix it and restart Drinky.",
        },
        .{
            .command = .{ .send_message = "Private." },
            .refusal = .{ .account_unloaded = .{
                .account = accounts.testing.server,
                .server = application.ServerName.init("llama").?,
                .cause = error.BadCredentials,
            } },
            .text = "Drinky could not load the key of server/llama because of error " ++
                "BadCredentials. Fix it and restart Drinky.",
        },
        .{
            .command = .{ .fetch_models = .{ .account = accounts.testing.openai_codex } },
            .refusal = .signed_out,
            .text = null,
        },
        .{ .command = .{ .send_message = "Task." }, .refusal = .busy, .text = null },
        .{ .command = .retry, .refusal = .stale, .text = null },
    };
    for (&cases) |*case| {
        if (try refusal(gpa, &case.command, &case.refusal)) |message| {
            defer message.deinit(gpa);
            const text = case.text orelse return error.TestExpectedSilentRefusal;
            try std.testing.expectEqualStrings(text, message.content);
        } else try std.testing.expect(case.text == null);
    }
}

test "a file report escapes control bytes, and an invalid skill path shows its bytes" {
    try expectEvent(
        &.{ .skill_report = .{ .path_invalid = "user/\xff/SKILL.md" } },
        .failure,
        "Drinky skipped the skill path user/\\xff/SKILL.md because it is not valid UTF-8.",
    );
    try expectEvent(
        &.{ .instruction_report = .{
            .scope = .user,
            .problem = .{ .empty = "/home/\x1b[31m.md" },
        } },
        .information,
        "Drinky skipped the user instruction file /home/\\x1b[31m.md because the file is empty.",
    );
}

test "resume warnings explain the failure and the new session before the file path" {
    const cases = [_]struct {
        failure: @FieldType(application.State.Notice, "resume_failed"),
        reason: []const u8,
    }{
        .{ .failure = .{ .path = "typo.jso", .reason = .missing }, .reason = "missing" },
        .{
            .failure = .{ .path = "busy.json", .reason = .{ .lock_unavailable = null } },
            .reason = "the lock is unavailable",
        },
        .{
            .failure = .{ .path = "private.json", .reason = .{ .unreadable = "AccessDenied" } },
            .reason = "unreadable",
        },
        .{
            .failure = .{ .path = "broken.json", .reason = .{ .damaged = "ChecksumMismatch" } },
            .reason = "damaged",
        },
        .{
            .failure = .{ .path = "old.json", .reason = .incompatible },
            .reason = "incompatible",
        },
    };
    for (&cases) |*case| {
        const gpa = std.testing.allocator;
        const message = try notice(gpa, &.{ .resume_failed = case.failure });
        defer message.deinit(gpa);
        try std.testing.expectEqual(ui.Message.Severity.warning, message.severity);
        const path = std.mem.find(u8, message.content, case.failure.path).?;
        const summary = message.content[0..path];
        try std.testing.expect(std.mem.find(u8, summary, case.reason) != null);
        try std.testing.expect(std.mem.find(u8, summary, "Drinky started a new session.") != null);
    }
}

test "an event text releases every partial allocation" {
    try std.testing.checkAllAllocationFailures(core.testing.no_resize_allocator, checkEvent, .{});
}

fn checkEvent(gpa: std.mem.Allocator) !void {
    const message = try event(gpa, &.{ .skill_report = .{ .name_invalid = .{
        .path = "/skills/demo/SKILL.md",
        .name = "Bad\x00Name",
    } } });
    defer message.deinit(gpa);
    try std.testing.expectEqual(ui.Message.Severity.warning, message.severity);
    const session = try event(gpa, &.{ .session_file = "/tmp/a b.json" });
    defer session.deinit(gpa);
    try std.testing.expectEqual(ui.Message.Severity.information, session.severity);
    const failed = try notice(gpa, &.{ .resume_failed = .{
        .path = "a\x1b.json",
        .reason = .{ .unreadable = "AccessDenied" },
    } });
    defer failed.deinit(gpa);
    try std.testing.expect(std.mem.endsWith(u8, failed.content, "AccessDenied for a\\x1b.json."));
}
