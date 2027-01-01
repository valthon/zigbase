const std = @import("std");
const zb = @import("zigbase");

pub fn main(init: std.process.Init) !void {
    return zb.App(.{
        .sync = zb.SyncConfig{
            .collections = &.{.{ .name = "tasks", .writable = &.{"title"} }},
            .max_entries = 4096,
            .retention_seconds = 3600,
        },
        .collections = .{ .tasks = .{
            .fields = .{.{ .name = "title", .type = .text }},
            .rules = .{ .list = "@request.auth.id != ''", .view = "@request.auth.id != ''", .update = "@request.auth.id != ''" },
        } },
    }).runCli(init);
}
