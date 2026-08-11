//! Comptime-only machinery: event-interface validation, handler-method
//! matching by name, and thunk generation. Nothing here exists at runtime
//! except the generated thunk functions themselves.

const std = @import("std");

/// An interface is a plain struct whose public declarations are all concrete
/// function types (`pub const onDamage = fn (f32) void;`). No fields, no
/// helper decls, no generic parameters — every decl becomes an event.
pub fn validate(comptime Events: type) void {
    comptime {
        if (@typeInfo(Events) != .@"struct")
            @compileError("ZEBus: interface must be a struct of function types, got " ++ @typeName(Events));
        const s = @typeInfo(Events).@"struct";
        if (s.fields.len != 0)
            @compileError("ZEBus: interface '" ++ @typeName(Events) ++ "' must not have fields; declare events as `pub const name = fn (...) T;`");
        if (s.decls.len == 0)
            @compileError("ZEBus: interface '" ++ @typeName(Events) ++ "' declares no events; declare them as `pub const name = fn (...) T;`");
        for (s.decls) |d| {
            const bad = "ZEBus: interface '" ++ @typeName(Events) ++ "': decl '" ++ d.name ++
                "' must be a concrete function type, e.g. `pub const " ++ d.name ++ " = fn (f32) void;`";
            if (@TypeOf(@field(Events, d.name)) != type) @compileError(bad);
            const F = @field(Events, d.name);
            if (@typeInfo(F) != .@"fn") @compileError(bad);
            const f = @typeInfo(F).@"fn";
            if (f.is_var_args) @compileError(bad ++ " (varargs are not supported)");
            if (f.return_type == null) @compileError(bad ++ " (generic return types are not supported)");
            for (f.params) |p| {
                if (p.type == null) @compileError(bad ++ " (generic/anytype parameters are not supported)");
            }
        }
    }
}

/// The events of the bus that `T` handles: every event whose name matches a
/// pub decl of `T`. Zero matches is a compile error (the handler would be
/// inert — usually a typo'd method name); a name match with a signature
/// mismatch is a compile error naming the offending part.
pub fn implementedEvents(comptime Events: type, comptime Event: type, comptime T: type) []const Event {
    comptime {
        // No kind-check on T here: Handler(T) is commonly a field of T itself,
        // and querying @typeInfo(T) at this point would be a dependency loop.
        // @hasDecl below rejects non-container types with its own error.
        const decls = @typeInfo(Events).@"struct".decls;
        var buf: [decls.len]Event = undefined;
        var n: usize = 0;
        for (decls) |d| {
            if (!@hasDecl(T, d.name)) continue;
            checkMethod(T, d.name, @field(Events, d.name));
            buf[n] = @field(Event, d.name);
            n += 1;
        }
        if (n == 0) {
            var names: []const u8 = "";
            for (decls, 0..) |d, i| names = names ++ (if (i == 0) "" else ", ") ++ d.name;
            @compileError("ZEBus: " ++ @typeName(T) ++
                " implements none of the bus events (expected at least one pub method named: " ++ names ++ ")");
        }
        const out = buf[0..n].*;
        return &out;
    }
}

/// Handler methods take `self: *T` first, then the event parameters verbatim,
/// with the event's return type. Const receivers are not accepted.
fn checkMethod(comptime T: type, comptime name: []const u8, comptime EventFn: type) void {
    comptime {
        const where = "ZEBus: " ++ @typeName(T) ++ "." ++ name;
        const expected = " (expected `" ++ expectedSignature(T, EventFn) ++ "`)";
        const e = @typeInfo(EventFn).@"fn";
        if (@typeInfo(@TypeOf(@field(T, name))) != .@"fn")
            @compileError(where ++ " matches an event name but is not a function" ++ expected);
        const m = @typeInfo(@TypeOf(@field(T, name))).@"fn";
        if (m.params.len != e.params.len + 1)
            @compileError(std.fmt.comptimePrint("{s} takes {d} parameter(s), expected {d}{s}", .{ where, m.params.len, e.params.len + 1, expected }));
        if (m.params[0].type == null or m.params[0].type.? != *T)
            @compileError(where ++ " must take `self: *" ++ @typeName(T) ++ "` as its first parameter" ++ expected);
        for (e.params, 0..) |p, i| {
            if (m.params[i + 1].type == null or m.params[i + 1].type.? != p.type.?)
                @compileError(std.fmt.comptimePrint("{s}: parameter {d} has the wrong type{s}", .{ where, i + 1, expected }));
        }
        if (m.return_type == null or m.return_type.? != e.return_type.?)
            @compileError(where ++ " has the wrong return type" ++ expected);
    }
}

fn expectedSignature(comptime T: type, comptime EventFn: type) []const u8 {
    comptime {
        const f = @typeInfo(EventFn).@"fn";
        var s: []const u8 = "fn (self: *" ++ @typeName(T);
        for (f.params) |p| s = s ++ ", " ++ @typeName(p.type.?);
        return s ++ ") " ++ @typeName(f.return_type.?);
    }
}

/// One generated trampoline per (handler type, event): casts the erased
/// context back to `*T` and calls the method. Returned type-erased; the bus
/// casts it back to `*const fn (*anyopaque, ArgsTuple(EventFn)) Return` —
/// exact by construction, since a thunk is only ever stored in the node of
/// the event it was generated for.
pub fn thunk(comptime T: type, comptime name: []const u8, comptime EventFn: type) *const anyopaque {
    const S = struct {
        fn call(ctx: *anyopaque, args: std.meta.ArgsTuple(EventFn)) @typeInfo(EventFn).@"fn".return_type.? {
            const self: *T = @ptrCast(@alignCast(ctx));
            var full: std.meta.ArgsTuple(@TypeOf(@field(T, name))) = undefined;
            full[0] = self;
            inline for (0..@typeInfo(std.meta.ArgsTuple(EventFn)).@"struct".fields.len) |i| {
                full[i + 1] = args[i];
            }
            return @call(.auto, @field(T, name), full);
        }
    };
    return @ptrCast(&S.call);
}
