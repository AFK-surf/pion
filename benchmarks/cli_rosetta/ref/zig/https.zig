const std = @import("std");
pub fn main(init: std.process.Init) !void {
    var client: std.http.Client = .{ .allocator = init.gpa, .io = init.io };
    defer client.deinit();
    const r = try client.fetch(.{ .location = .{ .url = "https://example.com/" } });
    var buf: [64]u8 = undefined;
    var w: std.Io.File.Writer = .init(.stdout(), init.io, &buf);
    try w.interface.print("hello {d}\n", .{@intFromEnum(r.status)});
    try w.interface.flush();
}
