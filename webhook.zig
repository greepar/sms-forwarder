const std = @import("std");
const S = []const u8;
const A = std.mem.Allocator;
pub const sample =
    \\{"instance":"YOUR_INSTANCE","type":"direct","target":"YOUR_TARGET","text":"[msg]"}
;

fn escaped(a: A, value: S) !S {
    const quoted = try std.json.Stringify.valueAlloc(a, value, .{});
    return quoted[1 .. quoted.len - 1];
}

// All temporary storage belongs to the caller's per-message arena.
pub fn render(a: A, template: S, number: S, text: S) !S {
    const keys = [_]S{ "[msg]", "[number]", "{text}", "{number}", "{msg}" };
    const body = try escaped(a, text);
    const sender = try escaped(a, number);
    const values = [_]S{ body, sender, body, sender, try a.print("收到新短信！\n发件人: {s}\n内容: {s}", .{ number, text }) };
    var result: std.ArrayList(u8) = .empty;
    var rest = template;
    while (rest.len > 0) {
        for (keys, 0..) |k, i| {
            if (std.mem.startsWith(u8, rest, k)) {
                const value = if (i == 4) try escaped(a, values[i]) else values[i];
                if (result.items.len + value.len > 1024 * 1024) return error.PayloadTooLarge;
                try result.appendSlice(a, value);
                rest = rest[k.len..];
                break;
            }
        } else {
            try result.append(a, rest[0]);
            rest = rest[1..];
        }
    }
    _ = try std.json.parseFromSliceLeaky(std.json.Value, a, result.items, .{});
    return result.items;
}

pub fn validate(a: A, url: S, token: S, template: S) !void {
    if (!std.mem.startsWith(u8, url, "https://") and !std.mem.startsWith(u8, url, "http://")) return error.InvalidUrl;
    const uri = try std.Uri.parse(url);
    if (uri.host == null or std.mem.findAny(u8, url, " \t\r\n") != null or std.mem.findAny(u8, token, "\r\n") != null) return error.InvalidConfig;
    _ = try render(a, template, "123", "test");
}

// curl reads its config via stdin so secrets and SMS never appear in argv.
pub fn post(io: std.Io, a: A, url: S, token: S, payload: S) !void {
    const auth = if (token.len == 0) "" else try a.print("header = {s}\n", .{try std.json.Stringify.valueAlloc(a, try a.print("Authorization: Bearer {s}", .{token}), .{})});
    const config = try a.print("url = {s}\n{s}data-binary = {s}\n", .{ try std.json.Stringify.valueAlloc(a, url, .{}), auth, try std.json.Stringify.valueAlloc(a, payload, .{}) });
    var child = try std.process.spawn(io, .{ .argv = &.{ "curl", "-q", "-gsS", "--proto", "=http,https", "-m", "20", "-H", "Content-Type: application/json", "-o", "/dev/null", "-w", "%{http_code}", "-K", "-" }, .stdin = .pipe, .stdout = .pipe });
    defer child.kill(io);
    try child.stdin.?.writeStreamingAll(io, config);
    child.stdin.?.close(io);
    child.stdin = null;
    var code: [3]u8 = undefined;
    const n = try child.stdout.?.readStreaming(io, &.{&code});
    const status = try child.wait(io);
    if (status != .exited or status.exited != 0 or n != 3 or code[0] != '2') return error.WebhookFailed;
}

test "literal SMS, repeated markers, legacy templates" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const msg = "引号\"\n\\[msg]{number}😄";
    const got = try render(a,
        \\{"text":"[msg]|[msg]","sender":"[number]","old":"{msg}"}
    , "+86", msg);
    const obj = try std.json.parseFromSliceLeaky(struct { text: S, sender: S, old: S }, a, got, .{});
    try std.testing.expectEqualStrings(msg ++ "|" ++ msg, obj.text);
    try std.testing.expectEqualStrings("+86", obj.sender);
    try std.testing.expectEqualStrings("收到新短信！\n发件人: +86\n内容: " ++ msg, obj.old);
    try validate(a, "https://test.invalid", "", sample);
    try std.testing.expectError(error.SyntaxError, validate(a, "https://test.invalid", "", "{\"text\":[msg]}"));
}
