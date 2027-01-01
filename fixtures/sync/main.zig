const std = @import("std");
const zb = @import("zigbase");

pub fn main(init: std.process.Init) !void {
    return zb.App(.{
        .tenancy = .{ .enabled = true, .auth_collection = "users" },
        .sync = zb.SyncConfig{
            .collections = &.{ .{ .name = "tasks", .writable = &.{"title"} }, .{ .name = "notes", .writable = &.{"title"} } },
            .max_entries = 4096,
            .retention_seconds = 3600,
        },
        .collections = .{
            .notes = .{
                .fields = .{ .{ .name = "title", .type = .text }, .{ .name = "account", .type = .text } },
                .tenant_field = "account",
                .rules = .{ .list = "@public", .view = "@public", .update = "@request.account.role = 'editor'" },
            },
            .tasks = .{
                .fields = .{.{ .name = "title", .type = .text }},
                .rules = .{ .list = "title != 'unlisted'", .view = "title != 'hidden' && @request.method = 'GET'", .update = "@request.auth.id != '' && @request.method = 'PATCH'" },
            },
        },
    }).runCli(init);
}
