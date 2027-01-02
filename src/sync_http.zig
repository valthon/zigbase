//! Opt-in, whole-snapshot sync for authenticated scalar edits.
const std = @import("std");
const http = @import("http.zig");
const sync = @import("sync.zig");
const revisions = @import("sync_revisions.zig");
const receipts = @import("sync_receipts.zig");
const db = @import("db.zig");
const records = @import("records.zig");
const policy = @import("policy.zig");
const api = @import("api/records.zig");
const ApiError = @import("api/error.zig").ApiError;
const Collection = @import("schema.zig").Collection;
const Context = @import("request.zig").RequestContext;
const Handler = *const fn (*http.RequestCtx) anyerror!http.Response;

const eq = std.mem.eql;

pub fn resolve(comptime cfg: anytype) ?Handler {
    const config = comptime sync.resolve(cfg) orelse return null;
    return Routes(config).dispatch;
}

pub fn handle(ctx: *http.RequestCtx) !http.Response {
    const handler = ctx.app.?.sync_handler orelse return ApiError.notFound().toResponse(ctx.allocator.a);
    var response = handler(ctx) catch |err| try failure(err).toResponse(ctx.allocator.a);
    response.extra_headers = &.{.{ .name = "Cache-Control", .value = "private, no-store" }};
    return response;
}

fn failure(err: anyerror) ApiError {
    return switch (err) {
        error.Unauthorized => ApiError.unauthorized(),
        error.NotFound, error.Forbidden, error.SyncUnknownCollection => ApiError.notFound(),
        error.InvalidWindow, error.WindowExpired => ApiError.gone("Refresh the snapshot and reconcile pending changes."),
        error.PayloadConflict, error.Constraint => ApiError.conflict("Conflicting mutation."),
        error.TooLarge => ApiError.withCode(413, .internal, "Snapshot or mutation exceeds sync limits."),
        error.InvalidScope, error.Validation, error.PayloadTooLarge => ApiError.badRequest("Invalid sync request."),
        else => ApiError.withCode(503, .internal, "Sync unavailable. Retry the same request."),
    };
}

const Identity = struct {
    scope: receipts.Scope,
    context: Context,

    fn read(ctx: *http.RequestCtx, conn: *db.Db, col: Collection, data: ?std.json.Value) !Identity {
        const app = ctx.app.?;
        if (ctx.bearerToken() == null or app.session_store != .epoch) return error.Unauthorized;
        const c = api.buildContext(ctx, conn, data);
        const user = c.auth orelse return error.Unauthorized;
        if (c.is_superuser) return error.Unauthorized;
        if (app.tenancy.enabled and (col.options.tenant_field != null or @import("tenancy/tenancy.zig").requestedAccount(ctx, app) != null)) {
            if (!eq(u8, c.collection, app.tenancy.auth_collection) or c.account_id.len == 0) return error.Unauthorized;
            var n: usize = 0;
            for (c.memberships) |m| {
                if (eq(u8, m.account, c.account_id)) n += 1;
            }
            if (n != 1) return error.Unauthorized;
        } else if (ctx.header("x-account-id") != null) return error.InvalidScope;
        const auth_col = (try @import("collections.zig").getByName(ctx.allocator.a, conn, c.collection)) orelse return error.Unauthorized;
        return .{ .scope = .{ .principal = .{ .collection = auth_col.id, .record = user.object.get("id").?.string }, .account = c.account_id, .collection_id = col.id }, .context = c };
    }
};

fn visible(a: std.mem.Allocator, conn: *db.Db, col: Collection, id: []const u8, context: Context) !bool {
    const get = readContext(context);
    return try policy.authorizes(a, conn, col, .list, id, &get) and try policy.authorizes(a, conn, col, .view, id, &get);
}

fn readContext(context: Context) Context {
    var get = context;
    get.method = "GET";
    get.data = null;
    return get;
}

// Encode the same bounded response for pulls and pre-commit validation.
fn snapshot(a: std.mem.Allocator, io: std.Io, r: *db.Db, col: Collection, context: Context, versions: receipts.Versions, window: []const u8, deadline: i128) ![]const u8 {
    const table = try @import("ddl.zig").quoteIdent(a, col.name);
    // Preserve the collection-wide work ceiling before applying visibility.
    {
        var count = try r.prepare(try a.printSentinel("SELECT count(*) FROM (SELECT 1 FROM {s} LIMIT 2001) AS candidates;", .{table}, 0));
        defer count.finalize();
        if (!try count.step() or count.columnInt(0) > 2000) return error.TooLarge;
    }
    const dialect = db.dbDialect(r);
    const allow = records.Guard{ .where_sql = dialect.constTrue() };
    const list = try policy.compilePredicate(a, r, col, .list, &context) orelse allow;
    const get = try policy.compilePredicate(a, r, col, .view, &context) orelse allow;
    if (list.joins.len != 0 or get.joins.len != 0) return error.SyncUnsupportedRule;
    // The PostgreSQL driver buffers the entire result. Bound the number
    // of records per exchange, within the caller’s transaction.
    // Resume on the immutable PK so later batches never rescan an offset.
    const sql = try a.printSentinel("SELECT {s},{s} FROM {s} WHERE ({s}) AND ({s}) AND (? = 0 OR id > ?) ORDER BY id LIMIT 16;", .{
        try records.columnList(a, col), try revisions.projection(a, r, col), table, list.where_sql, get.where_sql,
    }, 0);
    var batch = try r.prepare(try @import("sql/param_sink.zig").renumberZ(a, dialect, sql));
    defer batch.finalize();
    const cursor = try records.bindParams(&batch, get.params, try records.bindParams(&batch, list.params, 1));

    var out = std.Io.Writer.fixed(try a.alloc(u8, 1024 * 1024));
    var json: std.json.Stringify = .{ .writer = &out };
    try json.beginObject();
    try json.objectField("scope");
    try json.write(&versions.scope);
    try json.objectField("generation");
    try json.write(versions.generation_id);
    try json.objectField("window");
    try json.write(window);
    try json.objectField("rows");
    try json.beginArray();
    // Only this fixed per-row allocator maps exhaustion to a size error.
    var scratch = std.heap.FixedBufferAllocator.init(try a.alloc(u8, 1024 * 1024));
    var last_id: []const u8 = "";
    var rows: usize = 0;
    while (true) {
        const start = rows;
        try batch.bindInt(cursor, @intCast(start));
        try batch.bindText(cursor + 1, last_id);
        while (try batch.step()) {
            scratch.reset();
            const temp = scratch.allocator();
            if (std.Io.Timestamp.now(io, .boot).nanoseconds > deadline) return error.Busy;
            const id = batch.columnText(0);
            if (!records.isPlausibleRecordId(id)) return error.TooLarge;
            if (rows >= 500) return error.TooLarge;
            const rev = try revisions.parseRevision(batch.columnText(@intCast(3 + col.fields.len)));
            const record = records.rowToObject(temp, &batch, col, null) catch |err| switch (err) {
                error.OutOfMemory => return error.TooLarge,
                else => return err,
            };
            const version = versions.encode(id, rev);
            const start_byte = out.end + @as(usize, @intFromBool(rows != 0));
            json.write(.{ .id = id, .version = &version, .record = record }) catch return error.TooLarge;
            if (out.end - start_byte > 65536) return error.TooLarge;
            rows += 1;
            if (rows - start == 16) last_id = try a.dupe(u8, id);
        }
        if (rows - start < 16) break;
        batch.reset();
    }
    json.endArray() catch return error.TooLarge;
    json.endObject() catch return error.TooLarge;
    if (std.Io.Timestamp.now(io, .boot).nanoseconds > deadline) return error.Busy;
    return out.buffered();
}

const Mutation = struct {
    versions: receipts.Versions,
    ctx: *http.RequestCtx,
    context: Context,
    target: Collection,
    result: ?std.json.Value = null,

    fn from(raw: *anyopaque) *Mutation {
        return @ptrCast(@alignCast(raw));
    }

    fn refresh(s: *Mutation, w: *db.Db, scope: receipts.Scope) !void {
        const current = try Identity.read(s.ctx, w, s.target, s.context.data);
        if (!eq(u8, current.context.collection, s.context.collection) or
            !eq(u8, current.scope.principal.record, scope.principal.record) or
            !eq(u8, current.scope.principal.collection, scope.principal.collection) or
            !eq(u8, current.scope.account, scope.account)) return error.Unauthorized;
        s.context = current.context;
    }

    fn authenticate(w: *db.Db, raw: *anyopaque, scope: receipts.Scope) !void {
        const s = from(raw);
        const a = s.ctx.allocator.a;
        if (db.dbBackend(w) == .postgres) {
            const table = try @import("ddl.zig").quoteIdent(a, s.context.collection);
            var user = try w.prepare(try a.printSentinel("SELECT id FROM {s} WHERE id=$1 FOR SHARE;", .{table}, 0));
            defer user.finalize();
            try user.bindText(1, scope.principal.record);
            if (!try user.step()) return error.Unauthorized;
            if (scope.account.len != 0) {
                var m = try w.prepare("SELECT 1 FROM _memberships WHERE user_collection=$1 AND \"user\"=$2 AND account=$3 FOR SHARE;");
                defer m.finalize();
                try m.bindText(1, s.context.collection);
                try m.bindText(2, scope.principal.record);
                try m.bindText(3, scope.account);
                if (!try m.step() or try m.step()) return error.Unauthorized;
            }
        }
        try s.refresh(w, scope);
    }

    fn check(w: *db.Db, raw: *anyopaque, col: Collection, op: receipts.Operation) !void {
        const s = from(raw);
        const a = s.ctx.allocator.a;
        // A wait on the target can outlast an otherwise valid bearer token.
        if (s.result == null and db.dbBackend(w) == .postgres) try s.refresh(w, op.scope);
        if (!try visible(a, w, col, op.record_id, s.context) or !try policy.authorizes(a, w, col, .update, op.record_id, &s.context)) return error.NotFound;
        if (s.result != null) {
            const io = s.ctx.app.?.io;
            const deadline = std.Io.Timestamp.now(io, .boot).nanoseconds + 5 * std.time.ns_per_s;
            _ = try snapshot(a, io, w, col, readContext(s.context), s.versions, op.window, deadline);
        }
    }

    fn update(w: *db.Db, raw: *anyopaque, col: Collection, op: receipts.Operation) !void {
        const s = from(raw);
        const a = s.ctx.allocator.a;
        const data = s.context.data.?;
        const allowed = try api.storedRelationsReadable(a, w, col, op.record_id, data, &s.context);
        s.result = (try records.updateInTxnOpts(a, w, col, op.record_id, data, .{ .relation_scope = &s.context, .allow_stored_relations = allowed })) orelse return error.NotFound;
    }
};

fn required(ctx: *http.RequestCtx, name: []const u8) ![]const u8 {
    const value = ctx.header(name) orelse return error.InvalidScope;
    if (value.len == 0 or value.len > 256) return error.InvalidScope;
    return value;
}

fn beginRead(r: *db.Db) !void {
    if (db.dbBackend(r) != .postgres) return r.begin();
    try r.exec("BEGIN ISOLATION LEVEL REPEATABLE READ READ ONLY;");
    errdefer r.rollback() catch |err| std.log.err("sync read rollback: {s}", .{@errorName(err)});
    try r.exec("SET LOCAL statement_timeout = '5s';");
}

fn Routes(comptime config: sync.Config) type {
    const Engine = receipts.Engine(config);
    return struct {
        var pulls = std.atomic.Value(usize).init(0);

        fn dispatch(ctx: *http.RequestCtx) !http.Response {
            const name = ctx.param("col") orelse return error.NotFound;
            const entry = for (config.collections) |item| {
                if (eq(u8, item.name, name)) break item;
            } else return error.NotFound;
            if (ctx.query.len != 0 or ctx.form_fields != null or ctx.files.len != 0) return error.InvalidScope;
            if (ctx.method == .GET) return pull(ctx, entry);
            return push(ctx, entry);
        }

        fn pull(ctx: *http.RequestCtx, entry: sync.Enrollment) !http.Response {
            if (ctx.body.len != 0) return error.InvalidScope;
            if (pulls.fetchAdd(1, .acq_rel) >= 4) {
                _ = pulls.fetchSub(1, .acq_rel);
                return error.Busy;
            }
            defer _ = pulls.fetchSub(1, .acq_rel);
            const app = ctx.app.?;
            const a = ctx.allocator.a;
            const deadline = std.Io.Timestamp.now(app.io, .boot).nanoseconds + 5 * std.time.ns_per_s;
            var r = try app.pool.acquireReader();
            defer if (r.inTransaction()) r.close() else app.pool.releaseReader(&r);
            try beginRead(&r);
            errdefer r.rollback() catch |err| std.log.err("sync snapshot rollback: {s}", .{@errorName(err)});
            const col = try sync.checkLive(a, &r, entry, app.tenancy.enabled);
            const identity = try Identity.read(ctx, &r, col, null);
            if (policy.decide(col, .list, &identity.context) == .deny_locked) return error.Forbidden;
            const versions = try receipts.Versions.init(&r, identity.scope, config.retention_seconds);
            const window = try Engine.issue(a, app.io, &r, identity.scope);
            const body = try snapshot(a, app.io, &r, col, identity.context, versions, window, deadline);
            try r.commit();
            return .{ .status = 200, .body = body };
        }

        fn push(ctx: *http.RequestCtx, entry: sync.Enrollment) !http.Response {
            defer records.last_errors = null;
            const a = ctx.allocator.a;
            const app = ctx.app.?;
            const id = try required(ctx, "x-sync-record-id");
            if (!records.isPlausibleRecordId(id)) return error.InvalidScope;
            if (ctx.body.len > 65536) return error.TooLarge;
            if (!std.ascii.eqlIgnoreCase(std.mem.sliceTo(ctx.content_type, ';'), "application/json")) return error.InvalidScope;
            const data = (std.json.parseFromSlice(std.json.Value, a, ctx.body, .{ .duplicate_field_behavior = .@"error" }) catch return error.InvalidScope).value;
            if (data != .object or data.object.count() == 0) return error.InvalidScope;
            for (data.object.keys(), data.object.values()) |key, value| {
                for (entry.writable) |field| {
                    if (eq(u8, key, field)) break;
                } else return error.InvalidScope;
                if (value == .object or value == .array) return error.InvalidScope;
            }
            // Finish metadata reads before taking the sole writer. The receipt
            // transaction rechecks identity, schema and access under locks.
            const col, const identity, const versions = preflight: {
                var r = try app.pool.acquireReader();
                defer if (r.inTransaction()) r.close() else app.pool.releaseReader(&r);
                try beginRead(&r);
                errdefer r.rollback() catch |err| std.log.err("sync preflight rollback: {s}", .{@errorName(err)});
                const target = try sync.checkLive(a, &r, entry, app.tenancy.enabled);
                const caller = try Identity.read(ctx, &r, target, data);
                const tokens = try receipts.Versions.init(&r, caller.scope, config.retention_seconds);
                try r.commit();
                break :preflight .{ target, caller, tokens };
            };
            if (!eq(u8, try required(ctx, "x-sync-scope"), &versions.scope)) return error.InvalidWindow;
            const base = try versions.decode(id, try required(ctx, "x-sync-version"));
            const w = app.pool.acquireWriter();
            defer app.pool.releaseWriter();
            defer app.pool.recoverWriter() catch |err| std.log.err("sync writer recovery: {s}", .{@errorName(err)});
            if (!w.isHealthy()) return error.WriterUnavailable;
            var mutation = Mutation{ .versions = versions, .ctx = ctx, .context = identity.context, .target = col };
            const result = try Engine.execute(a, app.io, w, col.name, app.tenancy.enabled, .{
                .scope = identity.scope,
                .record_id = id,
                .mutation_id = try required(ctx, "idempotency-key"),
                .base = base,
                .window = try required(ctx, "x-sync-window"),
                .body = ctx.body,
            }, .{ .context = &mutation, .authenticate = Mutation.authenticate, .check = Mutation.check, .update = Mutation.update });
            if (!result.replayed and result.outcome == .committed) @import("realtime/ws.zig").broadcast(app, col, .update, id, mutation.result, null);
            return .{ .status = 200, .body = try std.json.Stringify.valueAlloc(a, .{ .outcome = @tagName(result.outcome), .replayed = result.replayed }, .{}) };
        }
    };
}
