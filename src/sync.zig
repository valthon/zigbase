//! Collection sync preflight. Eligibility never grants permission to read or write.
const std = @import("std");
const schema = @import("schema.zig");
const parser = @import("query/parser.zig");
const enabled = @import("build_options").sync;

pub const Enrollment = struct {
    name: []const u8,
    writable: []const []const u8,
};

pub const Config = struct {
    collections: []const Enrollment,
    max_entries: u32,
    retention_seconds: u32,
    max_entries_per_principal: ?u32 = null,
};

pub fn resolve(comptime cfg: anytype) if (enabled) ?Config else void {
    if (!@hasField(@TypeOf(cfg), "sync")) return if (enabled) null else {};
    if (!enabled) @compileError(".sync requires -Dsync=true");
    if (@hasField(@TypeOf(cfg), "hooks")) @compileError("sync does not support record hooks");
    const config: Config = cfg.sync;
    if (config.max_entries == 0 or config.max_entries > 1_000_000 or config.retention_seconds == 0 or config.retention_seconds > 31_536_000)
        @compileError("sync requires positive receipt capacity and retention within ledger limits");
    if (config.max_entries_per_principal) |cap| {
        if (cap == 0 or cap > config.max_entries) @compileError("sync principal limit must be within total capacity");
    }
    if (config.collections.len == 0 or config.collections.len > 64) @compileError("sync requires 1..64 collections");
    @setEvalBranchQuota(2_000_000);
    for (config.collections, 0..) |entry, i| {
        if (!schema.isValidIdentifier(entry.name)) @compileError("invalid sync collection name");
        for (config.collections[0..i]) |prior| if (std.ascii.eqlIgnoreCase(entry.name, prior.name)) @compileError("duplicate sync collection: " ++ entry.name);
        if (entry.writable.len == 0) @compileError("sync requires explicit writable fields");
        for (entry.writable, 0..) |name, j| {
            if (!schema.isValidIdentifier(name) or schema.isSystemFieldName(name)) @compileError("invalid writable sync field: " ++ name);
            for (entry.writable[0..j]) |prior| if (std.ascii.eqlIgnoreCase(name, prior)) @compileError("duplicate writable sync field: " ++ name);
        }
    }
    return config;
}

fn scalar(field: schema.Field) bool {
    return switch (field.options) {
        .text, .editor, .number, .date, .email, .url, .bool => true,
        .select => |sel| sel.maxSelect == 1,
        .relation, .file, .autodate, .json => false,
    };
}

const Dependencies = struct {
    col: schema.Collection,
    entry: Enrollment,
    update: bool,
    tenant: bool,

    fn operand(self: Dependencies, value: parser.Operand) bool {
        switch (value) {
            .str, .num, .boolean, .nul => return true,
            .placeholder, .list_macro => return false,
            .list => |items| {
                for (items) |item| if (!self.operand(item)) return false;
                return true;
            },
            .path => |path| {
                for ([_][]const u8{ "id", "created", "updated", "@request.auth.id", "@request.auth.collection", "@request.method" }) |allowed|
                    if (std.mem.eql(u8, path, allowed)) return true;
                if (std.mem.eql(u8, path, "@request.account.id") or std.mem.eql(u8, path, "@request.account.role")) return self.tenant;
                const data = "@request.data.";
                if (std.mem.startsWith(u8, path, data)) {
                    if (!self.update) return false;
                    for (self.entry.writable) |name| if (std.mem.eql(u8, name, path[data.len..])) return true;
                    return false;
                }
                const field = schema.fieldByName(self.col, path) orelse return false;
                return scalar(field) or field.fieldType() == .autodate;
            },
        }
    }

    fn supported(self: Dependencies, node: *const parser.Node) bool {
        return switch (node.*) {
            .logic => |logic| self.supported(logic.l) and self.supported(logic.r),
            .cmp => |cmp| self.operand(cmp.lhs) and self.operand(cmp.rhs),
        };
    }

    fn check(self: Dependencies, allocator: std.mem.Allocator, rule: ?[]const u8) !void {
        const text = rule orelse return error.SyncLockedRule;
        if (text.len == 0) return error.SyncLockedRule;
        if (@import("rules.zig").isPublic(text)) return;
        var scratch = std.heap.ArenaAllocator.init(allocator);
        defer scratch.deinit();
        const tokens = try @import("query/lexer.zig").lex(scratch.allocator(), text);
        // Bound the left-deep AND/OR tree as well as the parser's nesting limit.
        if (tokens.len > 512) return error.SyncRuleTooComplex;
        const tree = try parser.parse(scratch.allocator(), tokens);
        if (!self.supported(tree)) return error.SyncUnsupportedRule;
    }
};

fn checkCollection(allocator: std.mem.Allocator, col: schema.Collection, entry: Enrollment, tenancy: bool) !void {
    if (col.type != .base or col.system or col.options.ttl_field != null or col.options.abilities != null) return error.SyncUnsupportedCollection;
    const tenant = col.options.tenant_field;
    if (tenant != null and !tenancy) return error.SyncTenancyRequired;
    for (col.fields) |field| {
        if (field.hidden or field.encrypted or field.fieldType() == .file) return error.SyncUnsupportedField;
    }
    for (entry.writable) |name| {
        const field = schema.fieldByName(col, name) orelse return error.SyncUnknownField;
        if (!scalar(field) or std.mem.eql(u8, name, tenant orelse "")) return error.SyncReadOnlyField;
    }
    var deps = Dependencies{ .col = col, .entry = entry, .update = false, .tenant = tenant != null };
    try deps.check(allocator, col.listRule);
    try deps.check(allocator, col.viewRule);
    deps.update = true;
    try deps.check(allocator, col.updateRule);
}

/// Returns the validated live definition, owned by the caller.
pub fn checkLive(allocator: std.mem.Allocator, conn: *@import("db.zig").Db, entry: Enrollment, tenancy: bool) !schema.Collection {
    const col = try @import("collections.zig").getByName(allocator, conn, entry.name) orelse return error.SyncUnknownCollection;
    errdefer col.deinit(allocator);
    try checkCollection(allocator, col, entry, tenancy);
    return col;
}

/// Validate and install the entire allowlist atomically after provisioning.
pub fn initialize(allocator: std.mem.Allocator, io: std.Io, w: *@import("db.zig").Db, config: Config, tenancy: bool) !void {
    try w.beginImmediate();
    errdefer w.rollback() catch |err| std.log.err("sync startup rollback failed ({s})", .{@errorName(err)});
    try @import("collection_rename_indexes.zig").rejectTemporaryRelations(w);
    if (@import("db.zig").dbDialect(w).kind == .sqlite) {
        var fk = try w.prepare("PRAGMA foreign_keys;");
        defer fk.finalize();
        if (!try fk.step() or fk.columnInt(0) != 1) return error.SyncForeignKeysRequired;
    }
    try @import("schema_gen.zig").lock(w);
    for (config.collections) |entry| {
        errdefer std.log.warn("sync enrollment failed for collection '{s}'", .{entry.name});
        const col = try checkLive(allocator, w, entry, tenancy);
        defer col.deinit(allocator);
        try @import("sync_revisions.zig").ensure(allocator, w, col);
    }
    try @import("sync_receipts.zig").initialize(io, w);
    try w.commit();
}

const task = Enrollment{ .name = "tasks", .writable = &.{"title"} };
const fields = [_]schema.Field{
    .{ .id = "f1", .name = "title", .options = .{ .text = .{} } },
    .{ .id = "f2", .name = "account", .options = .{ .text = .{} } },
};
const definition = schema.Collection{
    .name = "tasks",
    .id = "",
    .fields = &fields,
    .listRule = "@request.auth.id != ''",
    .viewRule = "@public",
    .updateRule = "@request.method = 'PATCH' && @request.data.title != ''",
};

test "sync checks both branches and list operands, never interpreting quoted literals as macros" {
    const a = std.testing.allocator;
    var col = definition;
    col.listRule = "title in ('@request.auth.secret', 'a') || id = @request.auth.id";
    try checkCollection(a, col, task, false);
    for ([_][]const u8{ "title = 'a' || account.owner = @request.auth.id", "title in ('ok', @request.auth.role)", "account in @request.account.ids", "title = @request.data.title", "title = ?", "title = @request.account.role", "missing = 0" }) |rule| {
        col.listRule = rule;
        try std.testing.expectError(error.SyncUnsupportedRule, checkCollection(a, col, task, false));
    }
    col.listRule = "";
    try std.testing.expectError(error.SyncLockedRule, checkCollection(a, col, task, false));
    col.listRule = null;
    try std.testing.expectError(error.SyncLockedRule, checkCollection(a, col, task, false));
}

test "sync refuses unsupported features and tenant changes" {
    const a = std.testing.allocator;
    var col = definition;
    col.options.tenant_field = "account";
    col.viewRule = "account = @request.account.id && @request.account.role = 'editor'";
    try std.testing.expectError(error.SyncTenancyRequired, checkCollection(a, col, task, false));
    try checkCollection(a, col, task, true);
    try std.testing.expectError(error.SyncReadOnlyField, checkCollection(a, col, .{ .name = "tasks", .writable = &.{"account"} }, true));
    col.options.abilities = .{};
    try std.testing.expectError(error.SyncUnsupportedCollection, checkCollection(a, col, task, true));
    col = definition;
    var changed = fields;
    col.fields = &changed;
    changed[1].hidden = true;
    try std.testing.expectError(error.SyncUnsupportedField, checkCollection(a, col, task, false));
    changed[1] = fields[1];
    changed[0].options = .{ .json = .{} };
    try std.testing.expectError(error.SyncReadOnlyField, checkCollection(a, col, task, false));
}

test "sync rechecks persisted rules after a runtime edit" {
    var d = try @import("db.zig").Db.openMemory();
    defer d.close();
    try checkPersistedRules(&d);
}

test "pg sync rechecks persisted rules after a runtime edit" {
    if (comptime !@import("build_options").postgres) return error.SkipZigTest;
    const url = std.testing.environ.getPosix("ZIGBASE_PG_TEST_URL") orelse return error.SkipZigTest;
    const a = std.testing.allocator;
    var d = try @import("db.zig").Db.openPostgres(a, std.testing.io, url);
    defer d.close();
    const suffix = try @import("crypto.zig").genToken(std.testing.io, a, 12);
    defer a.free(suffix);
    const create = try a.printSentinel("CREATE SCHEMA sync_{s};", .{suffix}, 0);
    defer a.free(create);
    const drop = try a.printSentinel("DROP SCHEMA sync_{s} CASCADE;", .{suffix}, 0);
    defer a.free(drop);
    const use = try a.printSentinel("SET search_path TO sync_{s};", .{suffix}, 0);
    defer a.free(use);
    try d.exec(create);
    defer d.exec(drop) catch |err| std.log.err("sync fixture cleanup failed ({s})", .{@errorName(err)});
    try d.exec(use);
    try checkPersistedRules(&d);
}

fn checkPersistedRules(d: *@import("db.zig").Db) !void {
    const a = std.testing.allocator;
    const collections = @import("collections.zig");
    try @import("migrations.zig").run(d);
    try std.testing.expectError(error.SyncUnknownCollection, checkLive(a, d, task, false));
    const created = try collections.create(a, std.testing.io, d, definition);
    defer created.deinit(a);
    (try checkLive(a, d, task, false)).deinit(a);
    var rules = collections.Rules.from(created);
    rules.update = "title = @request.auth.secret";
    try collections.updateRules(a, d, created.id, rules);
    try std.testing.expectError(error.SyncUnsupportedRule, checkLive(a, d, task, false));
}

test "sync enrollment validates provisioned collections without registering a sync API" {
    if (comptime !enabled) return error.SkipZigTest;
    const TestApp = @import("framework.zig").App(.{
        .sync = Config{ .collections = &.{task}, .max_entries = 20, .retention_seconds = 60 },
        .collections = .{ .tasks = .{ .fields = .{.{ .name = "title", .type = .text }}, .rules = .{ .list = "@public", .view = "@public", .update = "@request.auth.id != ''" } } },
    });
    var t = try @import("testing.zig").start(TestApp, .{});
    defer t.deinit();
    const response = try t.request(.GET, "/api/sync/v1/collections/tasks", .{});
    try std.testing.expectEqual(@as(u16, 404), response.status);
}
