const std = @import("std");
const zb = @import("zigbase");

extern "c" fn _Exit(status: c_int) noreturn;

var crash_at: ?[]const u8 = null;

// Exit without unwinding the writer, sending a response or running shutdown hooks.
pub fn syncFixtureCommitBoundary(point: []const u8) void {
    if (crash_at) |selected| {
        if (std.mem.eql(u8, selected, point)) _Exit(86);
    }
}

pub fn main(init: std.process.Init) !void {
    crash_at = init.environ_map.get("SYNC_FIXTURE_CRASH");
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
