const std = @import("std");

const core = @import("core");

const output = @import("output.zig");

pub const Description = struct {
    pub fn jsonParse(
        _: std.mem.Allocator,
        source: *std.json.Scanner,
        _: std.json.ParseOptions,
    ) !Description {
        if (try source.peekNextTokenType() != .string) return error.UnexpectedToken;
        try source.skipValue();
        return .{};
    }
};

const Problem = union(enum) {
    malformed,
    missing: []const u8,
    duplicate: []const u8,
    mistyped: struct { name: []const u8, expected: []const u8 },

    pub fn failure(
        self: *const Problem,
        gpa: std.mem.Allocator,
        tool: []const u8,
    ) error{OutOfMemory}!core.Tool.Output {
        return switch (self.*) {
            .malformed => output.failure(
                gpa,
                .invalid_arguments,
                "The {s} arguments must form a valid JSON object.",
                .{tool},
            ),
            .missing => |name| output.failure(
                gpa,
                .invalid_arguments,
                "The {s} call is missing the required argument \"{s}\".",
                .{ tool, name },
            ),
            .duplicate => |name| output.failure(
                gpa,
                .invalid_arguments,
                "The {s} call repeats the argument \"{s}\". Send it only once.",
                .{ tool, name },
            ),
            .mistyped => |field| output.failure(
                gpa,
                .invalid_arguments,
                "The {s} argument \"{s}\" must be {s}.",
                .{ tool, field.name, field.expected },
            ),
        };
    }
};

fn Result(comptime Args: type) type {
    return union(enum) {
        valid: struct {
            arena: std.heap.ArenaAllocator,
            value: Args,

            pub fn deinit(self: *const @This()) void {
                self.arena.deinit();
            }
        },
        invalid: Problem,
    };
}

pub fn input(
    comptime Args: type,
    gpa: std.mem.Allocator,
    input_json: []const u8,
) error{OutOfMemory}!Result(Args) {
    var arena: std.heap.ArenaAllocator = .init(gpa);
    errdefer arena.deinit();
    var scanner = std.json.Scanner.initCompleteInput(gpa, input_json);
    defer scanner.deinit();
    var args: Args = undefined;
    const problem = object(Args, arena.allocator(), &scanner, &args) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => Problem.malformed,
    };
    if (problem) |invalid| {
        arena.deinit();
        return .{ .invalid = invalid };
    }
    return .{ .valid = .{ .arena = arena, .value = args } };
}

fn object(
    comptime Args: type,
    arena: std.mem.Allocator,
    scanner: *std.json.Scanner,
    args: *Args,
) !?Problem {
    const info = @typeInfo(Args).@"struct";
    const options: std.json.ParseOptions = .{
        .allocate = .alloc_if_needed,
        .max_value_len = scanner.input.len,
    };
    if (try scanner.next() != .object_begin) return .malformed;
    var seen: [info.field_names.len]bool = @splat(false);
    while (try scanner.peekNextTokenType() != .object_end) {
        const key = switch (try scanner.nextAllocMax(arena, .alloc_if_needed, scanner.input.len)) {
            inline .string, .allocated_string => |text| text,
            else => return .malformed,
        };
        inline for (info.field_names, info.field_types, 0..) |name, Field, index| {
            if (std.mem.eql(u8, key, name)) {
                if (seen[index]) return .{ .duplicate = name };
                seen[index] = true;
                const value = std.json.innerParse(Field, arena, scanner, options);
                @field(args, name) = value catch |err| switch (err) {
                    error.OutOfMemory, error.SyntaxError, error.UnexpectedEndOfInput => return err,
                    else => return .{ .mistyped = .{
                        .name = name,
                        .expected = expectedValue(Field, name, err),
                    } },
                };
                break;
            }
        } else try scanner.skipValue();
    }
    _ = try scanner.next();
    if (try scanner.next() != .end_of_document) return .malformed;
    inline for (info.field_names, info.field_types, 0..) |name, Field, index| {
        if (!seen[index]) @field(args, name) = info.field_attrs[index].defaultValue(Field) orelse
            return .{ .missing = name };
    }
    return null;
}

fn expectedValue(
    comptime Field: type,
    comptime name: []const u8,
    err: std.json.ParseError(std.json.Scanner),
) []const u8 {
    switch (comptime parameterType(Field)) {
        .string => return "a string",
        .boolean => return "a boolean",
        .integer => {
            const positive = comptime std.mem.eql(u8, name, "limit");
            if (err == error.Overflow) return std.fmt.comptimePrint(
                "an integer from {d} to {d}",
                .{ @intFromBool(positive), std.math.maxInt(valueType(Field)) },
            );
            return if (positive) "a positive integer" else "a nonnegative integer";
        },
    }
}

pub fn check(comptime Args: type, comptime parameters: []const core.Tool.Parameter) void {
    comptime {
        const info = @typeInfo(Args).@"struct";
        for (info.field_names, info.field_types, info.field_attrs) |name, field_type, attributes| {
            for (parameters) |parameter| {
                if (!std.mem.eql(u8, name, parameter.name)) continue;
                const requested = field_type == Description or attributes.default_value_ptr == null;
                if (requested != parameter.required) {
                    @compileError("field '" ++ name ++
                        "' required-ness disagrees with its parameter");
                }
                if (parameterType(field_type) != parameter.type) {
                    @compileError("field '" ++ name ++ "' type disagrees with its parameter");
                }
                break;
            } else @compileError("field '" ++ name ++ "' is not an advertised parameter");
        }
        for (parameters) |parameter| {
            for (info.field_names) |name| {
                if (std.mem.eql(u8, parameter.name, name)) break;
            } else @compileError("parameter '" ++ parameter.name ++ "' has no matching field");
        }
    }
}

fn valueType(comptime Field: type) type {
    return switch (@typeInfo(Field)) {
        .optional => |optional| optional.child,
        else => Field,
    };
}

fn parameterType(comptime Field: type) core.Tool.Parameter.Type {
    const Value = valueType(Field);
    if (Value == []const u8 or Value == Description) return .string;
    if (Value == bool) return .boolean;
    if (@typeInfo(Value) == .int and @typeInfo(Value).int.signedness == .unsigned) return .integer;
    @compileError("unsupported argument type: " ++ @typeName(Field));
}

test "the typed parse takes a quoted or an integral number for an integer" {
    const Args = struct { path: []const u8, limit: ?usize = null };
    inline for (.{ "\"3\"", "3.0", "3" }) |number| {
        const arguments = "{\"path\":\"a.zig\",\"limit\":" ++ number ++ "}";
        const parsed = (try input(Args, std.testing.allocator, arguments)).valid;
        defer parsed.deinit();
        try std.testing.expectEqualStrings("a.zig", parsed.value.path);
        try std.testing.expectEqual(@as(?usize, 3), parsed.value.limit);
    }
}

test "a negative integer, a broken key and trailing JSON are invalid" {
    const Args = struct { limit: ?usize = null };
    for ([_][]const u8{ "{\"limit\":-3}", "{\"li", "{}{}" }) |arguments| {
        const result = try input(Args, std.testing.allocator, arguments);
        defer if (result == .valid) result.valid.deinit();
        try std.testing.expect(result == .invalid);
    }
}
