//! relman-min (SPEC.md) in Zig with the standard library only (hand-written
//! argument loop, std.http.Client, std.json).
const std = @import("std");
const Io = std.Io;
const posix = std.posix;

const usage = "usage: relman-min [--json] api <URL> [--token <TOKEN>] | download <URL> -o <FILE> | config <KEY> [<VALUE>] | run -- <COMMAND>...\n";

var child_pgid = std.atomic.Value(i32).init(0);
var got_signal = std.atomic.Value(i32).init(0);

fn onSignal(sig: posix.SIG) callconv(.c) void {
    _ = got_signal.cmpxchgStrong(0, @intCast(@intFromEnum(sig)), .seq_cst, .seq_cst);
    const g = child_pgid.load(.seq_cst);
    if (g > 0) posix.kill(-g, .TERM) catch {};
}

const App = struct {
    io: Io,
    gpa: std.mem.Allocator,
    json: bool,

    fn out(app: App, bytes: []const u8) void {
        var buf: [4096]u8 = undefined;
        var w: Io.File.Writer = .init(.stdout(), app.io, &buf);
        w.interface.writeAll(bytes) catch {};
        w.interface.flush() catch {};
    }

    fn fail(app: App, msg: []const u8) u8 {
        var buf: [4096]u8 = undefined;
        var w: Io.File.Writer = .init(.stderr(), app.io, &buf);
        if (app.json) {
            w.interface.writeAll("{\"error\":") catch {};
            std.json.Stringify.value(msg, .{}, &w.interface) catch {};
            w.interface.writeAll("}\n") catch {};
        } else {
            w.interface.print("relman-min: {s}\n", .{msg}) catch {};
        }
        w.interface.flush() catch {};
        return 1;
    }

    fn api(app: App, url: []const u8, token: ?[]const u8) u8 {
        var client: std.http.Client = .{ .allocator = app.gpa, .io = app.io };
        defer client.deinit();
        var body: Io.Writer.Allocating = .init(app.gpa);
        defer body.deinit();
        var auth_buf: [512]u8 = undefined;
        var headers: std.http.Client.Request.Headers = .{};
        if (token) |t| {
            headers.authorization = .{ .override = std.fmt.bufPrint(&auth_buf, "Bearer {s}", .{t}) catch return app.fail("token too long") };
        }
        const res = client.fetch(.{ .location = .{ .url = url }, .response_writer = &body.writer, .headers = headers }) catch |e| return app.fail(@errorName(e));
        const status: u16 = @intFromEnum(res.status);
        if (app.json) {
            const s = std.json.Stringify.valueAlloc(app.gpa, body.written(), .{}) catch return app.fail("out of memory");
            const line = std.fmt.allocPrint(app.gpa, "{{\"status\":{d},\"body\":{s}}}\n", .{ status, s }) catch return app.fail("out of memory");
            app.out(line);
        } else {
            app.out(body.written());
        }
        return if (status >= 200 and status < 300) 0 else 1;
    }

    const Beside = struct { file: Io.File, name: []const u8 };

    /// A new file beside `target`, created exclusively under the first free
    /// name `<target>.<n><suffix>`, so no other file there is ever written.
    fn createBeside(app: App, target: []const u8, suffix: []const u8) !Beside {
        const cwd = Io.Dir.cwd();
        var n: u32 = 0;
        while (n < 1000) : (n += 1) {
            const name = try std.fmt.allocPrint(app.gpa, "{s}.{d}{s}", .{ target, n, suffix });
            const file = cwd.createFile(app.io, name, .{ .exclusive = true }) catch |e| switch (e) {
                error.PathAlreadyExists => continue,
                else => return e,
            };
            return .{ .file = file, .name = name };
        }
        return error.PathAlreadyExists;
    }

    fn download(app: App, url: []const u8, output: []const u8) u8 {
        var client: std.http.Client = .{ .allocator = app.gpa, .io = app.io };
        defer client.deinit();
        const cwd = Io.Dir.cwd();
        const created = app.createBeside(output, ".part") catch |e| return app.fail(@errorName(e));
        const file = created.file;
        const tmp = created.name;
        var buf: [65536]u8 = undefined;
        var fw: Io.File.Writer = .init(file, app.io, &buf);
        const res = client.fetch(.{ .location = .{ .url = url }, .response_writer = &fw.interface }) catch |e| {
            file.close(app.io);
            cwd.deleteFile(app.io, tmp) catch {};
            return app.fail(@errorName(e));
        };
        // Written (the buffer flushed, its error checked) and closed, not
        // synced to disk (as std/fetch and curl).
        fw.interface.flush() catch |e| {
            file.close(app.io);
            cwd.deleteFile(app.io, tmp) catch {};
            return app.fail(@errorName(e));
        };
        file.close(app.io);
        const status: u16 = @intFromEnum(res.status);
        if (status < 200 or status > 299) {
            cwd.deleteFile(app.io, tmp) catch {};
            return app.fail("HTTP error status");
        }
        Io.Dir.rename(cwd, tmp, cwd, output, app.io) catch |e| {
            cwd.deleteFile(app.io, tmp) catch {};
            return app.fail(@errorName(e));
        };
        return 0;
    }

    fn config(app: App, environ: *std.process.Environ.Map, key: []const u8, value: ?[]const u8) u8 {
        const path = environ.get("RELMAN_MIN_CONFIG") orelse blk: {
            const base = environ.get("XDG_CONFIG_HOME") orelse (std.fmt.allocPrint(app.gpa, "{s}/.config", .{environ.get("HOME") orelse "."}) catch return app.fail("out of memory"));
            break :blk std.fmt.allocPrint(app.gpa, "{s}/relman-min/config.json", .{base}) catch return app.fail("out of memory");
        };
        const cwd = Io.Dir.cwd();
        var doc: std.json.ObjectMap = .empty;
        var parsed: ?std.json.Parsed(std.json.Value) = null;
        if (cwd.readFileAlloc(app.io, path, app.gpa, .limited(1 << 20))) |text| {
            parsed = std.json.parseFromSlice(std.json.Value, app.gpa, text, .{}) catch return app.fail("config: not a JSON object");
            switch (parsed.?.value) {
                .object => |o| doc = o,
                else => return app.fail("config: not a JSON object"),
            }
        } else |err| switch (err) {
            error.FileNotFound => {}, // only a missing file is an empty config
            else => return app.fail(@errorName(err)),
        }
        // A JSON object of strings only: written back, another value could
        // change (std.json reads a long fraction as an f64).
        for (doc.values()) |dv| switch (dv) {
            .string => {},
            else => return app.fail("config: not a JSON object of strings"),
        };
        if (value) |v| {
            // A command line can carry any bytes; the file holds only UTF-8.
            if (!std.unicode.utf8ValidateSlice(key) or !std.unicode.utf8ValidateSlice(v)) return app.fail("config: the key and the value must be valid UTF-8");
            _ = doc.orderedRemove(key);
            doc.put(app.gpa, key, .{ .string = v }) catch return app.fail("out of memory");
            const text = std.json.Stringify.valueAlloc(app.gpa, std.json.Value{ .object = doc }, .{}) catch return app.fail("out of memory");
            const dir = std.fs.path.dirname(path) orelse ".";
            cwd.createDirPath(app.io, dir) catch |e| return app.fail(@errorName(e));
            const created = app.createBeside(path, ".tmp") catch |e| return app.fail(@errorName(e));
            var wbuf: [4096]u8 = undefined;
            var fw: Io.File.Writer = .init(created.file, app.io, &wbuf);
            fw.interface.writeAll(text) catch |e| {
                created.file.close(app.io);
                cwd.deleteFile(app.io, created.name) catch {};
                return app.fail(@errorName(e));
            };
            fw.interface.flush() catch |e| {
                created.file.close(app.io);
                cwd.deleteFile(app.io, created.name) catch {};
                return app.fail(@errorName(e));
            };
            created.file.close(app.io);
            Io.Dir.rename(cwd, created.name, cwd, path, app.io) catch |e| {
                cwd.deleteFile(app.io, created.name) catch {};
                return app.fail(@errorName(e));
            };
            return 0;
        }
        const v = doc.get(key) orelse return app.fail("not set");
        const s = std.json.Stringify.valueAlloc(app.gpa, v, .{}) catch return app.fail("out of memory");
        app.out(s);
        app.out("\n");
        return 0;
    }

    fn run(app: App, argv: []const []const u8) u8 {
        const act: posix.Sigaction = .{ .handler = .{ .handler = onSignal }, .mask = posix.sigemptyset(), .flags = 0 };
        posix.sigaction(.INT, &act, null);
        posix.sigaction(.TERM, &act, null);
        var child = std.process.spawn(app.io, .{ .argv = argv, .pgid = 0 }) catch |e| return app.fail(@errorName(e));
        child_pgid.store(@intCast(child.id.?), .seq_cst);
        const sig = got_signal.load(.seq_cst);
        if (sig != 0) posix.kill(-child_pgid.load(.seq_cst), .TERM) catch {};
        const term = child.wait(app.io) catch |e| return app.fail(@errorName(e));
        const after = got_signal.load(.seq_cst);
        if (after != 0) return @intCast(128 + after);
        return switch (term) {
            .exited => |c| c,
            .signal => |s| @intCast(128 + @intFromEnum(s)),
            else => 1,
        };
    }
};

fn bad(app: App) u8 {
    var buf: [512]u8 = undefined;
    var w: Io.File.Writer = .init(.stderr(), app.io, &buf);
    w.interface.writeAll(usage) catch {};
    w.interface.flush() catch {};
    return 2;
}

fn realMain(init: std.process.Init) u8 {
    const arena = init.arena.allocator();
    const args = init.minimal.args.toSlice(arena) catch return 1;
    var app: App = .{ .io = init.io, .gpa = arena, .json = false };
    var words: std.ArrayList([]const u8) = .empty;
    var token: ?[]const u8 = null;
    var output: ?[]const u8 = null;
    var command: []const []const u8 = &.{};
    var i: usize = 1;
    while (i < args.len) : (i += 1) {
        const a = args[i];
        if (std.mem.eql(u8, a, "--")) {
            command = args[i + 1 ..];
            break;
        } else if (std.mem.eql(u8, a, "--json")) {
            app.json = true;
        } else if (std.mem.eql(u8, a, "-V") or std.mem.eql(u8, a, "--version")) {
            app.out("relman-min 0.1.0\n");
            return 0;
        } else if (std.mem.eql(u8, a, "-h") or std.mem.eql(u8, a, "--help")) {
            app.out(usage);
            return 0;
        } else if ((std.mem.eql(u8, a, "--token") or std.mem.eql(u8, a, "-o")) and i + 1 < args.len) {
            if (a[1] == '-') token = args[i + 1] else output = args[i + 1];
            i += 1;
        } else if (a.len > 0 and a[0] == '-') {
            return bad(app);
        } else {
            words.append(arena, a) catch return 1;
        }
    }
    const w = words.items;
    if (w.len == 0) return bad(app);
    if (std.mem.eql(u8, w[0], "api") and w.len == 2) return app.api(w[1], token orelse init.environ_map.get("RELMAN_TOKEN"));
    if (std.mem.eql(u8, w[0], "download") and w.len == 2 and output != null) return app.download(w[1], output.?);
    if (std.mem.eql(u8, w[0], "config") and (w.len == 2 or w.len == 3)) return app.config(init.environ_map, w[1], if (w.len == 3) w[2] else null);
    if (std.mem.eql(u8, w[0], "run") and w.len == 1 and command.len > 0) return app.run(command);
    return bad(app);
}

pub fn main(init: std.process.Init) u8 {
    return realMain(init);
}
