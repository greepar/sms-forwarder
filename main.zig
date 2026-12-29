const std = @import("std");
const hook = @import("webhook.zig");
const modem = @import("modem.zig");
const S = []const u8;
const A = std.mem.Allocator;
const print = std.debug.print;
const dir = std.Io.Dir.cwd();
const config = "/etc/sms_forwarder.conf";
const blacklist = "/etc/sms_forwarder_blacklist.conf";
const unit = "/etc/systemd/system/sms-forwarder.service";
const bin = "/usr/local/bin/sms-forwarder";
var io: std.Io = undefined;
fn eq(x: S, y: S) bool {
    return std.mem.eql(u8, x, y);
}
fn trim(x: S) S {
    return std.mem.trim(u8, x, " \r\n\t");
}
fn read(a: A, path: S) !S {
    return dir.readFileAlloc(io, path, a, .limited(1024 * 1024)) catch |err| switch (err) {
        error.FileNotFound => "",
        else => return err,
    };
}
fn write(path: S, data: S) !void {
    var file = try dir.createFileAtomic(io, path, .{ .replace = true, .permissions = .fromMode(if (eq(path, unit)) 0o644 else 0o600) });
    defer file.deinit(io);
    try file.file.writeStreamingAll(io, data);
    try file.replace(io);
}
const Config = struct {
    WEBHOOK_URL: S = "",
    WEBHOOK_BODY: S = "{\"text\":\"[msg]\"}",
    TOKEN: S = "",
    API_BIND: S = "127.0.0.1",
    API_PORT: S = "8900",
    API_PREFIX: S = "",
    API_TOKEN: S = "",
    fn parse(data: S) Config {
        var c: Config = .{};
        var lines = std.mem.tokenizeScalar(u8, data, '\n');
        while (lines.next()) |line| {
            const i = std.mem.findScalar(u8, line, '=') orelse continue;
            var v = trim(line[i + 1 ..]);
            if (v.len >= 2 and v[0] == '"' and v[v.len - 1] == '"') v = v[1 .. v.len - 1];
            if (v.len == 0) continue;
            inline for (comptime std.meta.fieldNames(Config)) |key| {
                if (eq(trim(line[0..i]), key)) @field(c, key) = v;
            }
        }
        c.API_PREFIX = std.mem.trim(u8, c.API_PREFIX, "/");
        return c;
    }
    fn auth(c: Config) S {
        return if (c.API_TOKEN.len > 0) c.API_TOKEN else c.TOKEN;
    }
    fn address(c: Config) !std.Io.net.IpAddress {
        const port = try std.fmt.parseInt(u16, c.API_PORT, 10);
        if (port == 0) return error.InvalidPort;
        if (c.auth().len == 0 and !eq(c.API_BIND, "127.0.0.1")) return error.ApiTokenRequired;
        return .parseIp4(c.API_BIND, port);
    }
    fn save(c: Config, a: A) !void {
        _ = try c.address();
        if (c.WEBHOOK_URL.len > 0) try hook.validate(a, c.WEBHOOK_URL, c.TOKEN, c.WEBHOOK_BODY);
        var out: std.ArrayList(u8) = .empty;
        inline for (comptime std.meta.fieldNames(Config)) |key| {
            const v = @field(c, key);
            if (std.mem.findAny(u8, v, "\r\n") != null) return error.InvalidConfig;
            try out.appendSlice(a, try a.print(key ++ "=\"{s}\"\n", .{v}));
        }
        try write(config, out.items);
    }
};
fn digits(a: A, x: S) !S {
    var out: std.ArrayList(u8) = .empty;
    for (x) |ch| if (std.ascii.isDigit(ch)) {
        try out.append(a, ch);
    };
    return out.items;
}
fn matches(x: S, y: S) bool {
    return x.len > 0 and (eq(x, y) or (x.len >= 4 and y.len >= 4 and (std.mem.endsWith(u8, x, y) or std.mem.endsWith(u8, y, x))));
}
fn blocked(a: A, number: S) !bool {
    const n = try digits(a, number);
    var lines = std.mem.tokenizeScalar(u8, try read(a, blacklist), '\n');
    while (lines.next()) |line| if (matches(n, try digits(a, line))) return true;
    return false;
}
fn update(a: A, number: S, add: bool) !void {
    const n = try digits(a, number);
    if (n.len == 0) return error.InvalidNumber;
    var lines = std.mem.tokenizeScalar(u8, try read(a, blacklist), '\n');
    var out: std.ArrayList(u8) = .empty;
    while (lines.next()) |line| {
        if (eq(n, try digits(a, line))) continue;
        try out.appendSlice(a, line);
        try out.append(a, '\n');
    }
    if (add) try out.appendSlice(a, try a.print("{s}\n", .{n}));
    try write(blacklist, out.items);
}
fn forward(a: A, c: Config, number: S, text: S) !void {
    if (try blocked(a, number) or c.WEBHOOK_URL.len == 0) return;
    try hook.post(io, a, c.WEBHOOK_URL, c.TOKEN, try hook.render(a, c.WEBHOOK_BODY, number, text));
    print("Webhook 推送成功\n", .{});
}

const Req = std.http.Server.Request;
fn reply(r: *Req, status: std.http.Status, data: S) !void {
    try r.respond(data, .{ .status = status, .keep_alive = false, .extra_headers = &.{.{ .name = "Content-Type", .value = "application/json" }} });
}
fn handle(c: Config, stream: std.Io.net.Stream) !void {
    var arena = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var buf: [16384]u8 = undefined;
    var out: [1024]u8 = undefined;
    var input = stream.reader(io, &buf);
    var output = stream.writer(io, &out);
    var server = std.http.Server.init(&input.interface, &output.interface);
    var r = try server.receiveHead();
    const prefix = if (c.API_PREFIX.len == 0) "" else try a.print("/{s}", .{c.API_PREFIX});
    const base = try a.print("{s}/api/", .{prefix});
    var headers = r.iterateHeaders();
    var auth: S = "";
    while (headers.next()) |h| if (std.ascii.eqlIgnoreCase(h.name, "authorization")) {
        auth = h.value;
    };
    if (c.auth().len > 0 and !eq(auth, try a.print("Bearer {s}", .{c.auth()}))) return reply(&r, .unauthorized, "{\"ok\":false,\"error\":\"unauthorized\"}");
    if (r.head.method == .GET and eq(r.head.target, try a.print("{s}status", .{base}))) return reply(&r, .ok, try std.json.Stringify.valueAlloc(a, .{ .status = "ok", .port = try std.fmt.parseInt(u16, c.API_PORT, 10), .prefix = prefix, .webhook = c.WEBHOOK_URL.len > 0 }, .{}));
    if (r.head.method != .POST or !eq(r.head.target, try a.print("{s}send_sms", .{base}))) return reply(&r, .not_found, "{\"ok\":false}");
    var tmp: [4096]u8 = undefined;
    const reader = try r.readerExpectContinue(&tmp);
    const bad = "{\"ok\":false,\"error\":\"invalid SMS\"}";
    const data = reader.allocRemaining(a, .limited(65536)) catch return reply(&r, .bad_request, bad);
    const msg = std.json.parseFromSliceLeaky(struct { number: S, text: S }, a, data, .{ .ignore_unknown_fields = true }) catch return reply(&r, .bad_request, bad);
    if (msg.number.len == 0) return reply(&r, .bad_request, bad);
    const path = modem.send(a, msg.number, msg.text) catch return reply(&r, .internal_server_error, "{\"ok\":false,\"error\":\"send failed\"}");
    return reply(&r, .ok, try std.json.Stringify.valueAlloc(a, .{ .ok = true, .sms = path }, .{}));
}
fn serve(c: Config, listener: *std.Io.net.Server) void {
    while (true) {
        const stream = listener.accept(io) catch |err| {
            std.log.err("HTTP: {s}", .{@errorName(err)});
            return;
        };
        defer stream.close(io);
        handle(c, stream) catch |err| std.log.warn("HTTP: {s}", .{@errorName(err)});
    }
}
pub fn main(init: std.process.Init) !void {
    io = init.io;
    const a = init.arena.allocator();
    const args = try init.minimal.args.toSlice(a);
    const c = Config.parse(try read(a, config));
    if (args.len == 1) return menu(a, c);
    const cmd = args[1];
    if (eq(cmd, "preview") and args.len == 4) {
        print("{s}\n", .{try hook.render(a, c.WEBHOOK_BODY, args[2], args[3])});
    } else if (eq(cmd, "send") and args.len == 4) {
        try modem.init();
        print("{s}\n", .{try modem.send(a, args[2], args[3])});
    } else if ((eq(cmd, "block") or eq(cmd, "unblock")) and args.len == 3) {
        try update(a, args[2], eq(cmd, "block"));
    } else if (eq(cmd, "daemon")) {
        if (c.WEBHOOK_URL.len > 0) try hook.validate(a, c.WEBHOOK_URL, c.TOKEN, c.WEBHOOK_BODY);
        try modem.init();
        if (c.auth().len > 0) {
            const listener = try a.create(std.Io.net.Server);
            listener.* = try (try c.address()).listen(io, .{ .reuse_address = true });
            (try std.Thread.spawn(.{}, serve, .{ c, listener })).detach();
        } else print("未设置 Token，本地 HTTP API 已禁用。\n", .{});
        try modem.listen(c, forward);
    } else return error.InvalidArguments;
}
fn run(argv: []const S) !void {
    var child = try std.process.spawn(io, .{ .argv = argv });
    if (!(try child.wait(io)).success()) return error.CommandFailed;
}
fn ask(a: A, in: *std.Io.Reader, label: S, default: S) !S {
    print("{s}", .{label});
    const line = trim((try in.takeDelimiter('\n')) orelse return error.EndOfStream);
    if (line.len == 0) return default;
    if (eq(line, "-")) return "";
    return a.dupe(u8, line);
}
fn secret(a: A, in: *std.Io.Reader, label: S, default: S) !S {
    const old = std.posix.tcgetattr(0) catch return ask(a, in, label, default);
    var settings = old;
    settings.lflag.ECHO = false;
    try std.posix.tcsetattr(0, .NOW, settings);
    defer {
        std.posix.tcsetattr(0, .NOW, old) catch {};
        print("\n", .{});
    }
    return ask(a, in, label, default);
}
fn readTemplate(a: A, in: *std.Io.Reader, default: S) !S {
    var buf: std.ArrayList(u8) = .empty;
    var depth: usize = 0;
    var quoted = false;
    while (true) {
        const raw = (try in.takeDelimiter('\n')) orelse return error.EndOfStream;
        const line = std.mem.trimEnd(u8, raw, "\r");
        if (buf.items.len == 0 and trim(line).len == 0) return default;
        if (buf.items.len + line.len > 65535) return error.TemplateTooLong;
        var escaped = false;
        for (line) |ch| {
            if (escaped) {
                escaped = false;
                continue;
            }
            if (quoted and ch == '\\') {
                escaped = true;
                continue;
            }
            if (ch == '"') quoted = !quoted;
            if (!quoted) switch (ch) {
                '{', '[' => depth += 1,
                '}', ']' => depth -|= 1,
                else => {},
            };
        }
        try buf.appendSlice(a, line);
        if (depth == 0 and !quoted) return trim(buf.items);
        if (escaped) return error.InvalidTemplate;
        try buf.appendSlice(a, if (quoted) "\\n" else " ");
    }
}

test "multiline template preserves string breaks and next prompt" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var in = std.Io.Reader.fixed("{\r\n\n  \"text\": \"}\\\"\n[msg]\\nend\"\n}\ny\n");
    const body = try readTemplate(a, &in, "");
    const c = Config.parse(try a.print("WEBHOOK_BODY=\"{s}\"\n", .{body}));
    const payload = try hook.render(a, c.WEBHOOK_BODY, "123", "a\nb");
    const obj = try std.json.parseFromSliceLeaky(struct { text: S }, a, payload, .{});
    try std.testing.expectEqualStrings("}\"\na\nb\nend", obj.text);
    try std.testing.expectEqualStrings("y", (try in.takeDelimiter('\n')).?);
}

fn pushConfig(a: A, in: *std.Io.Reader, c: *Config) !void {
    print("回车保留当前值，输入 - 清空。JSON 示例\n{s}\n", .{hook.sample});
    c.WEBHOOK_URL = try ask(a, in, "完整 Webhook URL: ", c.WEBHOOK_URL);
    c.TOKEN = try secret(a, in, "Bearer Token（可选）: ", c.TOKEN);
    print("当前模板 {s}\n", .{c.WEBHOOK_BODY});
    print("JSON 模板（可粘贴多行，闭合后按回车，[msg] 正文，[number] 发件人）: ", .{});
    c.WEBHOOK_BODY = try readTemplate(a, in, c.WEBHOOK_BODY);
    try hook.validate(a, c.WEBHOOK_URL, c.TOKEN, c.WEBHOOK_BODY);
    try c.save(a);
}
const service =
    \\[Unit]
    \\Description=ModemManager SMS forwarder
    \\After=ModemManager.service network-online.target
    \\Wants=ModemManager.service network-online.target
    \\
    \\[Service]
    \\ExecStart=/usr/local/bin/sms-forwarder daemon
    \\Restart=on-failure
    \\RestartSec=5
    \\
    \\[Install]
    \\WantedBy=multi-user.target
    \\
;
extern "c" fn getpid() c_int;
fn menu(a: A, initial: Config) !void {
    var c = initial;
    var buf: [65536]u8 = undefined;
    var stdin = std.Io.File.stdin().readerStreaming(io, &buf);
    const in = &stdin.interface;
    while (true) {
        const choice = ask(a, in, "\n1 安装/重启服务   2 停止服务   3 修改推送配置\n4 修改本地 API    5 状态和日志 6 发送短信\n7 加入黑名单      8 移出黑名单 9 卸载并清理   0 退出\n请选择: ", "") catch |err| switch (err) {
            error.EndOfStream => return,
            else => return err,
        };
        if (choice.len != 1) continue;
        switch (choice[0]) {
            '0' => return,
            '1' => {
                if (c.WEBHOOK_URL.len == 0) try pushConfig(a, in, &c);
                const exe = try a.print("/proc/{d}/exe", .{getpid()});
                var path: [4096]u8 = undefined;
                if (!eq(path[0..try dir.readLink(io, exe, &path)], bin)) try run(&.{ "install", "-m", "755", exe, bin });
                try write(unit, service);
                try run(&.{ "systemctl", "daemon-reload" });
                try run(&.{ "systemctl", "enable", "sms-forwarder" });
                try run(&.{ "systemctl", "restart", "sms-forwarder" });
            },
            '2' => try run(&.{ "systemctl", "stop", "sms-forwarder" }),
            '3', '4' => {
                if (choice[0] == '3') try pushConfig(a, in, &c) else {
                    c.API_BIND = try ask(a, in, "监听 IPv4 [默认 127.0.0.1]: ", c.API_BIND);
                    c.API_PORT = try ask(a, in, "端口 [默认 8900]: ", c.API_PORT);
                    c.API_PREFIX = std.mem.trim(u8, try ask(a, in, "路径前缀（- 清空）: ", c.API_PREFIX), "/");
                    c.API_TOKEN = try secret(a, in, "API Token（- 恢复使用推送 Token）: ", c.API_TOKEN);
                    try c.save(a);
                }
                print("配置已保存，运行中的服务需要重启。\n", .{});
                if (eq(try ask(a, in, "现在重启？[y/N] ", ""), "y")) try run(&.{ "systemctl", "restart", "sms-forwarder" });
            },
            '5' => {
                run(&.{ "systemctl", "status", "--no-pager", "sms-forwarder" }) catch {};
                try run(&.{ "journalctl", "-fu", "sms-forwarder" });
            },
            '6' => {
                try modem.init();
                const number = try ask(a, in, "号码: ", "");
                print("{s}\n", .{try modem.send(a, number, try ask(a, in, "正文: ", ""))});
            },
            '7', '8' => try update(a, try ask(a, in, "号码: ", ""), choice[0] == '7'),
            '9' => {
                if (!eq(try ask(a, in, "确认删除服务、程序、配置和黑名单？输入 DELETE: ", ""), "DELETE")) continue;
                try run(&.{ "systemctl", "disable", "--now", "sms-forwarder" });
                try run(&.{ "rm", "-f", unit, config, blacklist, bin });
                try run(&.{ "systemctl", "daemon-reload" });
                return;
            },
            else => continue,
        }
    }
}
test "old config and blacklist" {
    const c = Config.parse("WEBHOOK_URL=\"value=a=b\"\nWEBHOOK_BODY=\"{\"text\":\"{msg}\"}\"\nTOKEN=abc\n");
    try std.testing.expectEqualStrings("value=a=b", c.WEBHOOK_URL);
    try std.testing.expectEqualStrings("{\"text\":\"{msg}\"}", c.WEBHOOK_BODY);
    try std.testing.expectEqualStrings("abc", c.auth());
    try std.testing.expect(matches("8612345", "12345"));
    try std.testing.expect(!matches("8612345", "345"));
}
test {
    _ = hook;
}
