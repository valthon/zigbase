//! Database-only conditional updates. The HTTP layer supplies trusted authorization
//! and validation callbacks. A window authenticates a scope, never a permission.
const std = @import("std");
const db = @import("db.zig");
const schema = @import("schema.zig");
const generation = @import("schema_gen.zig");
const clock = @import("clock.zig");
const ledger = @import("idempotency.zig");
const sync = @import("sync.zig");
const revisions = @import("sync_revisions.zig");
const tokens = @import("realtime/durable.zig");
const Allocator = std.mem.Allocator;

const State = struct { key: [32]u8, floor: i64 };

// Never resolve a temporary view/table or a later PostgreSQL search_path entry.
fn exists(w: *db.Db) !bool {
    if (db.dbBackend(w) == .postgres) {
        var q = try w.prepare("SELECT n.nspname=current_schema() AND c.relpersistence='p' AND c.relkind='r' FROM pg_catalog.pg_class c JOIN pg_catalog.pg_namespace n ON n.oid=c.relnamespace WHERE c.oid=pg_catalog.to_regclass('_sync_receipt_state');");
        defer q.finalize();
        if (!try q.step()) return false;
        if (!std.mem.eql(u8, q.columnText(0), "t")) return error.InvalidSyncState;
        return true;
    }
    var q = try w.prepare("PRAGMA table_list;");
    defer q.finalize();
    var found = false;
    while (try q.step()) {
        if (!std.ascii.eqlIgnoreCase(q.columnText(1), "_sync_receipt_state")) continue;
        if (!std.mem.eql(u8, q.columnText(0), "main") or !std.mem.eql(u8, q.columnText(2), "table")) return error.InvalidSyncState;
        found = true;
    }
    return found;
}

fn state(w: *db.Db, lock: bool) !State {
    if (!try exists(w)) return error.InvalidSyncState;
    var s = try w.prepare(if (lock and db.dbBackend(w) == .postgres)
        "SELECT secret, floor FROM _sync_receipt_state WHERE id=1 FOR UPDATE;"
    else
        "SELECT secret, floor FROM _sync_receipt_state WHERE id=1;");
    defer s.finalize();
    if (!try s.step() or s.columnText(0).len != 64 or s.isNull(1) or s.columnInt(1) < 0) return error.InvalidSyncState;
    var key: [32]u8 = undefined;
    _ = std.fmt.hexToBytes(&key, s.columnText(0)) catch return error.InvalidSyncState;
    return .{ .key = key, .floor = s.columnInt(1) };
}

fn writeKey(io: std.Io, w: *db.Db, create: bool) !void {
    const pg = db.dbBackend(w) == .postgres;
    var s = try w.prepare(if (create)
        (if (pg) "INSERT INTO _sync_receipt_state VALUES(1,$1,0);" else "INSERT INTO _sync_receipt_state VALUES(1,?1,0);")
    else
        (if (pg) "UPDATE _sync_receipt_state SET secret=$1 WHERE id=1;" else "UPDATE _sync_receipt_state SET secret=?1 WHERE id=1;"));
    defer s.finalize();
    var key: [32]u8 = undefined;
    io.random(&key);
    const hex = std.fmt.bytesToHex(key, .lower);
    try s.bindText(1, &hex);
    _ = try s.step();
}

/// Runs under the caller's schema lock in the enrollment transaction.
pub fn initialize(io: std.Io, w: *db.Db) !void {
    if (!w.inTransaction()) return error.SyncRequiresTransaction;
    if (!try exists(w)) {
        try ledger.ensureLedger(w);
        try w.exec("CREATE TABLE _sync_receipt_state (id INTEGER PRIMARY KEY CHECK(id=1), secret TEXT NOT NULL CHECK(length(secret)=64), floor BIGINT NOT NULL CHECK(floor>=0));");
        if (!try exists(w)) return error.InvalidSyncState;
        try writeKey(io, w, true);
    }
    _ = try state(w, false);
    if (!try ledger.ledgerExists(w)) return error.InvalidReceiptLedger;
}

/// A restored deployment must invalidate old windows before resuming traffic.
/// Preserve both receipts and the time floor.
pub fn rotate(io: std.Io, w: *db.Db) !void {
    if (!w.inTransaction()) return error.SyncRequiresTransaction;
    try generation.lock(w);
    _ = try state(w, true);
    try writeKey(io, w, false);
}

pub const Scope = struct {
    principal: ledger.Principal,
    account: []const u8,
    collection_id: []const u8,

    fn binding(self: Scope, gen: i64, retention: u32) ![64]u8 {
        if (gen < 0 or self.account.len > 128) return error.InvalidScope;
        for ([_][]const u8{ self.principal.collection, self.principal.record, self.collection_id }) |value|
            if (value.len == 0 or value.len > 128) return error.InvalidScope;
        var metadata: [12]u8 = undefined;
        std.mem.writeInt(i64, metadata[0..8], gen, .big);
        std.mem.writeInt(u32, metadata[8..12], retention, .big);
        var result: [64]u8 = undefined;
        ledger.hashParts(&result, &.{ "zigbase-sync-window-v1", self.principal.collection, self.principal.record, self.account, self.collection_id, &metadata });
        return result;
    }
};

/// Stable for unchanged rows, including across pulls with different windows.
/// Bind the opaque random revision to this deployment, scope and record.
pub const Versions = struct {
    const Mac = std.crypto.auth.hmac.sha2.HmacSha256;
    key: [32]u8,
    scope: [64]u8,
    generation_id: i64,

    pub fn init(w: *db.Db, scope: Scope, retention: u32) !Versions {
        const gen = try generation.read(w);
        const stored = try state(w, false);
        var key: [32]u8 = undefined;
        Mac.create(&key, "zigbase-sync-version-v1", &stored.key);
        var partition: [32]u8 = undefined;
        Mac.create(&partition, &try scope.binding(gen, retention), &key);
        return .{ .key = key, .scope = std.fmt.bytesToHex(partition, .lower), .generation_id = gen };
    }

    pub fn encode(self: Versions, id: []const u8, revision: [32]u8) [96]u8 {
        var input: [64]u8 = undefined;
        ledger.hashParts(&input, &.{ "row", &self.scope, id, &revision });
        var tag: [32]u8 = undefined;
        Mac.create(&tag, &input, &self.key);
        return revision ++ std.fmt.bytesToHex(tag, .lower);
    }

    pub fn decode(self: Versions, id: []const u8, token: []const u8) ![32]u8 {
        if (token.len != 96) return error.InvalidWindow;
        const revision = token[0..32].*;
        if (!@import("crypto.zig").timingSafeEql(token, &self.encode(id, revision))) return error.InvalidWindow;
        return revision;
    }
};

pub const Operation = struct {
    scope: Scope,
    record_id: []const u8,
    mutation_id: []const u8,
    base: [32]u8,
    window: []const u8,
    body: []const u8,
};

/// All callbacks run on the supplied writer. No commit, nested transaction or
/// external effects. Authenticate must lock and verify the current principal,
/// session and membership against the scope. Check applies list/view/update
/// policy to the locked row before lookup and again after a successful update.
pub const Callbacks = struct {
    context: *anyopaque,
    authenticate: *const fn (*db.Db, *anyopaque, Scope) anyerror!void,
    check: *const fn (*db.Db, *anyopaque, schema.Collection, Operation) anyerror!void,
    update: *const fn (*db.Db, *anyopaque, schema.Collection, Operation) anyerror!void,
};

pub const Outcome = enum(u8) { committed = 'C', stale = 'S' };
pub const Result = struct {
    outcome: Outcome,
    replayed: bool,
};

fn nowAtLeast(w: *db.Db, floor: i64, retention: u32) !i64 {
    const now = @max(floor, try clock.sqlNowUnix(w));
    if (now < 0 or now > std.math.maxInt(i64) - @as(i64, retention)) return error.InvalidTime;
    return now;
}

pub fn Engine(comptime config: sync.Config) type {
    const retention = config.retention_seconds;
    return struct {
        /// Caller owns the returned window. Issue in the authorized pull snapshot.
        pub fn issue(a: Allocator, io: std.Io, w: *db.Db, scope: Scope) ![]u8 {
            if (!w.inTransaction()) return error.SyncRequiresTransaction;
            const stored = try state(w, false);
            const binding = try scope.binding(try generation.read(w), retention);
            const now = try nowAtLeast(w, stored.floor, retention);
            return tokens.seal(1, a, io, stored.key, &binding, .{@intCast(now + retention)});
        }

        const Attempt = struct {
            allocator: Allocator,
            io: std.Io,
            op: Operation,
            hooks: Callbacks,
            entry: sync.Enrollment,
            tenancy: bool,
            col: ?schema.Collection = null,
            current: [32]u8 = undefined,

            fn from(ctx: *anyopaque) *Attempt {
                return @ptrCast(@alignCast(ctx));
            }

            fn authorize(w: *db.Db, ctx: *anyopaque) !void {
                const self = from(ctx);
                // Bound lock waits on the shared writer, including schema and
                // authorization rows. Commit or rollback restores the pool setting.
                if (db.dbBackend(w) == .postgres) try w.exec("SET LOCAL statement_timeout = '5s';");
                try generation.lock(w);
                const op = self.op;
                self.col = try sync.checkLive(self.allocator, w, self.entry, self.tenancy);
                const col = self.col.?;
                if (!std.mem.eql(u8, col.id, op.scope.collection_id)) return error.InvalidWindow;
                if (col.options.tenant_field != null and op.scope.account.len == 0) return error.Unauthorized;
                try self.hooks.authenticate(w, self.hooks.context, op.scope);
                try @import("api/records.zig").lockRecord(self.allocator, w, col, op.record_id);
                try self.hooks.check(w, self.hooks.context, col, op);
                self.current = try revisions.read(self.allocator, w, col, op.record_id) orelse return error.NotFound;
            }

            fn admit(w: *db.Db, ctx: *anyopaque) !ledger.Admission {
                const self = from(ctx);
                const stored = try state(w, true);
                const binding = try self.op.scope.binding(try generation.read(w), retention);
                const words = tokens.open(1, stored.key, &binding, self.op.window) catch return error.InvalidWindow;
                const deadline = std.math.cast(i64, words[0]) orelse return error.InvalidWindow;
                const now = try nowAtLeast(w, stored.floor, retention);
                if (now > stored.floor) {
                    var s = try w.prepare(if (db.dbBackend(w) == .postgres) "UPDATE _sync_receipt_state SET floor=$1 WHERE id=1;" else "UPDATE _sync_receipt_state SET floor=?1 WHERE id=1;");
                    defer s.finalize();
                    try s.bindInt(1, now);
                    _ = try s.step();
                }
                return .{ .now = now, .deadline = deadline };
            }

            fn mutate(w: *db.Db, ctx: *anyopaque, out: []u8) !usize {
                const self = from(ctx);
                const col = self.col.?;
                const op = self.op;
                const current = self.current;
                if (!std.mem.eql(u8, &current, &op.base)) {
                    out[0] = @backingInt(Outcome.stale);
                    return 1;
                }
                try self.hooks.update(w, self.hooks.context, col, op);
                try self.hooks.check(w, self.hooks.context, col, op);
                const after = try revisions.read(self.allocator, w, col, op.record_id) orelse return error.NotFound;
                if (std.mem.eql(u8, &after, &current)) return error.MissingRevisionChange;
                if (comptime @import("build_options").durable_realtime)
                    try tokens.capture(self.allocator, self.io, w, col, .update, op.record_id, null);
                out[0] = @backingInt(Outcome.committed);
                return 1;
            }
        };

        pub fn execute(a: Allocator, io: std.Io, w: *db.Db, collection: []const u8, tenancy: bool, op: Operation, hooks: Callbacks) !Result {
            if (!@import("records.zig").isPlausibleRecordId(op.record_id) or op.window.len > 256 or op.scope.account.len > 128 or op.scope.collection_id.len > 128) return error.InvalidScope;
            if (op.body.len > 65536) return error.PayloadTooLarge;
            const entry = for (config.collections) |e| {
                if (std.mem.eql(u8, e.name, collection)) break e;
            } else return error.SyncUnknownCollection;
            var attempt = Attempt{ .allocator = a, .io = io, .op = op, .hooks = hooks, .entry = entry, .tenancy = tenancy };
            defer if (attempt.col) |col| col.deinit(a);
            var target: [64]u8 = undefined;
            ledger.hashParts(&target, &.{ "PATCH", op.scope.account, op.scope.collection_id, op.record_id });
            var payload: [64]u8 = undefined;
            ledger.hashParts(&payload, &.{ &op.base, op.window, op.body });
            const receipt = try ledger.syncExecute(config.max_entries, retention, a, w, .{
                .principal = op.scope.principal,
                .operation = &target,
                .key = op.mutation_id,
                .payload = &payload,
                .now = 0,
            }, .{
                .callbacks = .{ .context = &attempt, .authorize = Attempt.authorize, .mutate = Attempt.mutate },
                .admit = Attempt.admit,
                .principal_limit = config.max_entries_per_principal orelse @min(128, config.max_entries),
            });
            defer receipt.deinit(a);
            if (receipt.len != 1) return error.InvalidReceipt;
            const outcome: Outcome = switch (receipt.body()[0]) {
                'C' => .committed,
                'S' => .stale,
                else => return error.InvalidReceipt,
            };
            return .{ .outcome = outcome, .replayed = receipt.replayed };
        }
    };
}

const config_test = sync.Config{
    .collections = &.{.{ .name = "tasks", .writable = &.{"title"} }},
    .max_entries = 3,
    .max_entries_per_principal = 2,
    .retention_seconds = 10,
};
const TestEngine = Engine(config_test);

const Fixture = struct {
    active: bool = true,
    calls: usize = 0,
    fail: bool = false,
    late: bool = false,
    contender: ?*db.Db = null,

    fn auth(_: *db.Db, ctx: *anyopaque, _: Scope) !void {
        const self: *Fixture = @ptrCast(@alignCast(ctx));
        if (!self.active) return error.Unauthorized;
    }
    fn check(w: *db.Db, ctx: *anyopaque, col: schema.Collection, op: Operation) !void {
        const self: *Fixture = @ptrCast(@alignCast(ctx));
        const policy = @import("policy.zig");
        inline for (.{ .list, .view, .update }) |action| {
            if (!try policy.authorizes(std.testing.allocator, w, col, action, op.record_id, &.{})) return error.Forbidden;
        }
        if (self.late) clock.setForTest(1010);
    }
    fn update(w: *db.Db, ctx: *anyopaque, _: schema.Collection, op: Operation) !void {
        const self: *Fixture = @ptrCast(@alignCast(ctx));
        self.calls += 1;
        const patch = try std.json.parseFromSlice(struct { title: []const u8 }, std.testing.allocator, op.body, .{});
        defer patch.deinit();
        var s = try w.prepare(if (db.dbBackend(w) == .postgres) "UPDATE tasks SET title=$1 WHERE id=$2;" else "UPDATE tasks SET title=?1 WHERE id=?2;");
        defer s.finalize();
        try s.bindText(1, patch.value.title);
        try s.bindText(2, op.record_id);
        _ = try s.step();
        if (self.fail) return error.AbortMutation;
        if (self.contender) |other| {
            self.contender = null;
            const busy = if (db.dbBackend(w) == .postgres) error.IdempotencyBusy else error.ExecFailed;
            try std.testing.expectError(busy, self.send(other, op));
        }
    }
    fn send(self: *Fixture, w: *db.Db, op: Operation) anyerror!Result {
        return TestEngine.execute(std.testing.allocator, std.testing.io, w, "tasks", false, op, .{ .context = self, .authenticate = auth, .check = check, .update = update });
    }
};

fn issueTest(w: *db.Db, scope: Scope) ![]u8 {
    try w.begin();
    errdefer w.rollback() catch |err| std.log.err("pull rollback: {s}", .{@errorName(err)});
    const token = try TestEngine.issue(std.testing.allocator, std.testing.io, w, scope);
    errdefer std.testing.allocator.free(token);
    try w.commit();
    return token;
}

fn countRows(w: *db.Db, comptime table: []const u8) !i64 {
    var s = try w.prepare("SELECT count(*) FROM " ++ table ++ ";");
    defer s.finalize();
    try std.testing.expect(try s.step());
    return s.columnInt(0);
}

fn exercise(w: *db.Db, peer: *db.Db) !void {
    const a = std.testing.allocator;
    const io = std.testing.io;
    const expect = std.testing.expect;
    const equal = std.testing.expectEqual;
    const fails = std.testing.expectError;
    const durable = @import("build_options").durable_realtime;
    const cols = @import("collections.zig");
    if (clock.enabled) clock.setForTest(1000);
    defer clock.resetForTest();
    try @import("migrations.zig").run(w);
    if (durable) try tokens.initialize(a, io, w);
    const col = try cols.create(a, io, w, .{ .name = "tasks", .id = "", .fields = &.{.{ .id = "", .name = "title", .options = .{ .text = .{} } }}, .listRule = "@public", .viewRule = "@public", .updateRule = "title != 'forbidden'" });
    defer col.deinit(a);
    try w.exec("INSERT INTO tasks(id,title) VALUES('t','base');");
    try sync.initialize(a, io, w, config_test, false);
    const scope = Scope{ .principal = .{ .collection = "users", .record = "alice" }, .account = "team", .collection_id = col.id };
    const window = try issueTest(w, scope);
    defer a.free(window);
    const base = (try revisions.read(a, w, col, "t")).?;
    const original = Operation{ .scope = scope, .record_id = "t", .mutation_id = "one", .base = base, .window = window, .body = "{\"title\":\"alice\"}" };
    var fixture = Fixture{};
    var op = original;
    op.scope.account = "elsewhere";
    try fails(error.InvalidWindow, fixture.send(w, op));
    op = original;
    op.scope.principal.record = "bob";
    try fails(error.InvalidWindow, fixture.send(w, op));
    op = original;
    op.scope.principal.collection = "other";
    try fails(error.InvalidWindow, fixture.send(w, op));
    op = original;
    op.scope.collection_id = "other";
    try fails(error.InvalidWindow, fixture.send(w, op));
    op = original;
    op.window = window[0 .. window.len - 1];
    try fails(error.InvalidWindow, fixture.send(w, op));
    try equal(0, fixture.calls);

    op = original;
    op.body = "{\"title\":\"forbidden\"}";
    try fails(error.Forbidden, fixture.send(w, op));
    fixture.fail = true;
    try fails(error.AbortMutation, fixture.send(w, original));
    fixture.fail = false;
    try equal(base, (try revisions.read(a, w, col, "t")).?);
    try equal(0, try countRows(w, "_idempotency_receipts"));
    try equal(0, (try state(w, false)).floor);
    fixture.calls = 0;
    if (db.dbBackend(peer) == .sqlite) try peer.exec("PRAGMA busy_timeout=0;");
    fixture.contender = peer;
    try equal(Result{ .outcome = .committed, .replayed = false }, try fixture.send(w, original));
    try peer.exec("UPDATE tasks SET title='bob' WHERE id='t';");
    const bob = (try revisions.read(a, peer, col, "t")).?;
    try sync.initialize(a, io, peer, config_test, false);
    try equal(Result{ .outcome = .committed, .replayed = true }, try fixture.send(peer, original));
    try equal(bob, (try revisions.read(a, w, col, "t")).?);
    fixture.active = false;
    try fails(error.Unauthorized, fixture.send(peer, original));
    fixture.active = true;
    try peer.exec("UPDATE tasks SET title='forbidden' WHERE id='t';");
    try fails(error.Forbidden, fixture.send(w, original));
    try peer.exec("UPDATE tasks SET title='bob' WHERE id='t';");
    op = original;
    op.base = bob;
    try fails(error.PayloadConflict, fixture.send(w, op));
    op = original;
    op.body = "{ \"title\":\"alice\"}";
    try fails(error.PayloadConflict, fixture.send(w, op));
    const another = try issueTest(peer, scope);
    defer a.free(another);
    op = original;
    op.window = another;
    try fails(error.PayloadConflict, fixture.send(w, op));

    op = original;
    op.mutation_id = "two";
    try equal(Result{ .outcome = .stale, .replayed = false }, try fixture.send(peer, op));
    try peer.exec("UPDATE tasks SET title='base' WHERE id='t';");
    try equal(Result{ .outcome = .stale, .replayed = true }, try fixture.send(w, op));
    op.mutation_id = "three";
    try fails(error.PrincipalCapacityExceeded, fixture.send(w, op));
    op.scope.principal.record = "bob";
    const other = try issueTest(w, op.scope);
    defer a.free(other);
    op.window = other;
    try equal(Outcome.stale, (try fixture.send(w, op)).outcome);
    op.mutation_id = "four";
    try fails(error.CapacityExceeded, fixture.send(w, op));
    try expect((try fixture.send(peer, original)).replayed);
    try equal(1, fixture.calls);
    try equal(3, try countRows(w, "_idempotency_receipts"));
    if (durable) try equal(1, try countRows(w, "_replay_events"));

    if (clock.enabled) {
        clock.setForTest(1009);
        try expect((try fixture.send(w, original)).replayed);
        // Advance during authorization to prove admission samples after lock waits.
        fixture.late = true;
        try fails(error.WindowExpired, fixture.send(peer, original));
        fixture.late = false;
        try equal(1010, (try state(w, false)).floor);
        clock.setForTest(1005);
        try fails(error.WindowExpired, fixture.send(w, original));
        const fresh = try issueTest(w, scope);
        defer a.free(fresh);
        op = original;
        op.window = fresh;
        op.base = (try revisions.read(a, w, col, "t")).?;
        op.mutation_id = "fresh";
        fixture.fail = true;
        try fails(error.AbortMutation, fixture.send(w, op));
        try equal(3, try countRows(w, "_idempotency_receipts"));
        fixture.fail = false;
        try equal(Outcome.committed, (try fixture.send(peer, op)).outcome);
        try equal(1, try countRows(w, "_idempotency_receipts"));
        try fails(error.WindowExpired, fixture.send(w, original));
        if (durable) try equal(2, try countRows(w, "_replay_events"));
    }
    const active = try issueTest(w, scope);
    defer a.free(active);
    op = original;
    op.window = active;
    try w.begin();
    try generation.bump(w);
    try w.commit();
    try fails(error.InvalidWindow, fixture.send(peer, op));
    const after_schema = try issueTest(w, scope);
    defer a.free(after_schema);
    op.window = after_schema;
    const before = try state(w, false);
    try w.begin();
    try rotate(io, w);
    try w.rollback();
    try expect(std.meta.eql(before, try state(peer, false)));
    try w.begin();
    try rotate(io, w);
    try w.commit();
    try fails(error.InvalidWindow, fixture.send(peer, op));
    try equal(before.floor, (try state(peer, false)).floor);
    try w.exec("DROP TABLE _idempotency_receipts;");
    try fails(error.InvalidReceiptLedger, sync.initialize(a, io, w, config_test, false));
}

test "SQLite sync receipts" {
    const a = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try tmp.dir.realPathFileAlloc(std.testing.io, ".", a);
    defer a.free(dir);
    const path = try a.printSentinel("{s}/receipts.db", .{dir}, 0);
    defer a.free(path);
    var w = try db.Db.open(path);
    defer w.close();
    try w.exec("PRAGMA journal_mode=WAL;");
    var peer = try db.Db.open(path);
    defer peer.close();
    try exercise(&w, &peer);
}

test "pg sync receipts" {
    if (comptime !@import("build_options").postgres) return error.SkipZigTest;
    const url = std.testing.environ.getPosix("ZIGBASE_PG_TEST_URL") orelse return error.SkipZigTest;
    const a = std.testing.allocator;
    var w = try db.Db.openPostgres(a, std.testing.io, url);
    defer w.close();
    var peer = try db.Db.openPostgres(a, std.testing.io, url);
    defer peer.close();
    const suffix = try @import("crypto.zig").genToken(std.testing.io, a, 12);
    defer a.free(suffix);
    const create = try a.printSentinel("CREATE SCHEMA receipts_{s};", .{suffix}, 0);
    defer a.free(create);
    const drop = try a.printSentinel("DROP SCHEMA receipts_{s} CASCADE;", .{suffix}, 0);
    defer a.free(drop);
    const use = try a.printSentinel("SET search_path TO receipts_{s};", .{suffix}, 0);
    defer a.free(use);
    try w.exec(create);
    defer w.exec(drop) catch |err| std.log.err("receipt fixture cleanup failed ({s})", .{@errorName(err)});
    try w.exec(use);
    try peer.exec(use);
    try exercise(&w, &peer);
}
