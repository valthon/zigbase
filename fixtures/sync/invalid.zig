const zb = @import("zigbase");
pub fn main() void {
    _ = zb.App(.{ .sync = zb.SyncConfig{
        .collections = &.{.{ .name = "tasks", .writable = &.{"title"} }},
        .max_entries = 0,
        .retention_seconds = 60,
    } }).Opts;
}
