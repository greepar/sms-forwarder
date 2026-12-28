const std = @import("std");
const A = std.mem.Allocator;
const S = []const u8;
const Z = [*:0]const u8;
const Ptr = *anyopaque;
const mm = "org.freedesktop.ModemManager1";
const messaging = mm ++ ".Modem.Messaging";
const sms = mm ++ ".Sms";
const name = "com.dumpling.SmsForwarder";
const Handler = *const fn (Ptr, ?Ptr, ?Ptr) callconv(.c) c_int;

// Resolve the system's libsystemd ABI at runtime for cross-compilation.
const Api = struct {
    open_system: *const fn (*Ptr) callconv(.c) c_int,
    unref: *const fn (Ptr) callconv(.c) ?Ptr,
    message_unref: *const fn (Ptr) callconv(.c) ?Ptr,
    message_read: *const fn (Ptr, Z, ...) callconv(.c) c_int,
    message_enter_container: *const fn (Ptr, u8, Z) callconv(.c) c_int,
    message_skip: *const fn (Ptr, Z) callconv(.c) c_int,
    message_exit_container: *const fn (Ptr) callconv(.c) c_int,
    call_method: *const fn (Ptr, Z, Z, Z, Z, ?Ptr, ?*Ptr, Z, ...) callconv(.c) c_int,
    get_property_string: *const fn (Ptr, Z, Z, Z, Z, ?Ptr, *Z) callconv(.c) c_int,
    add_match: *const fn (Ptr, ?Ptr, Z, Handler, ?Ptr) callconv(.c) c_int,
    request_name: *const fn (Ptr, Z, u64) callconv(.c) c_int,
    add_object: *const fn (Ptr, ?Ptr, Z, Handler, ?Ptr) callconv(.c) c_int,
    message_is_method_call: *const fn (Ptr, Z, Z) callconv(.c) c_int,
    reply_method_return: *const fn (Ptr, Z, ...) callconv(.c) c_int,
    reply_method_errno: *const fn (Ptr, c_int, ?Ptr) callconv(.c) c_int,
    process: *const fn (Ptr, ?Ptr) callconv(.c) c_int,
    wait: *const fn (Ptr, u64) callconv(.c) c_int,
};
var api: Api = undefined;
pub fn init() !void {
    var lib = try std.DynLib.open("libsystemd.so.0");
    inline for (comptime std.meta.fieldNames(Api)) |field| {
        @field(api, field) = lib.lookup(@FieldType(Api, field), "sd_bus_" ++ field) orelse return error.MissingSystemdSymbol;
    }
}
fn check(rc: c_int) !void {
    if (rc < 0) {
        std.log.err("D-Bus errno {d}", .{-rc});
        return error.DBus;
    }
}
fn open() !Ptr {
    var bus: Ptr = undefined;
    try check(api.open_system(&bus));
    return bus;
}
fn firstModem(a: A, bus: Ptr) !Z {
    var reply: Ptr = undefined;
    try check(api.call_method(bus, mm, "/org/freedesktop/ModemManager1", "org.freedesktop.DBus.ObjectManager", "GetManagedObjects", null, &reply, ""));
    defer _ = api.message_unref(reply);
    try check(api.message_enter_container(reply, 'a', "{oa{sa{sv}}}"));
    while (api.message_enter_container(reply, 'e', "oa{sa{sv}}") > 0) {
        var path: Z = undefined;
        if (api.message_read(reply, "o", &path) <= 0) return error.InvalidReply;
        if (std.mem.startsWith(u8, std.mem.span(path), "/org/freedesktop/ModemManager1/Modem/")) return (try a.dupeSentinel(u8, std.mem.span(path), 0)).ptr;
        try check(api.message_skip(reply, "a{sa{sv}}"));
        try check(api.message_exit_container(reply));
    }
    return error.NoModem;
}
pub fn send(a: A, number: S, text: S) ![:0]const u8 {
    if (number.len == 0 or std.mem.findScalar(u8, number, 0) != null or std.mem.findScalar(u8, text, 0) != null) return error.InvalidSms;
    const bus = try open();
    defer _ = api.unref(bus);
    const modem = try firstModem(a, bus);
    var reply: Ptr = undefined;
    try check(api.call_method(bus, mm, modem, messaging, "Create", null, &reply, "a{sv}", @as(c_int, 2), "number", "s", (try a.dupeSentinel(u8, number, 0)).ptr, "text", "s", (try a.dupeSentinel(u8, text, 0)).ptr));
    defer _ = api.message_unref(reply);
    var path: Z = undefined;
    if (api.message_read(reply, "o", &path) <= 0) return error.InvalidReply;
    try check(api.call_method(bus, mm, path, sms, "Send", null, null, ""));
    return a.dupeSentinel(u8, std.mem.span(path), 0);
}
fn method(m: Ptr, _: ?Ptr, _: ?Ptr) callconv(.c) c_int {
    if (api.message_is_method_call(m, name, "SendSms") <= 0) return 0;
    var number: Z = undefined;
    var text: Z = undefined;
    if (api.message_read(m, "ss", &number, &text) <= 0) return api.reply_method_errno(m, 22, null);
    var arena = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    defer arena.deinit();
    const path = send(arena.allocator(), std.mem.span(number), std.mem.span(text)) catch return api.reply_method_errno(m, 5, null);
    return api.reply_method_return(m, "s", path.ptr);
}
var pending: ?[:0]u8 = null;
fn added(m: Ptr, _: ?Ptr, _: ?Ptr) callconv(.c) c_int {
    var path: Z = undefined;
    var incoming: c_int = 0;
    if (api.message_read(m, "ob", &path, &incoming) > 0 and incoming != 0) {
        pending = std.heap.page_allocator.dupeSentinel(u8, std.mem.span(path), 0) catch return -12;
    }
    return 0;
}
fn prop(a: A, bus: Ptr, path: Z, key: Z) !S {
    var value: Z = undefined;
    try check(api.get_property_string(bus, mm, path, sms, key, null, &value));
    defer std.c.free(@ptrCast(@constCast(value)));
    return a.dupe(u8, std.mem.span(value));
}
extern "c" fn sleep(c_uint) c_uint;
fn receive(path: Z, context: anytype, comptime forward: anytype) !void {
    const bus = try open();
    defer _ = api.unref(bus);
    for (0..30) |i| {
        if (i > 0) _ = sleep(1);
        var arena = std.heap.ArenaAllocator.init(std.heap.page_allocator);
        defer arena.deinit();
        const a = arena.allocator();
        const text = try prop(a, bus, path, "Text");
        if (text.len > 0) return forward(a, context, try prop(a, bus, path, "Number"), text);
    }
    return error.EmptySms;
}
pub fn listen(context: anytype, comptime forward: anytype) !void {
    const bus = try open();
    defer _ = api.unref(bus);
    try check(api.add_match(bus, null, "type='signal',sender='" ++ mm ++ "',interface='" ++ messaging ++ "',member='Added'", added, null));
    if (api.request_name(bus, name, 0) >= 0) {
        try check(api.add_object(bus, null, "/com/dumpling/SmsForwarder", method, null));
    } else std.log.warn("D-Bus SendSms unavailable", .{});
    while (true) {
        const rc = api.process(bus, null);
        try check(rc);
        if (pending) |path| {
            pending = null;
            defer std.heap.page_allocator.free(path);
            receive(path.ptr, context, forward) catch |err| std.log.err("SMS: {s}", .{@errorName(err)});
        }
        if (rc == 0) try check(api.wait(bus, std.math.maxInt(u64)));
    }
}
