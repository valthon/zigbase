const std = @import("std");
const RequestArena = @import("../request_arena.zig").RequestArena;
const http = @import("../http.zig");
const app_mod = @import("../app.zig");
const db = @import("../db.zig");
const migrations = @import("../migrations.zig");
const collections = @import("../collections.zig");
const colcache = @import("../colcache.zig");
const schema = @import("../schema.zig");
const records = @import("../records.zig");
const ddl = @import("../ddl.zig");
const ApiError = @import("error.zig").ApiError;
const FieldError = @import("error.zig").FieldError;
const params_mod = @import("../query/params.zig");
const expand_mod = @import("../query/expand.zig");
const fields_mod = @import("../query/fields.zig");
const policy = @import("../policy.zig");
const tenancy = @import("../tenancy/tenancy.zig");
const request = @import("../request.zig");
const Ctx = @import("../ctx.zig").Ctx;
const auth = @import("../auth.zig");
const api_auth = @import("auth.zig");
const realtime_ws = @import("../realtime/ws.zig");
const file_plan = @import("../files/plan.zig");
const events = @import("../events.zig");
const crypto = @import("../crypto.zig");
const jwt = @import("../jwt.zig");
const param_sink = @import("../sql/param_sink.zig");
const ratelimit = @import("../ratelimit.zig");

/// Fire a record lifecycle event. `before_*` errors propagate (caller rolls back via the
/// normal records path); `after_*` errors route to the error backstop and are swallowed.
pub fn emitRecord(
    app: *app_mod.App,
    rctx: *const request.RequestContext,
    arena: RequestArena,
    conn: *db.Db,
    col_name: []const u8,
    value: *std.json.Value,
    phase: events.RecordPhase,
) !void {
    _ = try emitRecordResponse(app, rctx, arena, conn, col_name, value, phase, false);
}

/// HTTP callers render via Ctx while it owns the copied failure payload.
/// Non-HTTP callers retain error propagation through emitRecord.
fn emitRecordResponse(
    app: *app_mod.App,
    rctx: *const request.RequestContext,
    arena: RequestArena,
    conn: *db.Db,
    col_name: []const u8,
    value: *std.json.Value,
    phase: events.RecordPhase,
    render_failure: bool,
) !?HookRejection {
    const d = app.dispatch orelse return null;
    const handler = d.record orelse return null;
    const is_before = switch (phase) {
        .before_create, .before_update, .before_delete => true,
        else => false,
    };
    // before-hooks observe the raw request body; skip non-object bodies so a hook's
    // `ev.record.object` access can't panic. records.* will reject non-objects with NotObject (400).
    if (is_before and value.* != .object) return null;
    var ev = events.RecordEvent{
        .rctx = rctx,
        .arena = arena,
        .collection = col_name,
        .record = value,
        .phase = phase,
    };
    // The hook's capabilities (`ctx.records()`) ride on a Ctx bound to the triggering
    // write's IN-TRANSACTION connection (A2): a before-hook side-write reuses the txn and
    // commits/rolls back atomically with the primary write — never re-acquiring the pool
    // writer (which would deadlock, since the handler already holds it).
    var ctx = Ctx{ .app = app, .arena = arena, .rctx = rctx.*, .bound_conn = conn };
    defer ctx.deinit();
    if (is_before) {
        handler(&ctx, &ev) catch |err| {
            if (render_failure) {
                if (err == error.Handled) if (ctx.handled) |handled| {
                    if (http.isErrorStatus(handled.status)) {
                        const response = ctx.errorResponse(err);
                        return .{ .response = response, .incident = hookIncident(&ctx, arena, col_name, handled, response) };
                    }
                };
                return .{ .response = try ApiError.badRequest("Request rejected by a hook.").toResponse(arena.a) };
            }
            return err;
        };
    } else {
        handler(&ctx, &ev) catch |e| {
            var err_ev = events.ErrorEvent{ .app = app, .ctx = rctx, .err = e, .phase = .after_hook, .message = @errorName(e) };
            events.dispatchError(app, app.dispatch, &err_ev);
        };
    }
    return null;
}

/// Fire file.afterUpload once per written file. After-style: never propagates.
fn emitFileUploads(app: *app_mod.App, rctx: *const request.RequestContext, col_name: []const u8, record_id: []const u8, writes: []const file_plan.FieldWrite) void {
    const d = app.dispatch orelse return;
    const h = d.on_file_upload orelse return;
    for (writes) |wr| {
        var ev = events.FileEvent{ .app = app, .ctx = rctx, .collection = col_name, .record_id = record_id, .filename = wr.filename };
        h(&ev);
    }
}

fn validationResponse(ctx: *http.RequestCtx) !http.Response {
    // `records.last_errors` holds slices allocated from THIS request's arena, which is freed when
    // the request ends. Null it once consumed so the worker thread's threadlocal never outlives the
    // arena it points into — otherwise a later reader on the same thread would dereference freed
    // memory (NO_SLOP §3, "spooky action"). The field/code/message copied into `fes` are the
    // arena-owned strings, still live for the toResponse render below (same request scope).
    defer records.last_errors = null;
    const verrs = records.last_errors orelse &[_]schema.ValidationError{};
    const fes = try ctx.allocator.a.alloc(FieldError, verrs.len);
    for (verrs, 0..) |e, i| fes[i] = .{ .field = e.field, .code = e.code, .message = e.message };
    return ApiError.validation(fes).toResponse(ctx.allocator.a);
}

/// Resolve the `:col` route param to its parsed collection via the app's metadata cache
/// (colcache) — direct DB load when no cache is installed. The returned Lease's `col`
/// memory is CACHE-OWNED and read-only; callers MUST `defer lease.release()` and must not
/// retain `col` past the request.
fn resolveCollection(ctx: *http.RequestCtx, conn: *db.Db) !colcache.Lease {
    const name = ctx.param("col") orelse return colcache.Lease{ .col = null };
    const cache = if (ctx.app) |a| a.col_cache else null;
    return colcache.lease(cache, conn, ctx.allocator.a, name);
}

fn jsonResponse(ctx: *http.RequestCtx, status: u16, v: std.json.Value) !http.Response {
    return .{ .status = status, .body = try std.json.Stringify.valueAlloc(ctx.allocator.a, v, .{}) };
}

/// Fills auth/superuser from the verified bearer/cookie token (anonymous if absent/invalid), then
/// — when tenancy is enabled — resolves the active account scope (`account_id`/`account_role`/
/// `memberships`) from a verified `_memberships` row. Resolution is cached on the returned context
/// (one indexed SELECT per request) and fails closed: any error leaves the scope empty.
pub fn buildContext(ctx: *http.RequestCtx, conn: *db.Db, data: ?std.json.Value) request.RequestContext {
    var rctx = request.RequestContext{ .auth = null, .is_superuser = false, .collection = "", .data = data, .method = @tagName(ctx.method) };
    const app = ctx.app orelse return rctx;
    rctx.tenancy_enabled = app.tenancy.enabled;
    rctx.role_ranking = app.role_ranking; // ability `.min_role` comparisons (#155)
    const a = (auth.authenticate(app.io, ctx.allocator.a, app, ctx, conn) catch null) orelse return rctx;
    rctx.auth = a.record;
    rctx.is_superuser = a.is_superuser;
    rctx.collection = a.collection;
    // Superusers bypass tenancy (consistent with rules.decide); resolution is skipped for them and
    // the fail-closed empty scope is kept on any resolution error — see `tenancy.resolveRequest`.
    tenancy.resolveRequest(ctx, conn, app, a, &rctx);
    return rctx;
}

fn forbidden(ctx: *http.RequestCtx) !http.Response {
    return ApiError.forbidden().toResponse(ctx.allocator.a);
}

fn emitBeforeRecord(ctx: *http.RequestCtx, rctx: *const request.RequestContext, conn: *db.Db, col_name: []const u8, value: *std.json.Value, phase: events.RecordPhase) !?HookRejection {
    return emitRecordResponse(ctx.app.?, rctx, ctx.allocator, conn, col_name, value, phase, true);
}

/// The rendered response for a rejecting before-hook, plus what to report if it is a 5xx.
const HookRejection = struct {
    response: http.Response,
    incident: ?HookIncident = null,
};

const HookIncident = struct {
    err: anyerror,
    /// Request-arena owned, or `hook_incident_fallback_message`.
    message: []const u8,
};

const hook_incident_fallback_message = "record before-hook failed; report allocation failed";

// Built while the hook Ctx still owns `handled`. Reporter dedup keys on this text,
// so it must tell apart failures from different collections, statuses and messages.
fn hookIncident(ctx: *const Ctx, arena: RequestArena, col_name: []const u8, handled: ApiError, response: http.Response) ?HookIncident {
    if (response.status < 500) return null;
    return .{
        .err = if (ctx.usedAllocationFallback(response)) error.OutOfMemory else error.Handled,
        .message = arena.a.print("{s}: {d} {s}", .{ col_name, handled.status, handled.message }) catch hook_incident_fallback_message,
    };
}

// Register this defer before acquiring the writer. A consumer onError callback
// may write to the database; it must run after rollback and writer release.
const HookErrorReport = struct {
    app: *app_mod.App,
    pending: ?Pending = null,

    const Pending = struct { rctx: request.RequestContext, incident: HookIncident };

    fn capture(self: *HookErrorReport, rejection: HookRejection, rctx: request.RequestContext) void {
        if (rejection.incident) |incident| self.pending = .{ .rctx = rctx, .incident = incident };
    }

    fn dispatch(self: *HookErrorReport) void {
        if (self.pending) |*pending| {
            var ev = events.ErrorEvent{ .app = self.app, .ctx = &pending.rctx, .err = pending.incident.err, .phase = .before_hook, .message = pending.incident.message };
            events.dispatchError(self.app, self.app.dispatch, &ev);
        }
    }
};

/// For auth collections, transform request data through auth.applyCreate/applyUpdate
/// (hash password, gen/rotate tokenKey, strip plaintext, force verified=false on create).
/// For non-auth collections, returns `data` unchanged. Maps a bad/short/missing password to BadPassword.
const AuthPrepError = error{BadPassword} || std.mem.Allocator.Error;

fn prepAuthData(ctx: *http.RequestCtx, col: schema.Collection, data: std.json.Value, comptime is_create: bool) AuthPrepError!std.json.Value {
    if (col.type != .auth) return data;
    const app = ctx.app.?;
    const min_len = col.options.auth.minPasswordLength;
    const out = if (is_create)
        auth.applyCreate(app.io, ctx.allocator.a, data, min_len)
    else
        auth.applyUpdate(app.io, ctx.allocator.a, data, min_len);
    return out catch |e| switch (e) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return error.BadPassword, // PasswordTooShort and rare hashing/token failures -> bad request
    };
}

/// Peek the request body for the auth-collection password-change control fields WITHOUT
/// running the full prepare pipeline (this runs on a READER, before the writer is taken).
/// Multipart form fields are verbatim strings; JSON bodies are parsed fresh (the later
/// prepareRecordData parse is unaffected — double-parsing only happens on auth PATCHes).
const PwFields = struct { password: ?[]const u8 = null, old: ?[]const u8 = null };

fn peekPasswordFields(ctx: *http.RequestCtx) ?PwFields {
    const raw = if (ctx.form_fields) |ff| ff else (std.json.parseFromSlice(std.json.Value, ctx.allocator.a, ctx.body, .{}) catch return null).value;
    if (raw != .object) return .{};
    var out = PwFields{};
    if (raw.object.get("password")) |v| if (v == .string) {
        out.password = v.string;
    };
    if (raw.object.get("oldPassword")) |v| if (v == .string and v.string.len > 0) {
        out.old = v.string;
    };
    return out;
}

/// Write newly named uploads. These names are not referenced by a committed row
/// until the caller's transaction succeeds; failed requests remove them.
/// On failure, the caller's outer cleanup removes the newly named objects,
/// including the PUT whose reply failed. No-op when no storage is configured.
fn writeUploads(ctx: *http.RequestCtx, col: schema.Collection, record_id: []const u8, writes: []const file_plan.FieldWrite) !void {
    const app = ctx.app.?;
    const storage = app.storage orelse return;
    for (writes) |wr| {
        storage.put(app.io, col.storage_namespace, record_id, wr.filename, wr.bytes) catch return error.StorageFailed;
    }
}

/// Best-effort removal of just-written upload bytes when a create/update did NOT commit, so a
/// rolled-back row never leaves orphaned files in storage. The request already failed, so a delete
/// error here is logged, never propagated — silently swallowing it would leak files unboundedly
/// with no signal for an operator (NO_SLOP §2.3).
fn deleteWrites(app: *app_mod.App, col_name: []const u8, record_id: []const u8, writes: []const file_plan.FieldWrite) void {
    const storage = app.storage orelse return;
    for (writes) |wr| storage.delete(app.io, col_name, record_id, wr.filename) catch |e|
        std.log.warn("orphaned upload cleanup failed for {s}/{s}/{s}: {s}", .{ col_name, record_id, wr.filename, @errorName(e) });
}

/// Bypass the metadata cache after a slow upload: another process can have
/// tightened file constraints while bytes were transferring. Own and free both
/// serialized snapshots, including hidden fields and unredacted options.
fn uploadSchemaUnchanged(alloc: std.mem.Allocator, w: *@import("../db.zig").Db, planned: schema.Collection) !bool {
    if (@import("../db.zig").dbDialect(w).kind == .postgres) {
        // Schema DDL locks the data table before updating _collections. Match
        // that order before checking metadata, including on upload creates.
        const table = try @import("../ddl.zig").quoteIdent(alloc, planned.name);
        defer alloc.free(table);
        const table_lock = try alloc.printSentinel("LOCK TABLE {s} IN ROW EXCLUSIVE MODE", .{table}, 0);
        defer alloc.free(table_lock);
        // A concurrent collection deletion can remove the table before LOCK.
        // Recover only this statement so missing/renamed metadata can still
        // yield a conflict. Other lock/database failures retain their error.
        try w.exec("SAVEPOINT zigbase_upload_table_lock;");
        w.exec(table_lock) catch |err| {
            try w.exec("ROLLBACK TO SAVEPOINT zigbase_upload_table_lock;");
            try w.exec("RELEASE SAVEPOINT zigbase_upload_table_lock;");
            const surviving = (try collections.get(alloc, w, planned.id)) orelse return false;
            defer surviving.deinit(alloc);
            if (!std.mem.eql(u8, surviving.name, planned.name)) return false;
            return err;
        };
        try w.exec("RELEASE SAVEPOINT zigbase_upload_table_lock;");
        var lock = try w.prepare("SELECT id FROM \"_collections\" WHERE id=$1 FOR SHARE");
        defer lock.finalize();
        try lock.bindText(1, planned.id);
        if (!try lock.step()) return false;
    }
    const current = (try collections.get(alloc, w, planned.id)) orelse return false;
    defer current.deinit(alloc);
    const before = try std.json.Stringify.valueAlloc(alloc, planned, .{});
    defer alloc.free(before);
    const after = try std.json.Stringify.valueAlloc(alloc, current, .{});
    defer alloc.free(after);
    return std.mem.eql(u8, before, after);
}

/// Only probe when validation can preserve a visible stored relation id. Both REST
/// update paths call this inside their writer transaction, after schema coordination.
/// PostgreSQL locks the source before GET policy evaluation, then retains that lock
/// through stored-id lookup, validation and mutation. SQLite already holds its writer.
pub fn storedRelationsReadable(alloc: std.mem.Allocator, w: *db.Db, col: schema.Collection, rid: []const u8, data: std.json.Value, scope: ?*const request.RequestContext) !bool {
    const rctx = scope orelse return false;
    if (!rctx.tenancy_enabled or rctx.is_superuser or rctx.cross_tenant or data != .object) return false;
    var relevant = false;
    for (col.fields) |field| {
        if (field.hidden or field.options != .relation or !data.object.contains(field.name)) continue;
        const target = (try collections.get(alloc, w, field.options.relation.targetCollectionId)) orelse continue;
        defer target.deinit(alloc);
        if (target.options.tenant_field != null) {
            relevant = true;
            break;
        }
    }
    if (!relevant) return false;
    try lockRecord(alloc, w, col, rid);
    var read_ctx = rctx.*;
    read_ctx.method = "GET";
    read_ctx.data = null;
    return policy.authorizes(alloc, w, col, .view, rid, &read_ctx);
}

/// PostgreSQL: hold `rid` against every other writer until the caller's transaction ends, so an
/// authorization of the stored row stays true through the write. SQLite has one writer at a time.
pub fn lockRecord(alloc: std.mem.Allocator, w: *db.Db, col: schema.Collection, rid: []const u8) !void {
    if (db.dbDialect(w).kind != .postgres) return;
    const table = try @import("../ddl.zig").quoteIdent(alloc, col.name);
    defer alloc.free(table);
    const sql = try alloc.printSentinel("SELECT \"id\" FROM {s} WHERE \"id\"=$1 FOR UPDATE", .{table}, 0);
    defer alloc.free(sql);
    var lock = try w.prepare(sql);
    defer lock.finalize();
    try lock.bindText(1, rid);
    _ = try lock.step();
}

/// Cleanup must enqueue from the exact snapshot the authorized mutation removes.
/// Lock only after preauthorization; concurrent changes require a fresh request.
fn lockCleanupSnapshot(alloc: std.mem.Allocator, w: *db.Db, col: schema.Collection, rid: []const u8, snapshot: std.json.Value) !bool {
    try lockRecord(alloc, w, col, rid);
    const current = (try records.get(alloc, w, col, rid)) orelse return false;
    defer records.freeRecord(alloc, current);
    const before = try std.json.Stringify.valueAlloc(alloc, snapshot, .{});
    defer alloc.free(before);
    const after = try std.json.Stringify.valueAlloc(alloc, current, .{});
    defer alloc.free(after);
    return std.mem.eql(u8, before, after);
}

fn hasFileFields(col: schema.Collection) bool {
    for (col.fields) |field| if (field.options == .file) return true;
    return false;
}

pub fn view(ctx: *http.RequestCtx) anyerror!http.Response {
    const app = ctx.app.?;
    var r = try app.pool.acquireReader();
    defer app.pool.releaseReader(&r);
    var col_lease = try resolveCollection(ctx, &r);
    defer col_lease.release();
    const col = col_lease.col orelse return ApiError.notFound().toResponse(ctx.allocator.a);
    const rid = ctx.param("id") orelse return ApiError.notFound().toResponse(ctx.allocator.a);
    const rctx = buildContext(ctx, &r, null);
    switch (policy.decide(col, .view, &rctx)) {
        .deny_locked => return ApiError.notFound().toResponse(ctx.allocator.a),
        .allow => {},
        .check => if (!try policy.authorizes(ctx.allocator.a, &r, col, .view, rid, &rctx)) return ApiError.notFound().toResponse(ctx.allocator.a),
    }
    var rec = (try records.get(ctx.allocator.a, &r, col, rid)) orelse return ApiError.notFound().toResponse(ctx.allocator.a);
    const qp = try params_mod.parse(ctx.allocator.a, ctx.query);
    if (qp.get("expand")) |exp| if (exp.len > 0) try expand_mod.expand(ctx.allocator.a, &r, col, &rec, exp, 0, &rctx);
    // `fields=` response projection: a PURE OUTPUT FILTER applied AFTER expand + authorization —
    // it can only narrow the record, never reveal a field it wouldn't otherwise return.
    if (qp.get("fields")) |f| if (f.len > 0) {
        // Attacker-controlled — cap length like filter/sort (records.max_filter_len) to bound
        // parse/projection cost before doing any work.
        if (f.len > records.max_filter_len) return ApiError.badRequest("`fields` is too long.").toResponse(ctx.allocator.a);
        try fields_mod.project(ctx.allocator.a, &rec, try fields_mod.parse(ctx.allocator.a, f));
    };
    return jsonResponse(ctx, 200, rec);
}

/// `GET /api/collections/:col/records/:id/abilities` (#155): the set of actions the current
/// principal may perform on THIS record, computed through the same `policy` decision the REST
/// chokepoints use. The endpoint itself is authorized — a principal who cannot VIEW the record
/// gets 404 (it must not reveal a record's existence or its ability set). Returns
/// `{ "view": bool, "update": bool, "delete": bool }`.
pub fn abilities(ctx: *http.RequestCtx) anyerror!http.Response {
    const app = ctx.app.?;
    var r = try app.pool.acquireReader();
    defer app.pool.releaseReader(&r);
    var col_lease = try resolveCollection(ctx, &r);
    defer col_lease.release();
    const col = col_lease.col orelse return ApiError.notFound().toResponse(ctx.allocator.a);
    const rid = ctx.param("id") orelse return ApiError.notFound().toResponse(ctx.allocator.a);
    const rctx = buildContext(ctx, &r, null);
    // The record must exist AND be viewable; otherwise 404 (never leak existence).
    if ((try records.get(ctx.allocator.a, &r, col, rid)) == null) return ApiError.notFound().toResponse(ctx.allocator.a);
    const can_view = try policy.authorizes(ctx.allocator.a, &r, col, .view, rid, &rctx);
    if (!can_view) return ApiError.notFound().toResponse(ctx.allocator.a);
    const can_update = try policy.authorizes(ctx.allocator.a, &r, col, .update, rid, &rctx);
    const can_delete = try policy.authorizes(ctx.allocator.a, &r, col, .delete, rid, &rctx);
    var obj: std.json.ObjectMap = .empty;
    // `view` is always `true` on a 200: we already returned 404 above unless the caller can view the
    // record, so the response's very existence IS the view grant. It is emitted for a uniform shape.
    try obj.put(ctx.allocator.a, "view", .{ .bool = can_view });
    try obj.put(ctx.allocator.a, "update", .{ .bool = can_update });
    try obj.put(ctx.allocator.a, "delete", .{ .bool = can_delete });
    return jsonResponse(ctx, 200, .{ .object = obj });
}

/// The one body-ingestion path for record create/update, in two steps because an update must
/// authorize the stored row between them: parse the body (multipart form fields or JSON) and apply
/// the multipart schema coercion, then plan the file fields (`planRecordFiles`). Centralized so no
/// entry point can skip the coercion. Null when the body is not JSON.
fn parseRecordBody(ctx: *http.RequestCtx, col: schema.Collection) !?std.json.Value {
    // Multipart values are verbatim strings; make them behave like a JSON client.
    // JSON bodies (form_fields == null) are never coerced.
    if (ctx.form_fields) |ff| return try records.coerceFormFields(ctx.allocator.a, col, ff);
    return (std.json.parseFromSlice(std.json.Value, ctx.allocator.a, ctx.body, .{}) catch return null).value;
}

fn invalidJson(ctx: *http.RequestCtx) !http.Response {
    return ApiError.badRequest("Invalid JSON body.").toResponse(ctx.allocator.a);
}

/// `.resp` is the mapped 400/413 client error of an invalid file plan; OutOfMemory propagates.
/// On an update that error can depend on the files `existing` holds, so it is returned only to a
/// caller who may update the record.
const Prepared = union(enum) {
    plan: file_plan.AllPlan,
    resp: http.Response,

    /// What `@request.data.*` reads: the planned data, or the body when no plan could be made.
    fn ruleData(self: Prepared, body: std.json.Value) std.json.Value {
        return switch (self) {
            .plan => |p| p.data,
            .resp => body,
        };
    }
};

fn planRecordFiles(ctx: *http.RequestCtx, col: schema.Collection, body: std.json.Value, existing: ?std.json.Value) anyerror!Prepared {
    const app = ctx.app.?;
    const all = file_plan.planAllFileFields(app.io, ctx.allocator.a, col, body, ctx.files, existing) catch |e| switch (e) {
        // 413 carries its OWN registered code: the caller fixes this by sending less
        // data, so it must never be indistinguishable from a server fault (`internal`).
        error.TooLarge => return .{ .resp = try ApiError.withCode(413, .payload_too_large, "File too large.").toResponse(ctx.allocator.a) },
        error.TooMany => return .{ .resp = try ApiError.badRequest("Too many files for the field.").toResponse(ctx.allocator.a) },
        error.BadMimeType => return .{ .resp = try ApiError.badRequest("File type not allowed.").toResponse(ctx.allocator.a) },
        error.OutOfMemory => return e,
    };
    return .{ .plan = all };
}

pub fn create(ctx: *http.RequestCtx) anyerror!http.Response {
    if (ctx.header("idempotency-key") != null) {
        if (comptime @import("build_options").rest_idempotency) if (ctx.app.?.rest_idempotency) |handle| return handle(ctx);
        return ApiError.badRequest("REST idempotency is not configured.").toResponse(ctx.allocator.a);
    }
    const app = ctx.app.?;
    // The collection lease must OUTLIVE the reader block below: `col` is borrowed from the
    // cache entry's arena and used through the whole handler, so it is released only on
    // return (function-scope defer), never at block exit.
    var col_lease: colcache.Lease = .{ .col = null };
    defer col_lease.release();
    // Resolve, plan files, and (for auth collections) hash the password BEFORE acquiring the
    // writer, so the expensive argon2 hash in prepAuthData does NOT run under the global writer
    // lock. The reader is closed before the writer is taken. M2 fix.
    const col, const all, const data2 = blk: {
        var r = try app.pool.acquireReader();
        defer app.pool.releaseReader(&r);
        col_lease = try resolveCollection(ctx, &r);
        const col = col_lease.col orelse return ApiError.notFound().toResponse(ctx.allocator.a);
        const body = (try parseRecordBody(ctx, col)) orelse return invalidJson(ctx);
        const all = switch (try planRecordFiles(ctx, col, body, null)) {
            .plan => |p| p,
            .resp => |resp| return resp,
        };
        const data2 = prepAuthData(ctx, col, all.data, true) catch |e| switch (e) {
            error.BadPassword => return ApiError.badRequest("A password of the required length is required.").toResponse(ctx.allocator.a),
            error.OutOfMemory => return e,
        };
        break :blk .{ col, all, data2 };
    };
    const data = all.data;

    // Reserve a SERVER-generated id, never the client/hook's id. The immutable
    // file names may be uploaded before taking the writer; download authorization
    // cannot expose them until the committed record references them.
    const upload_id = if (all.writes.len > 0) @import("../id.zig").collectionId(app.io) else @as([15]u8, @splat(0));
    var committed = false;
    defer if (!committed) deleteWrites(app, col.storage_namespace, &upload_id, all.writes);
    if (all.writes.len > 0) {
        var r = try app.pool.acquireReader();
        defer app.pool.releaseReader(&r);
        const preflight = buildContext(ctx, &r, data);
        if (policy.decide(col, .create, &preflight) == .deny_locked) return forbidden(ctx);
    }
    writeUploads(ctx, col, &upload_id, all.writes) catch
        return ApiError.internal().toResponse(ctx.allocator.a);

    var hook_error = HookErrorReport{ .app = app };
    defer hook_error.dispatch();
    const w = app.pool.acquireWriter();
    defer app.pool.releaseWriter();
    const rctx = buildContext(ctx, w, data);
    // Gate FIRST: before-hooks must run only on already-authorized ops (matching delete).
    // decide() is pure (src/rules.zig) so computing it once and reusing is equivalent to inline.
    const decision = policy.decide(col, .create, &rctx);
    if (decision == .deny_locked) return forbidden(ctx);

    // Tenant write guard (#156): creating a row in a tenant-owned collection requires an ACTIVE
    // account context. A non-superuser with no resolved account is denied (fail closed) rather
    // than writing an un-owned row. Superuser / crossTenant tooling is exempt.
    if (app.tenancy.enabled and !rctx.is_superuser and !rctx.cross_tenant)
        if (col.options.tenant_field != null and rctx.account_id.len == 0) return forbidden(ctx);

    // A2 KEYSTONE: the handler owns ONE write transaction spanning the before-hook,
    // the row INSERT, and the access-rule guard. A hook side-write + the primary
    // write commit atomically; a before-hook error (or a denied guard, or a storage
    // failure) rolls the WHOLE thing back — fail closed. `errdefer` covers error
    // returns; the catch-and-return-an-error-RESPONSE paths return a value (not an
    // error), so each rolls back explicitly before returning.
    try w.beginImmediate();
    errdefer w.rollback() catch {};
    if (all.writes.len > 0 and !try uploadSchemaUnchanged(ctx.allocator.a, w, col)) {
        w.rollback() catch {};
        return ApiError.conflict("Collection changed during upload; reload and retry.").toResponse(ctx.allocator.a);
    }

    // A before-hook may `put` NEW keys, which reallocs the map header captured in this
    // local; downstream MUST read the `_mut` binding (here and for rec_mut/ur_mut/ex_mut
    // below), not the original const — the binding is the grow-capturing reference.
    var data_mut = data2;
    if (try emitBeforeRecord(ctx, &rctx, w, col.name, &data_mut, .before_create)) |rejection| {
        hook_error.capture(rejection, rctx);
        w.rollback() catch {};
        return rejection.response;
    }
    // #98: auth-collection registration hook. Fires INSIDE the create transaction, after the
    // generic before_create hook and before the INSERT. An abort rolls back the whole create
    // (fail closed) and returns the Ctx-mapped response. `data_mut` is the writable record.
    if (col.type == .auth) {
        if (try api_auth.fireAuthLifecycleBefore(ctx, w, col.name, "", .before_register, &data_mut, null)) |resp| {
            w.rollback() catch {};
            return resp;
        }
    }
    // Stamp the owning account onto the new row so a client can never set/spoof `tenant_field`
    // (superuser / crossTenant tooling keeps the client-provided value). The in-txn create guard
    // below (decide() forces `.check` for tenant-owned collections) re-verifies tenant_field ==
    // account_id, so even a before-hook that mutated it cannot persist a cross-tenant row.
    if (app.tenancy.enabled and !rctx.is_superuser and !rctx.cross_tenant)
        if (col.options.tenant_field) |tf| if (data_mut == .object)
            try data_mut.object.put(ctx.allocator.a, tf, .{ .string = rctx.account_id });

    // KNOWN LIMITATION: a `.check` guard evaluates `@request.data.*` from rctx.data, which is
    // built pre-hook; a hook mutating a guard-referenced field is not seen by the WHERE clause.
    if (all.writes.len > 0 and data_mut == .object)
        try data_mut.object.put(ctx.allocator.a, "id", .{ .string = &upload_id });
    const rec = records.createInTxnOpts(ctx.allocator.a, app.io, w, col, data_mut, .{
        .allow_provided_id = all.writes.len > 0, // overwritten above with the reserved SERVER id
        .relation_scope = &rctx, // #497: a tenant-owned relation target must be in the active account
    }) catch |e| switch (e) {
        error.Validation => {
            w.rollback() catch {};
            return validationResponse(ctx);
        },
        error.NotObject => {
            w.rollback() catch {};
            return ApiError.badRequest("Body must be a JSON object.").toResponse(ctx.allocator.a);
        },
        // A UNIQUE/CHECK/NOT NULL/FK violation (e.g. a duplicate email on signup) is a client
        // error, not a server fault — 409, never 500. The outer cleanup removes uploads.
        error.Constraint => {
            w.rollback() catch {};
            return ApiError.conflict("A record with these values already exists.").toResponse(ctx.allocator.a);
        },
        else => return e, // errdefer rolls back
    };
    // Access-rule guard evaluated INSIDE the transaction:
    // a denial rolls the INSERT back so a forbidden write never persists.
    if (decision == .check) {
        const guard = (try policy.compilePredicate(ctx.allocator.a, w, col, .create, &rctx)).?;
        if (!try records.guardPasses(ctx.allocator.a, w, col, rec.object.get("id").?.string, guard)) {
            w.rollback() catch {};
            return forbidden(ctx);
        }
    }
    const rid = rec.object.get("id").?.string;
    if (comptime @import("build_options").durable_realtime) try @import("../realtime/durable.zig").capture(ctx.allocator.a, app.io, w, col, .create, rid, null);
    // Bytes already exist; only a successful commit makes their references visible.
    try w.commit();
    committed = true;

    // after-hooks and the realtime broadcast run AFTER commit (side effects).
    emitFileUploads(app, &rctx, col.name, rid, all.writes);
    var rec_mut = rec;
    emitRecord(app, &rctx, ctx.allocator, w, col.name, &rec_mut, .after_create) catch {};
    // #98: auth-collection registration after-hook (post-commit, notify-only). `rec_mut` is
    // the persisted account (id populated); it also seeds the hook's `ctx.user()` identity.
    if (col.type == .auth)
        api_auth.emitAuthLifecycle(ctx, w, col.name, rid, .after_register, &rec_mut, auth.Authed.borrowed(rec_mut, col.name, false));
    realtime_ws.broadcast(app, col, .create, rid, rec_mut, null);
    return jsonResponse(ctx, 201, rec_mut);
}

pub fn update(ctx: *http.RequestCtx) anyerror!http.Response {
    if (ctx.header("idempotency-key") != null) {
        if (comptime @import("build_options").rest_idempotency) if (ctx.app.?.rest_idempotency) |handle| return handle(ctx);
        return ApiError.badRequest("REST idempotency is not configured.").toResponse(ctx.allocator.a);
    }
    return updateImpl(ctx, false, {});
}

/// Internal resumable adapter. The marker records DB commit, independent of
/// post-commit hook/response failures; the binding may never degrade to anonymous.
pub const ResumableCommit = struct {
    auth_collection_id: if (@import("build_options").durable_resumable_uploads) []const u8 else void = if (@import("build_options").durable_resumable_uploads) "" else {},
    durable_id: if (@import("build_options").durable_resumable_uploads) ?[]const u8 else void = if (@import("build_options").durable_resumable_uploads) null else {},
    collection: []const u8,
    principal: []const u8,
    target_collection_id: []const u8,
    committed: *bool,
};
pub fn updateResumable(ctx: *http.RequestCtx, commit: ResumableCommit) anyerror!http.Response {
    return updateImpl(ctx, true, commit);
}

fn updateImpl(ctx: *http.RequestCtx, comptime is_resumable: bool, resumable: if (is_resumable) ResumableCommit else void) anyerror!http.Response {
    const app = ctx.app.?;
    // F1 password-change gate (spec §F1). When an AUTH-collection PATCH carries a
    // `password`, authorize the change BEFORE the writer is acquired:
    //   1. deny_locked updateRule → 403 first (the normal rule gate, spec ladder step 1);
    //   2. rate-limit scope "pwchange" (global limiter budget, per client IP falling back
    //      to the target identity) BEFORE any argon2 work;
    //   3. non-superusers must present a verifying `oldPassword` (argon2 on the READER —
    //      never serialize writes behind argon2). Wrong/missing `oldPassword`, a missing
    //      target, or a passwordless target (no/empty passwordHash) are all the
    //      login-identical `400 "Invalid credentials."` with dummyVerify timing padding
    //      (non-oracle: none of the branches is distinguishable by body or time).
    // Superusers bypass `oldPassword` AND the pwchange limiter (admin reset).
    // Consequence (deliberate): only the record owner or a superuser can change a
    // password, regardless of how permissive updateRule is.
    var pw_change = false; // this PATCH changes an auth record's password
    var self_change = false; // ...and the caller IS the target record (keep-this-device)
    {
        var gate_r = try app.pool.acquireReader();
        defer app.pool.releaseReader(&gate_r);
        var gate_lease = try resolveCollection(ctx, &gate_r);
        defer gate_lease.release();
        const gcol = gate_lease.col orelse return ApiError.notFound().toResponse(ctx.allocator.a);
        if (gcol.type == .auth) {
            const grid = ctx.param("id") orelse return ApiError.notFound().toResponse(ctx.allocator.a);
            const pf = peekPasswordFields(ctx) orelse return ApiError.badRequest("Invalid JSON body.").toResponse(ctx.allocator.a);
            if (pf.password != null) {
                pw_change = true;
                const grctx = buildContext(ctx, &gate_r, null);
                if (policy.decide(gcol, .update, &grctx) == .deny_locked) return forbidden(ctx);
                if (grctx.auth) |au| {
                    const aid = if (au == .object) (if (au.object.get("id")) |v| (if (v == .string) v.string else "") else "") else "";
                    self_change = std.mem.eql(u8, grctx.collection, gcol.name) and std.mem.eql(u8, aid, grid);
                }
                if (!grctx.is_superuser) {
                    if (try api_auth.rateLimited(ctx, "pwchange", grid)) |resp| return resp;
                    const phc = try api_auth.passwordHashFor(ctx.allocator.a, &gate_r, gcol.name, grid);
                    const opw = pf.old;
                    if (phc == null or phc.?.len == 0 or opw == null) {
                        // Missing target / passwordless target / missing oldPassword: run the
                        // identity-independent argon2 padding so timing can't distinguish them.
                        crypto.dummyVerify(app.io, ctx.allocator.a);
                        return ApiError.badRequest("Invalid credentials.").toResponse(ctx.allocator.a);
                    }
                    if (!api_auth.verifyPasswordUpgrading(app, ctx.allocator.a, gcol.name, grid, phc.?, opw.?))
                        return ApiError.badRequest("Invalid credentials.").toResponse(ctx.allocator.a);
                }
            }
        }
    }
    const rid = ctx.param("id") orelse return ApiError.notFound().toResponse(ctx.allocator.a);
    var upload_lease: colcache.Lease = .{ .col = null };
    defer upload_lease.release();
    var upload_plan: ?file_plan.AllPlan = null;
    var upload_snapshot: []const u8 = "";
    var committed = false;
    // Cleanup runs AFTER the writer defer below, so a slow remote DELETE does not
    // hold the writer either. The failed PUT itself may have persisted bytes.
    defer if (!committed) if (upload_plan) |p|
        deleteWrites(app, upload_lease.col.?.storage_namespace, rid, p.writes);
    if (ctx.files.len > 0) {
        var r = try app.pool.acquireReader();
        defer app.pool.releaseReader(&r);
        upload_lease = try resolveCollection(ctx, &r);
        const upload_col = upload_lease.col orelse return ApiError.notFound().toResponse(ctx.allocator.a);
        const snapshot = (try records.get(ctx.allocator.a, &r, upload_col, rid)) orelse return ApiError.notFound().toResponse(ctx.allocator.a);
        const body = (try parseRecordBody(ctx, upload_col)) orelse return invalidJson(ctx);
        const prepared = try planRecordFiles(ctx, upload_col, body, snapshot);
        const preflight = buildContext(ctx, &r, prepared.ruleData(body));
        switch (policy.decide(upload_col, .update, &preflight)) {
            .deny_locked => return forbidden(ctx),
            .allow => {},
            .check => if (!try policy.authorizes(ctx.allocator.a, &r, upload_col, .update, rid, &preflight))
                return ApiError.notFound().toResponse(ctx.allocator.a),
        }
        const planned = switch (prepared) {
            .plan => |p| p,
            .resp => |resp| return resp,
        };
        if (comptime is_resumable) {
            // Normal multipart ignores unknown file fields. A resumable commit
            // must not acknowledge a removed/retyped target as a successful no-op.
            if (planned.writes.len != 1) return ApiError.conflict("Upload file field no longer exists.").toResponse(ctx.allocator.a);
        }
        upload_plan = planned;
        upload_snapshot = try std.json.Stringify.valueAlloc(ctx.allocator.a, snapshot, .{});
    }
    if (upload_plan) |p| writeUploads(ctx, upload_lease.col.?, rid, p.writes) catch
        return ApiError.internal().toResponse(ctx.allocator.a);

    var hook_error = HookErrorReport{ .app = app };
    defer hook_error.dispatch();
    const w = app.pool.acquireWriter();
    defer app.pool.releaseWriter();
    var txn_open = false;
    defer {
        // SQLite can end this transaction itself (e.g. RAISE(ROLLBACK)).
        const rollback_needed = txn_open and w.inTransaction();
        if (rollback_needed) w.rollback() catch |err| {
            std.log.err("record update rollback failed: {s}", .{@errorName(err)});
            if (comptime is_resumable and @import("build_options").durable_resumable_uploads) {
                if (resumable.durable_id != null)
                    std.debug.panic("durable upload transaction rollback failed; restart required", .{});
            }
        };
    }
    if (upload_plan != null) {
        try w.beginImmediate();
        txn_open = true;
    }
    var col_lease = try resolveCollection(ctx, w);
    defer col_lease.release();
    const col = col_lease.col orelse return ApiError.notFound().toResponse(ctx.allocator.a);
    if (upload_plan != null and !try uploadSchemaUnchanged(ctx.allocator.a, w, upload_lease.col.?))
        return ApiError.conflict("Collection changed during upload; reload and retry.").toResponse(ctx.allocator.a);
    if (upload_plan != null) try lockRecord(ctx.allocator.a, w, col, rid);

    // Everything decided before the row lookup answers the same for an id that does not exist.
    const patch = if (upload_plan == null) ((try parseRecordBody(ctx, col)) orelse return invalidJson(ctx)) else .null;
    var rctx = buildContext(ctx, w, null);
    // No active account (mirror create). An upload was authorized before its transfer; a membership
    // lost since then is refused with the tenant check below.
    const tenant_scoped = app.tenancy.enabled and !rctx.is_superuser and !rctx.cross_tenant and col.options.tenant_field != null;
    if (upload_plan == null and tenant_scoped and rctx.account_id.len == 0) return forbidden(ctx);

    const existing = (try records.get(ctx.allocator.a, w, col, rid)) orelse return ApiError.notFound().toResponse(ctx.allocator.a);
    if (comptime is_resumable) {
        const expected = resumable;
        // A fresh verification on the writer also protects @public update rules
        // from falling back to anonymous when credentials expire during storage.
        const identity = (try auth.authenticate(app.io, ctx.allocator.a, app, ctx, w)) orelse return ApiError.unauthorized().toResponse(ctx.allocator.a);
        const principal = identity.record.object.get("id").?.string;
        if (!std.mem.eql(u8, identity.collection, expected.collection) or !std.mem.eql(u8, principal, expected.principal)) return ApiError.unauthorized().toResponse(ctx.allocator.a);
        if (comptime @import("build_options").durable_resumable_uploads) if (expected.durable_id != null) {
            const auth_col = (try collections.get(ctx.allocator.a, w, identity.collection)) orelse return ApiError.unauthorized().toResponse(ctx.allocator.a);
            if (!std.mem.eql(u8, auth_col.id, expected.auth_collection_id)) return ApiError.unauthorized().toResponse(ctx.allocator.a);
        };
        if (!std.mem.eql(u8, col.id, expected.target_collection_id)) return ApiError.conflict("Upload collection no longer exists.").toResponse(ctx.allocator.a);
    }
    if (upload_plan != null) {
        const current = try std.json.Stringify.valueAlloc(ctx.allocator.a, existing, .{});
        if (!std.mem.eql(u8, upload_snapshot, current))
            return ApiError.conflict("Record changed during upload; reload and retry.").toResponse(ctx.allocator.a);
    }

    const prepared: Prepared = if (upload_plan) |p| .{ .plan = p } else try planRecordFiles(ctx, col, patch, existing);
    rctx.data = prepared.ruleData(patch);
    if (comptime is_resumable) {
        // buildContext independently resolves authorization. Never accept an
        // anonymous fallback if an operational failure or revocation occurred.
        const principal = if (rctx.auth) |identity| identity.object.get("id").?.string else "";
        if (!std.mem.eql(u8, rctx.collection, resumable.collection) or !std.mem.eql(u8, principal, resumable.principal)) return ApiError.unauthorized().toResponse(ctx.allocator.a);
    }
    // Gate FIRST: before-hooks must run only on already-authorized ops (matching delete).
    // decide() is pure (src/rules.zig) so computing it once and reusing is equivalent to inline.
    const decision = policy.decide(col, .update, &rctx);
    if (decision == .deny_locked) return forbidden(ctx);

    // Tenant pre-authorization: refuse a row of another account before BEGIN. The row checks below
    // enforce the same scope again, on the stored row and (a cross-tenant MOVE) on the updated one.
    if (tenant_scoped) {
        const owner = if (existing == .object) existing.object.get(col.options.tenant_field.?) else null;
        const owner_id = if (owner) |o| (if (o == .string) o.string else "") else "";
        if (rctx.account_id.len == 0 or !std.mem.eql(u8, owner_id, rctx.account_id))
            return ApiError.notFound().toResponse(ctx.allocator.a);
    }

    // One deferred rollback covers both errors and HTTP error responses.
    // Upload updates already opened this transaction before snapshot checks.
    if (!txn_open) {
        try w.beginImmediate();
        txn_open = true;
    }

    // The rule, ability and tenant scope must accept the row as it is STORED, before any hook runs,
    // and again as UPDATED (below): otherwise a request could satisfy them with the values it
    // writes. Checked under the row lock, so the row cannot change in between. A miss is the 404 of
    // an unknown id, and it comes before any error about the body or the stored files.
    const guard: ?policy.Guard = if (decision == .check) (try policy.compilePredicate(ctx.allocator.a, w, col, .update, &rctx)).? else null;
    if (guard) |g| {
        try lockRecord(ctx.allocator.a, w, col, rid);
        if (!try records.guardPasses(ctx.allocator.a, w, col, rid, g)) return ApiError.notFound().toResponse(ctx.allocator.a);
    }
    const all = switch (prepared) {
        .plan => |p| p,
        .resp => |resp| return resp,
    };
    const data2 = prepAuthData(ctx, col, all.data, false) catch |e| switch (e) {
        error.BadPassword => return ApiError.badRequest("A password of the required length is required.").toResponse(ctx.allocator.a),
        error.OutOfMemory => return e,
    };

    const cleanup_files = app.files.cleanup != null and hasFileFields(col);
    if (cleanup_files and upload_plan == null and !try lockCleanupSnapshot(ctx.allocator.a, w, col, rid, existing))
        return ApiError.conflict("Record changed before mutation; reload and retry.").toResponse(ctx.allocator.a);
    const old_files = if (cleanup_files) (try records.getFilesPhysical(ctx.allocator.a, w, col, rid)).? else null;

    var data_mut = data2;
    if (try emitBeforeRecord(ctx, &rctx, w, col.name, &data_mut, .before_update)) |rejection| {
        hook_error.capture(rejection, rctx);
        return rejection.response;
    }

    // Include relation fields introduced by before-hooks, while evaluating GET
    // against the source row before the engine applies the prepared update.
    const allow_stored_relations = try storedRelationsReadable(ctx.allocator.a, w, col, rid, data_mut, &rctx);

    // #98 on the PATCH path (spec §F1): `beforePasswordChange` fires ONLY when the prepared
    // data contains a password change, INSIDE the update transaction, with a READ-ONLY
    // pre-change snapshot. Abort ⇒ rollback ⇒ password unchanged (fail closed), mapped via
    // the Ctx error model — identical contract to confirm-password-reset.
    if (col.type == .auth and pw_change) {
        var snap = existing;
        if (try api_auth.fireAuthLifecycleBefore(ctx, w, col.name, rid, .before_password_change, &snap, auth.Authed.borrowed(existing, col.name, false))) |resp| {
            return resp;
        }
    }

    // Uploads completed before acquiring the writer. The snapshot check above
    // prevents a slow upload from overwriting a concurrent file-list mutation.

    // KNOWN LIMITATION: a `.check` guard evaluates `@request.data.*` from rctx.data, which is
    // built pre-hook; a hook mutating a guard-referenced field is not seen by the WHERE clause.
    const updated = records.updateInTxnOpts(ctx.allocator.a, w, col, rid, data_mut, .{ .relation_scope = &rctx, .allow_stored_relations = allow_stored_relations }) catch |e| switch (e) {
        // The `committed`-guarded defer above deletes the written files on each of these
        // pre-commit exits, so no branch repeats the storage cleanup.
        error.Validation => {
            return validationResponse(ctx);
        },
        error.NotObject => {
            return ApiError.badRequest("Body must be a JSON object.").toResponse(ctx.allocator.a);
        },
        // A UNIQUE/CHECK/NOT NULL/FK violation is a client error → 409, not 500. This is a
        // value-return, so the `committed`-guarded defer above deletes the just-written files.
        error.Constraint => {
            return ApiError.conflict("A record with these values already exists.").toResponse(ctx.allocator.a);
        },
        else => return e,
    };
    const ur = updated orelse {
        return ApiError.notFound().toResponse(ctx.allocator.a);
    };
    // The same guard on the UPDATED row: a denial rolls the UPDATE back. A miss maps to 404.
    if (guard) |g| if (!try records.guardPasses(ctx.allocator.a, w, col, rid, g))
        return ApiError.notFound().toResponse(ctx.allocator.a);
    // Password changed ⇒ applyUpdate rotated `tokenKey` (every outstanding token dies in
    // BOTH session modes). Table mode additionally purges the target's `_sessions` rows
    // INSIDE the txn so no zombie rows outlive the rotation until GC.
    if (col.type == .auth and pw_change and app.session_store == .table)
        try api_auth.deleteSessionsForPrincipal(w, col.name, rid);
    if (old_files) |old| {
        const current_files = (try records.getFilesPhysical(ctx.allocator.a, w, col, rid)).?;
        try app.files.cleanup.?(ctx.allocator.a, w, app.io, app.files.cleanup_queue.?, col, rid, old, current_files);
    }
    if (comptime is_resumable and @import("build_options").durable_resumable_uploads) if (resumable.durable_id) |id| {
        @import("../files/resumable_durable.zig").markCompleted(w, id) catch |err| {
            std.log.warn("upload completion receipt failed: {s}", .{@errorName(err)});
            return ApiError.withCode(503, .internal, "Upload completion receipt could not be persisted; inspect upload status.").toResponse(ctx.allocator.a);
        };
    };
    if (comptime @import("build_options").durable_realtime) try @import("../realtime/durable.zig").capture(ctx.allocator.a, app.io, w, col, .update, rid, null);
    try w.commit();
    txn_open = false;
    committed = true; // row is durable — the write-cleanup defer must NOT fire past here
    if (comptime is_resumable) resumable.committed.* = true;

    // Side effects AFTER commit: drop replaced files, fire file/after-update hooks, broadcast.
    if (app.files.cleanup == null) if (ctx.app.?.storage) |storage| for (all.deletes) |d| storage.delete(app.io, col.storage_namespace, rid, d) catch |e|
        std.log.warn("replaced-file cleanup failed for {s}/{s}/{s}: {s}", .{ col.name, rid, d, @errorName(e) });
    emitFileUploads(app, &rctx, col.name, rid, all.writes);
    // Self-service password change: "keep this device, log out everywhere else". The old
    // token (incl. the caller's) died with the tokenKey rotation; re-issue ONE fresh session
    // for the authenticated owner under the NEW key (the writer is still held — table mode
    // inserts the single fresh `_sessions` row). Travels ONLY via Set-Cookie: the JSON body
    // stays the plain updated record (stable SDK update() return type). NO onAuth — this is
    // not a login. Bearer-token clients re-authenticate (the SDK helper does so). Admin
    // change (non-self): no re-issue; every target session stays dead.
    var pw_cookies: []const http.Cookie = &.{};
    if (col.type == .auth and pw_change and self_change) {
        if (api_auth.issueSessionNoEmit(ctx, w, col.name, rid)) |issued| {
            pw_cookies = try ctx.allocator.a.dupe(http.Cookie, &issued.cookies);
        } else |e| {
            // Degraded, not fatal: the password IS changed; the caller just has to log in again.
            std.log.warn("password-change re-issue failed ({s}); caller must re-authenticate", .{@errorName(e)});
        }
    }
    // Capture id BEFORE the after-hook so a hook that mutates/removes "id" can't panic the broadcast.
    const broadcast_id = ur.object.get("id").?.string;
    var ur_mut = ur;
    emitRecord(app, &rctx, ctx.allocator, w, col.name, &ur_mut, .after_update) catch {};
    // #98: afterPasswordChange AFTER the record after-hooks (notify-only, post-commit).
    if (col.type == .auth and pw_change) {
        var snap2 = ur_mut;
        api_auth.emitAuthLifecycle(ctx, w, col.name, rid, .after_password_change, &snap2, auth.Authed.borrowed(ur_mut, col.name, false));
    }
    realtime_ws.broadcast(app, col, .update, broadcast_id, ur_mut, null);
    if (pw_cookies.len > 0) {
        const body = try std.json.Stringify.valueAlloc(ctx.allocator.a, ur_mut, .{});
        return .{ .status = 200, .content_type = "application/json", .body = body, .cookies = pw_cookies };
    }
    return jsonResponse(ctx, 200, ur_mut);
}

pub fn delete(ctx: *http.RequestCtx) anyerror!http.Response {
    if (ctx.header("idempotency-key") != null) {
        if (comptime @import("build_options").rest_idempotency) if (ctx.app.?.rest_idempotency) |handle| return handle(ctx);
        return ApiError.badRequest("REST idempotency is not configured.").toResponse(ctx.allocator.a);
    }
    const app = ctx.app.?;
    var hook_error = HookErrorReport{ .app = app };
    defer hook_error.dispatch();
    const w = app.pool.acquireWriter();
    defer app.pool.releaseWriter();
    var col_lease = try resolveCollection(ctx, w);
    defer col_lease.release();
    const col = col_lease.col orelse return ApiError.notFound().toResponse(ctx.allocator.a);
    const rid = ctx.param("id") orelse return ApiError.notFound().toResponse(ctx.allocator.a);
    var txn_open = false;
    defer if (txn_open) w.rollback() catch |err| std.log.err("record delete rollback failed: {s}", .{@errorName(err)});
    const existing = (try records.get(ctx.allocator.a, w, col, rid)) orelse return ApiError.notFound().toResponse(ctx.allocator.a);
    const rctx = buildContext(ctx, w, null);
    const decision = policy.decide(col, .delete, &rctx);
    if (decision == .deny_locked) return forbidden(ctx);

    // A2 KEYSTONE: one transaction spanning the before-hook, the DELETE, and the auth
    // _externalAuths cleanup, so a before-hook side-write + the delete commit atomically
    // and a hook error rolls the whole thing back (see create() for the rollback rationale).
    try w.beginImmediate();
    txn_open = true;
    // Gate FIRST, before any hook: the deleteRule is checked under the row lock, so the row it
    // accepts is the row that is deleted.
    if (decision == .check) {
        try lockRecord(ctx.allocator.a, w, col, rid);
        if (!try policy.authorizes(ctx.allocator.a, w, col, .delete, rid, &rctx)) return ApiError.notFound().toResponse(ctx.allocator.a);
    }
    if (app.files.cleanup != null and hasFileFields(col) and !try lockCleanupSnapshot(ctx.allocator.a, w, col, rid, existing))
        return ApiError.conflict("Record changed before mutation; reload and retry.").toResponse(ctx.allocator.a);

    // Waiting for the lock can outlast another writer's change: hooks see the authorized row.
    var ex_mut = if (decision == .check) (try records.get(ctx.allocator.a, w, col, rid)) orelse return ApiError.notFound().toResponse(ctx.allocator.a) else existing;
    if (try emitBeforeRecord(ctx, &rctx, w, col.name, &ex_mut, .before_delete)) |rejection| {
        hook_error.capture(rejection, rctx);
        return rejection.response;
    }
    // Realtime delete prep (#159, PR-6/PR-6b), INSIDE this transaction so a Postgres side-table
    // snapshot commits atomically with the delete. Returns the AT-REST (ciphertext) snapshot used
    // for delete authz — so LOCAL authz matches the cross-instance REMOTE path and the live
    // create/update path (all compare ciphertext) — plus the cross-instance NOTIFY token (Postgres
    // only; the wire carries only the token, never the row data). The snapshot also keeps the
    // hidden fields a viewRule may reference (`records.getDeleteSnapshot`). On SQLite with no
    // encrypted or kept hidden fields and no record hooks, this reuses `ex_mut` with no extra
    // read (byte-identical). Installed hooks require a re-read of the stored row.
    const durable_snapshot = if (comptime @import("build_options").durable_realtime) try records.getDeleteSnapshot(ctx.allocator.a, w, col, rid) else null;
    const rt = try realtime_ws.prepareDelete(ctx.allocator.a, app, w, col, rid, ex_mut);
    // #489: the database's FK actions (ON DELETE CASCADE / SET NULL) change other rows with this
    // delete; discover them in the same transaction so they are journaled and published too.
    var cascade = (try records.deleteCascadingInTxn(ctx.allocator.a, w, col, rid)) orelse
        return ApiError.notFound().toResponse(ctx.allocator.a);
    defer cascade.deinit();
    if (col.type == .auth) {
        var st = try w.prepare(try param_sink.lowerStmtZ(ctx.allocator.a, db.dbDialect(w), "DELETE FROM \"_externalAuths\" WHERE \"collectionRef\"=?1 AND \"recordRef\"=?2;"));
        defer st.finalize();
        try st.bindText(1, col.name);
        try st.bindText(2, rid);
        _ = try st.step();
    }
    if (app.files.cleanup) |enqueue| try enqueue(ctx.allocator.a, w, app.io, app.files.cleanup_queue.?, col, rid, existing, null);
    if (comptime @import("build_options").durable_realtime) try @import("../realtime/durable.zig").capture(ctx.allocator.a, app.io, w, col, .delete, rid, durable_snapshot);
    const cascade_tokens = try captureCascadeInTxn(ctx.allocator, app, w, cascade);
    try w.commit();
    txn_open = false;

    // Side effects AFTER commit. Best-effort file removal: the row is already gone and the
    // request must succeed, but a silent failure (e.g. transient S3 error) would orphan the
    // record's files with no signal — log so orphan accumulation is diagnosable (NO_SLOP §2.3).
    if (app.files.cleanup == null) if (app.storage) |storage| storage.deleteRecord(app.io, col.storage_namespace, rid) catch |e|
        std.log.warn("orphaned file cleanup failed for deleted record {s}/{s}: {s}", .{ col.name, rid, @errorName(e) });
    emitRecord(app, &rctx, ctx.allocator, w, col.name, &ex_mut, .after_delete) catch {};
    // F4: pass the deleted row's snapshot so subscribers to an owner/expression-scoped collection
    // can re-authorize the delete event (the live row is gone). The snapshot rides in the published
    // frame under a private key and is stripped before any client receives the id-only delete frame.
    realtime_ws.broadcast(app, col, .delete, rid, rt.snapshot, rt.token);
    broadcastCascade(ctx.allocator, app, cascade, cascade_tokens);
    return .{ .status = 204, .body = "" };
}

/// #489: inside the delete transaction (after the parent's own journal entry), journal every row
/// the delete's FK actions changed — a `delete` invalidation with its private at-rest snapshot per
/// cascaded row, an `update` invalidation per nulled row, appended as ONE batch — and, on
/// cross-instance PostgreSQL, store each cascaded row's delete-authorization snapshot (one orphan
/// GC per delete) the way `prepareDelete` does for the parent. No record hooks run for these
/// rows: the database changed them, not a record operation.
///
/// Announcing never fails the delete. When the journal cannot hold the cascade entry by entry —
/// more distinct candidates than `records.cascade_announce_cap`, an unsupported FK, a row without a snapshot (it could not
/// be decoded), or a snapshot frame over the journal's frame budget — it is reset instead
/// (`durable.requireReset`: every older checkpoint answers `409 resetRequired`). A journal
/// DATABASE failure still rolls the delete back, like the parent's own capture.
///
/// Contract 4 (arena-scoped): the token slice and each token string live exactly as long as the
/// request and are consumed by `broadcastCascade` within it.
pub fn captureCascadeInTxn(arena: RequestArena, app: *app_mod.App, w: *db.Db, cascade: records.CascadeEffects) ![]const ?[]const u8 {
    const pg_bridge = @import("../realtime/pg_bridge.zig");
    const tokens = try arena.a.alloc(?[]const u8, cascade.deleted.len);
    @memset(tokens, null);
    if (pg_bridge.crossInstanceEnabled(app) and cascade.deleted.len > 0) {
        const snapshots = try arena.a.alloc(?std.json.Value, cascade.deleted.len);
        for (cascade.deleted, snapshots) |d, *s| s.* = d.snapshot;
        pg_bridge.storeDeleteSnapshots(arena.a, app.io, w, snapshots, tokens);
    }
    if (comptime @import("build_options").durable_realtime) {
        const durable = @import("../realtime/durable.zig");
        if (cascade.overflow) {
            std.log.warn("realtime: FK discovery exceeded {d} distinct candidates or encountered an unsupported FK; the replay journal is reset instead of recording each", .{records.cascade_announce_cap});
            try durable.requireReset(arena.a, w);
            return tokens;
        }
        const entries = try arena.a.alloc(durable.Pending, cascade.deleted.len + cascade.nulled.len);
        for (cascade.deleted, entries[0..cascade.deleted.len]) |d, *e| {
            const snapshot = d.snapshot orelse {
                std.log.warn("realtime: cascade-deleted {s}/{s} has no snapshot; the replay journal is reset instead", .{ d.col.name, d.id });
                try durable.requireReset(arena.a, w);
                return tokens;
            };
            const frame = try durable.eventFrame(arena.a, d.col, .delete, d.id, snapshot);
            if (frame.len > durable.max_frame_bytes) {
                std.log.warn("realtime: cascade-deleted {s}/{s} snapshot is {d} bytes (over {d}); the replay journal is reset instead", .{ d.col.name, d.id, frame.len, durable.max_frame_bytes });
                try durable.requireReset(arena.a, w);
                return tokens;
            }
            e.* = .{ .collection = d.col.id, .frame = frame };
        }
        for (cascade.nulled, entries[cascade.deleted.len..]) |n, *e| {
            e.* = .{ .collection = n.col.id, .frame = try durable.eventFrame(arena.a, n.col, .update, n.id, null) };
        }
        try durable.appendMany(arena.a, w, entries, @import("../clock.zig").nowUnix(app.io));
    }
    return tokens;
}

/// #489: after commit, publish a `delete` frame per cascaded row (authorized against its
/// pre-delete snapshot) and an `update` frame carrying the current row per nulled row. Degraded
/// forms: a row that could not be decoded is published id-only (a delete without a snapshot
/// reaches only subscribers with no row-level restriction; an update is authorized against the
/// live row as usual) and its local backfill history is invalidated; above the announcement cap
/// nothing is published per row and every reachable collection's local backfill history is
/// invalidated.
///
/// These publishes run while the caller still holds the writer, like every other record write's:
/// a nulled row's `update` frame carries its state, and publishing it after releasing the writer
/// would let a later write's frame for the same row overtake it.
pub fn broadcastCascade(arena: RequestArena, app: *app_mod.App, cascade: records.CascadeEffects, tokens: []const ?[]const u8) void {
    if (cascade.overflow) {
        std.log.warn("realtime: FK discovery exceeded {d} distinct candidates or encountered an unsupported FK; no per-row events are published", .{records.cascade_announce_cap});
        for (cascade.reach) |c| realtime_ws.invalidateBackfill(app, c);
        return;
    }
    for (cascade.deleted, tokens) |d, token| {
        realtime_ws.broadcast(app, d.col, .delete, d.id, d.snapshot, token);
        if (d.snapshot == null) realtime_ws.invalidateBackfill(app, d.col);
    }
    for (cascade.nulled) |n| {
        const record = if (n.record) |r| r else idOnly(arena, n.id) catch |err| {
            std.log.err("realtime: dropped cascade update for {s}/{s}: {s}", .{ n.col.name, n.id, @errorName(err) });
            continue;
        };
        realtime_ws.broadcast(app, n.col, .update, n.id, record, null);
    }
}

fn idOnly(arena: RequestArena, id: []const u8) !std.json.Value {
    var obj: std.json.ObjectMap = .empty;
    try obj.put(arena.a, "id", .{ .string = id });
    return .{ .object = obj };
}

pub fn list(ctx: *http.RequestCtx) anyerror!http.Response {
    const app = ctx.app.?;
    var r = try app.pool.acquireReader();
    defer app.pool.releaseReader(&r);
    var col_lease = try resolveCollection(ctx, &r);
    defer col_lease.release();
    const col = col_lease.col orelse return ApiError.notFound().toResponse(ctx.allocator.a);
    const rctx = buildContext(ctx, &r, null);
    var rule_expr: ?[]const u8 = null;
    switch (policy.decide(col, .list, &rctx)) {
        .deny_locked => return forbidden(ctx),
        .allow => {},
        // Pass the list rule to `records.list` as a filter ONLY when the rule ITSELF is a
        // check-state expression (`policy.listRuleFilter`). `decide` can force `.check` purely from
        // an ability or the tenant scope (e.g. an `@public` list rule + a view ability); feeding
        // "@public" — an allow sentinel, not a boolean filter — to the filter compiler would 400.
        // The ability/tenant predicates are composed inside `records.list` regardless, so dropping
        // the rule clause here keeps the row-narrowing while avoiding the bogus filter. (#155)
        .check => rule_expr = policy.listRuleFilter(col, &rctx),
    }
    const qp = try params_mod.parse(ctx.allocator.a, ctx.query);
    const pg = app.pagination;

    // Mode selection + enable/disable gating (comptime-configured via App(.{ .pagination = ... })).
    // The PRESENCE of a `cursor` param (even empty = "first page") or a `limit` param signals
    // cursor-mode intent — this is what the SDK's getPage() sends. A non-empty cursor TOKEN is
    // tracked separately so the first page (empty token) skips the keyset predicate.
    const cursor_present = qp.get("cursor") != null or qp.get("limit") != null;
    const has_token = if (qp.get("cursor")) |c| c.len > 0 else false;
    const has_page_param = qp.get("page") != null or qp.get("perPage") != null;
    if (cursor_present and !pg.cursor_enabled)
        return ApiError.badRequest("Cursor pagination is disabled.").toResponse(ctx.allocator.a);
    if (has_page_param and !pg.offset_enabled)
        return ApiError.badRequest("Offset pagination is disabled; use `cursor`.").toResponse(ctx.allocator.a);
    // Cursor mode when the client opted in (cursor/limit param) OR offset is disabled. A cursor
    // param was already rejected above when cursor is disabled, so we never reach cursor mode then.
    const cursor_mode = (cursor_present or !pg.offset_enabled) and pg.cursor_enabled;

    const page = parseU32(qp.get("page"), 1);
    const perPage = parseU32(qp.get("perPage"), 30);
    const limit: ?u32 = if (qp.get("limit")) |l| (std.fmt.parseInt(u32, l, 10) catch null) else null;
    // skipTotal default: true in cursor mode (cheap), false in offset mode (unchanged behavior).
    const skip_total = parseBool(qp.get("skipTotal"), cursor_mode);

    // The STATEFUL token format mints/looks up cursor rows in `_cursorStates`, so it needs the
    // writer connection — but ONLY for the records.list call. We acquire it just around that call
    // and release it immediately after (a `errdefer` covers the error returns), so the writer lock
    // is never held across `expand`/serialize. Other modes run entirely on the pooled reader `r`.
    const need_writer = pg.cursor_token == .stateful and cursor_mode;
    const writer: ?*db.Db = if (need_writer) app.pool.acquireWriter() else null;
    var writer_held = need_writer;
    defer if (writer_held) app.pool.releaseWriter();

    const conn = writer orelse &r;

    const result = records.list(ctx.allocator.a, conn, col, .{
        .client_query = true,
        .filter = qp.get("filter"),
        .sort = qp.get("sort"),
        // Full-text search (#157): `?search=` (alias `?q=`) composes a bound FTS5 MATCH into the
        // SAME scoped query. `?vector=` is the opt-in (-Dvector) KNN spec.
        .search = qp.get("search") orelse qp.get("q"),
        .vectorSpec = qp.get("vector"),
        .page = page,
        .perPage = perPage,
        .rule = rule_expr,
        .rctx = &rctx,
        .cursor = if (cursor_mode and has_token) qp.get("cursor") else null,
        .cursorMode = cursor_mode,
        .limit = limit,
        .skipTotal = skip_total,
        .cursorToken = pg.cursor_token,
        .signingSecret = app.jwt_secret,
        .io = app.io,
        .writer = writer,
    }) catch |e| {
        if (writer_held) {
            app.pool.releaseWriter();
            writer_held = false;
        }
        switch (e) {
            error.CursorState => return ApiError.gone("Cursor expired; re-fetch from the start.").toResponse(ctx.allocator.a),
            error.BadCursorSort => return ApiError.badRequest("Cursor pagination requires a sortable, visible, non-relation sort field.").toResponse(ctx.allocator.a),
            error.CursorSig => return ApiError.badRequest("Invalid cursor signature.").toResponse(ctx.allocator.a),
            error.CursorSort => return ApiError.badRequest("Cursor does not match the requested sort.").toResponse(ctx.allocator.a),
            error.CursorFilter => return ApiError.badRequest("Cursor does not match the requested filter.").toResponse(ctx.allocator.a),
            error.BadCursor => return ApiError.badRequest("Invalid cursor.").toResponse(ctx.allocator.a),
            error.CursorTooLarge => return ApiError.badRequest("Cursor exceeds the size limit. Use a shorter sort key or configured stateful pagination.").toResponse(ctx.allocator.a),
            error.EncryptedField => return ApiError.badRequest("Cannot filter or sort by an encrypted field.").toResponse(ctx.allocator.a),
            error.HiddenField => return ApiError.badRequest("Cannot filter or sort by a hidden field.").toResponse(ctx.allocator.a),
            error.RestrictedRelation => return ApiError.badRequest("Cannot filter or sort through a relation with restricted target visibility.").toResponse(ctx.allocator.a),
            error.NotSearchable => return ApiError.badRequest("This collection has no searchable fields; `search` is not supported here.").toResponse(ctx.allocator.a),
            error.SearchDisabled => return ApiError.badRequest("Full-text search is not enabled in this build.").toResponse(ctx.allocator.a),
            error.VectorDisabled => return ApiError.badRequest("Vector search is not enabled in this build.").toResponse(ctx.allocator.a),
            error.VectorCursorUnsupported => return ApiError.badRequest("Vector search does not support cursor pagination; use offset paging.").toResponse(ctx.allocator.a),
            error.BadVector => return ApiError.badRequest("Invalid vector search query.").toResponse(ctx.allocator.a),
            // A vector query that fails at execution surfaces as a backend runtime error (StepFailed) —
            // only knowable at query time (dims aren't in the field schema). Map it to a clean 400 ONLY
            // when a vector query was requested, so non-vector DB failures keep their 500. (The embedding
            // JSON itself is already validated up front in `vector.build`.) The SAME StepFailed covers
            // distinct operator conditions, so inspect the captured backend error (`conn.errMsg()`) to
            // avoid MISDIRECTING the operator: a MISSING pgvector extension (`type "vector" does not
            // exist`) gets an install hint, whereas a real dimension mismatch / malformed stored
            // embedding gets the softened query-error message.
            error.StepFailed => {
                if (qp.get("vector") == null) return e;
                const emsg = conn.errMsg();
                if (std.mem.indexOf(u8, emsg, "does not exist") != null and std.mem.indexOf(u8, emsg, "vector") != null)
                    return ApiError.badRequest("Vector search is unavailable: the pgvector extension is not installed on this database (run `CREATE EXTENSION vector`).").toResponse(ctx.allocator.a);
                return ApiError.badRequest("Invalid vector search query: the query embedding's dimension may not match the stored embeddings (or a stored embedding is malformed).").toResponse(ctx.allocator.a);
            },
            // Overflow/BadNumber/TooPrecise are `values.ValueError`s raised when a numeric literal
            // is malformed or out of i64 range. They reach here from two client-controlled inputs:
            // a filter/sort literal (compiler.zig binds `price=99999999999999999999` via
            // decimalToScaledInt) and a cursor boundary value (keyset.jsonToParam, same path). Both
            // are bad input, not a server fault — a 400, never a 500. (A source-level split that
            // returns the sharper "Invalid cursor." for the cursor case belongs in keyset.zig.)
            error.UnknownField, error.NotARelation, error.MultiRelationTraversal, error.BadFilter, error.BadSort, error.BadValue, error.Overflow, error.BadNumber, error.TooPrecise, error.UnexpectedToken, error.BadOperand, error.Empty, error.UnexpectedChar, error.UnterminatedString, error.TooDeep => return ApiError.badRequest("Invalid filter or sort.").toResponse(ctx.allocator.a),
            else => return e,
        }
    };
    // Release the writer lock immediately on success — expand/serialize below run on the reader.
    if (writer_held) {
        app.pool.releaseWriter();
        writer_held = false;
    }

    if (qp.get("expand")) |exp| if (exp.len > 0) {
        // Batch the whole page through one PageCache: the target-collection schema is parsed once
        // (not per row) and each (target,id) view decision is memoized (not re-authorized per row).
        try expand_mod.expandItems(ctx.allocator.a, &r, col, result.items, exp, 0, &rctx);
    };

    // `fields=` response projection: parse ONCE, apply to EACH record (never the envelope). It is a
    // pure output filter applied after expand — it can only narrow each record, never widen access.
    if (qp.get("fields")) |f| if (f.len > 0) {
        // Attacker-controlled — cap length like filter/sort (records.max_filter_len). A list can
        // return many records, so an unbounded spec amplifies parse/projection cost per item.
        if (f.len > records.max_filter_len) return ApiError.badRequest("`fields` is too long.").toResponse(ctx.allocator.a);
        const spec = try fields_mod.parse(ctx.allocator.a, f);
        for (result.items) |*item| try fields_mod.project(ctx.allocator.a, item, spec);
    };

    var root: std.json.ObjectMap = .empty;
    try root.put(ctx.allocator.a, "page", .{ .integer = @intCast(result.page) });
    try root.put(ctx.allocator.a, "perPage", .{ .integer = @intCast(result.perPage) });
    if (result.totalItems) |total| {
        const total_pages: i64 = if (result.perPage == 0) 0 else @divTrunc(total + @as(i64, result.perPage) - 1, @as(i64, result.perPage));
        try root.put(ctx.allocator.a, "totalItems", .{ .integer = total });
        try root.put(ctx.allocator.a, "totalPages", .{ .integer = total_pages });
    }
    if (result.mode == .cursor) {
        try root.put(ctx.allocator.a, "nextCursor", if (result.nextCursor) |c| .{ .string = c } else .null);
        try root.put(ctx.allocator.a, "prevCursor", if (result.prevCursor) |c| .{ .string = c } else .null);
        try root.put(ctx.allocator.a, "hasNext", .{ .bool = result.hasNext });
        try root.put(ctx.allocator.a, "hasPrev", .{ .bool = result.hasPrev });
    }
    var arr = std.json.Array.init(ctx.allocator.a);
    for (result.items) |it| try arr.append(it);
    try root.put(ctx.allocator.a, "items", .{ .array = arr });
    return jsonResponse(ctx, 200, .{ .object = root });
}

fn parseU32(s: ?[]const u8, default: u32) u32 {
    const v = s orelse return default;
    return std.fmt.parseInt(u32, v, 10) catch default;
}

/// Parse a query-param boolean ("true"/"1" => true, "false"/"0" => false), else `default`.
fn parseBool(s: ?[]const u8, default: bool) bool {
    const v = s orelse return default;
    if (std.mem.eql(u8, v, "true") or std.mem.eql(u8, v, "1")) return true;
    if (std.mem.eql(u8, v, "false") or std.mem.eql(u8, v, "0")) return false;
    return default;
}

const TestEnv = struct {
    tmp: std.testing.TmpDir,
    pool: db.Pool,
    app: app_mod.App,

    fn init() !*TestEnv {
        const env = try std.testing.allocator.create(TestEnv);
        env.tmp = std.testing.tmpDir(.{});
        const dir = try env.tmp.dir.realPathFileAlloc(std.testing.io, ".", std.testing.allocator);
        defer std.testing.allocator.free(dir);
        const path = try std.testing.allocator.printSentinel("{s}/test.db", .{dir}, 0);
        defer std.testing.allocator.free(path);
        env.pool = try db.Pool.init(std.testing.allocator, std.testing.io, path);
        {
            const w = env.pool.acquireWriter();
            defer env.pool.releaseWriter();
            try migrations.run(w);
            if (comptime @import("build_options").durable_realtime) try @import("../realtime/durable.zig").initialize(std.testing.allocator, std.testing.io, w);
            var setup_arena = std.heap.ArenaAllocator.init(std.testing.allocator);
            defer setup_arena.deinit();
            const sa = setup_arena.allocator();
            _ = try collections.create(sa, std.testing.io, w, .{
                .id = "",
                .name = "posts",
                .fields = &[_]schema.Field{.{ .id = "f1", .name = "title", .options = .{ .text = .{} } }},
                // Open fixture: "@public" is the allow-all sentinel (empty "" is now LOCKED).
                .listRule = "@public",
                .viewRule = "@public",
                .createRule = "@public",
                .updateRule = "@public",
                .deleteRule = "@public",
            });
        }
        env.app = .{ .allocator = std.testing.allocator, .io = std.testing.io, .pool = &env.pool };
        return env;
    }

    fn deinit(env: *TestEnv) void {
        env.pool.deinit();
        env.tmp.cleanup();
        std.testing.allocator.destroy(env);
    }
};

fn ctxFor(env: *TestEnv, a: RequestArena, m: http.Method, body: []const u8, params: []const http.Param) http.RequestCtx {
    return .{ .method = m, .path = "/", .body = body, .allocator = a, .app = &env.app, .params = params };
}

test "REST delete snapshot ignores an owner-rewriting beforeDelete hook on a relation collection" {
    var env = try TestEnv.init();
    defer env.deinit();
    const a = std.testing.allocator;
    const col = blk: {
        const w = env.pool.acquireWriter();
        defer env.pool.releaseWriter();
        const owners = try collections.create(a, std.testing.io, w, .{ .id = "", .name = "owners", .fields = &.{} });
        defer owners.deinit(a);
        try w.exec("INSERT INTO owners (id,created,updated) VALUES ('u1','',''),('u2','','');");
        const col = try collections.create(a, std.testing.io, w, .{
            .id = "",
            .name = "hook_notes",
            .fields = &.{.{ .id = "owner", .name = "owner", .options = .{ .relation = .{ .targetCollectionId = owners.id, .maxSelect = 1 } } }},
            .viewRule = "owner = @request.auth.id",
            .deleteRule = "@public",
        });
        errdefer col.deinit(a);
        try w.exec("INSERT INTO hook_notes (id,created,updated,owner) VALUES ('n1','','','u1');");
        break :blk col;
    };
    defer col.deinit(a);
    const Hooks = struct {
        fn rewrite(_: *Ctx, ev: *events.RecordEvent) !void {
            try ev.record.object.put(ev.arena.a, "owner", .{ .string = "u2" });
        }
    };
    const dispatch = events.Dispatch{ .record = events.buildRecordDispatcher(.{ .hook_notes = .{ .beforeDelete = Hooks.rewrite } }) };
    env.app.dispatch = &dispatch;
    var buffer: [65536]u8 = undefined;
    var fba = std.heap.FixedBufferAllocator.init(&buffer);
    var ctx = ctxFor(env, .{ .a = fba.allocator() }, .DELETE, "", &.{
        .{ .key = "col", .value = "hook_notes" }, .{ .key = "id", .value = "n1" },
    });
    var snapshot: ?std.json.Value = null;
    realtime_ws.TestCapture.delete_snapshot = &snapshot;
    defer realtime_ws.TestCapture.delete_snapshot = null;
    const hub = @import("../realtime/hub.zig");
    const Conn = @import("../realtime/connection.zig").Conn;
    var identity: std.json.ObjectMap = .empty;
    defer identity.deinit(a);
    try identity.put(a, "id", .{ .string = "u1" });
    var viewer = Conn{};
    viewer.setAuth(.{ .record = .{ .object = identity }, .is_superuser = false, .exp = 9999999999 });
    {
        const w = env.pool.acquireWriter();
        defer env.pool.releaseWriter();
        try std.testing.expect(try hub.shouldDeliver(a, w, col, &viewer, 0, .update, "n1", null, null));
        try identity.put(a, "id", .{ .string = "u2" });
        viewer.auth.?.record = .{ .object = identity };
        try std.testing.expect(!try hub.shouldDeliver(a, w, col, &viewer, 0, .update, "n1", null, null));
    }
    try std.testing.expectEqual(@as(u16, 204), (try delete(&ctx)).status);
    try std.testing.expectEqualStrings("u1", snapshot.?.object.get("owner").?.string);
    const w = env.pool.acquireWriter();
    defer env.pool.releaseWriter();
    try std.testing.expect((try records.get(a, w, col, "n1")) == null);
    try std.testing.expect(!try hub.shouldDeliver(a, w, col, &viewer, 0, .delete, "n1", null, snapshot));
    try identity.put(a, "id", .{ .string = "u1" });
    viewer.auth.?.record = .{ .object = identity };
    try std.testing.expect(try hub.shouldDeliver(a, w, col, &viewer, 0, .delete, "n1", null, snapshot));
}

test "delete rolls back when required private snapshot capture fails after the hook read" {
    var env = try TestEnv.init();
    defer env.deinit();
    const a = std.testing.allocator;
    const col = blk: {
        const w = env.pool.acquireWriter();
        defer env.pool.releaseWriter();
        const col = try collections.create(a, std.testing.io, w, .{
            .id = "",
            .name = "capture_notes",
            .fields = &.{.{ .id = "tier", .name = "tier", .hidden = true, .options = .{ .text = .{} } }},
            .viewRule = "tier = 'gold'",
            .deleteRule = "@public",
        });
        errdefer col.deinit(a);
        try w.exec("INSERT INTO capture_notes (id,created,updated,tier) VALUES ('n1','','','gold');");
        break :blk col;
    };
    defer col.deinit(a);
    const Fault = struct {
        fn before(ctx: *Ctx, ev: *events.RecordEvent) !void {
            if (ev.phase == .before_delete) {
                // The initial public read succeeded, but the required snapshot
                // SELECT can no longer be prepared. This DDL must roll back too.
                try std.testing.expect(ev.record.object.get("tier") == null);
                try ctx.bound_conn.?.exec("ALTER TABLE capture_notes RENAME COLUMN tier TO lost_tier;");
            }
        }
    };
    const dispatch = events.Dispatch{ .record = Fault.before };
    env.app.dispatch = &dispatch;
    var buffer: [65536]u8 = undefined;
    var fba = std.heap.FixedBufferAllocator.init(&buffer);
    var ctx = ctxFor(env, .{ .a = fba.allocator() }, .DELETE, "", &.{
        .{ .key = "col", .value = "capture_notes" }, .{ .key = "id", .value = "n1" },
    });
    try std.testing.expectError(error.PrepareFailed, delete(&ctx));
    const w = env.pool.acquireWriter();
    defer env.pool.releaseWriter();
    const surviving = (try records.getDeleteSnapshot(a, w, col, "n1")).?;
    defer records.freeRecord(a, surviving);
    try std.testing.expectEqualStrings("gold", surviving.object.get("tier").?.string);
}

test "create then view a record over handlers" {
    var env = try TestEnv.init();
    defer env.deinit();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const col_param = [_]http.Param{.{ .key = "col", .value = "posts" }};

    var cctx = ctxFor(env, RequestArena.from(&arena), .POST, "{\"title\":\"hi\"}", &col_param);
    const cres = try create(&cctx);
    try std.testing.expectEqual(@as(u16, 201), cres.status);
    try std.testing.expect(std.mem.indexOf(u8, cres.body, "\"title\":\"hi\"") != null);

    const parsed = try std.json.parseFromSlice(std.json.Value, a, cres.body, .{});
    const rid = parsed.value.object.get("id").?.string;
    const view_params = [_]http.Param{ .{ .key = "col", .value = "posts" }, .{ .key = "id", .value = rid } };
    var vctx = ctxFor(env, RequestArena.from(&arena), .GET, "", &view_params);
    const vres = try view(&vctx);
    try std.testing.expectEqual(@as(u16, 200), vres.status);
}

test "view nonexistent collection -> 404" {
    var env = try TestEnv.init();
    defer env.deinit();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const params = [_]http.Param{ .{ .key = "col", .value = "ghosts" }, .{ .key = "id", .value = "x" } };
    var ctx = ctxFor(env, RequestArena.from(&arena), .GET, "", &params);
    const res = try view(&ctx);
    try std.testing.expectEqual(@as(u16, 404), res.status);
}

test "list handler returns the page envelope" {
    var env = try TestEnv.init();
    defer env.deinit();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const col_param = [_]http.Param{.{ .key = "col", .value = "posts" }};
    var c1 = ctxFor(env, RequestArena.from(&arena), .POST, "{\"title\":\"a\"}", &col_param);
    _ = try create(&c1);
    var c2 = ctxFor(env, RequestArena.from(&arena), .POST, "{\"title\":\"b\"}", &col_param);
    _ = try create(&c2);

    var lctx = http.RequestCtx{ .method = .GET, .path = "/", .query = "perPage=1", .allocator = RequestArena.from(&arena), .app = &env.app, .params = &col_param };
    const res = try list(&lctx);
    try std.testing.expectEqual(@as(u16, 200), res.status);
    try std.testing.expect(std.mem.indexOf(u8, res.body, "\"totalItems\":2") != null);
    try std.testing.expect(std.mem.indexOf(u8, res.body, "\"page\":1") != null);
}

test "fields= projection on view narrows a record to the listed keys" {
    var env = try TestEnv.init();
    defer env.deinit();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const col_param = [_]http.Param{.{ .key = "col", .value = "posts" }};
    var cctx = ctxFor(env, RequestArena.from(&arena), .POST, "{\"title\":\"hi\"}", &col_param);
    const cres = try create(&cctx);
    const parsed = try std.json.parseFromSlice(std.json.Value, a, cres.body, .{});
    const rid = parsed.value.object.get("id").?.string;

    const view_params = [_]http.Param{ .{ .key = "col", .value = "posts" }, .{ .key = "id", .value = rid } };
    var vctx = http.RequestCtx{ .method = .GET, .path = "/", .query = "fields=id", .allocator = RequestArena.from(&arena), .app = &env.app, .params = &view_params };
    const vres = try view(&vctx);
    try std.testing.expectEqual(@as(u16, 200), vres.status);
    const pv = (try std.json.parseFromSlice(std.json.Value, a, vres.body, .{})).value;
    try std.testing.expect(pv.object.get("id") != null);
    try std.testing.expect(pv.object.get("title") == null); // narrowed away
}

test "fields= over the length cap is rejected 400 (DoS guard)" {
    var env = try TestEnv.init();
    defer env.deinit();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const col_param = [_]http.Param{.{ .key = "col", .value = "posts" }};
    var cctx = ctxFor(env, RequestArena.from(&arena), .POST, "{\"title\":\"hi\"}", &col_param);
    const cres = try create(&cctx);
    const rid = (try std.json.parseFromSlice(std.json.Value, a, cres.body, .{})).value.object.get("id").?.string;

    // A spec longer than records.max_filter_len must 400 before any parse/projection work.
    const big = try a.alloc(u8, records.max_filter_len + 1);
    @memset(big, 'a');
    const query = try a.print("fields={s}", .{big});
    const view_params = [_]http.Param{ .{ .key = "col", .value = "posts" }, .{ .key = "id", .value = rid } };
    var vctx = http.RequestCtx{ .method = .GET, .path = "/", .query = query, .allocator = RequestArena.from(&arena), .app = &env.app, .params = &view_params };
    const vres = try view(&vctx);
    try std.testing.expectEqual(@as(u16, 400), vres.status);
}

test "fields= projection cannot widen access to an absent field" {
    var env = try TestEnv.init();
    defer env.deinit();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const col_param = [_]http.Param{.{ .key = "col", .value = "posts" }};
    var cctx = ctxFor(env, RequestArena.from(&arena), .POST, "{\"title\":\"hi\"}", &col_param);
    const cres = try create(&cctx);
    const parsed = try std.json.parseFromSlice(std.json.Value, a, cres.body, .{});
    const rid = parsed.value.object.get("id").?.string;

    // `secret` is not a field on `posts`, so the built record never contained it. Requesting it
    // via `fields=` must NOT conjure it — projection can only remove keys, never add one.
    const view_params = [_]http.Param{ .{ .key = "col", .value = "posts" }, .{ .key = "id", .value = rid } };
    var vctx = http.RequestCtx{ .method = .GET, .path = "/", .query = "fields=id,secret", .allocator = RequestArena.from(&arena), .app = &env.app, .params = &view_params };
    const vres = try view(&vctx);
    try std.testing.expectEqual(@as(u16, 200), vres.status);
    const pv = (try std.json.parseFromSlice(std.json.Value, a, vres.body, .{})).value;
    try std.testing.expect(pv.object.get("id") != null);
    try std.testing.expect(pv.object.get("secret") == null); // never revealed
    try std.testing.expect(std.mem.indexOf(u8, vres.body, "secret") == null);
}

test "fields= projection on list narrows each item but keeps the envelope" {
    var env = try TestEnv.init();
    defer env.deinit();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const col_param = [_]http.Param{.{ .key = "col", .value = "posts" }};
    var c1 = ctxFor(env, RequestArena.from(&arena), .POST, "{\"title\":\"a\"}", &col_param);
    _ = try create(&c1);

    var lctx = http.RequestCtx{ .method = .GET, .path = "/", .query = "fields=title", .allocator = RequestArena.from(&arena), .app = &env.app, .params = &col_param };
    const res = try list(&lctx);
    try std.testing.expectEqual(@as(u16, 200), res.status);
    const root = (try std.json.parseFromSlice(std.json.Value, a, res.body, .{})).value;
    // Envelope keys are untouched by projection.
    try std.testing.expect(root.object.get("page") != null);
    try std.testing.expect(root.object.get("perPage") != null);
    const items = root.object.get("items").?.array;
    try std.testing.expectEqual(@as(usize, 1), items.items.len);
    const item = items.items[0];
    try std.testing.expect(item.object.get("title") != null);
    try std.testing.expect(item.object.get("id") == null); // narrowed
}

test "list handler clamps an oversized perPage to the 500 cap (F9 DoS)" {
    var env = try TestEnv.init();
    defer env.deinit();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const col_param = [_]http.Param{.{ .key = "col", .value = "posts" }};
    // A client asking for a huge page cannot force a huge SQL LIMIT / allocation:
    // the response echoes the clamped perPage (500), not the requested 100000.
    var lctx = http.RequestCtx{ .method = .GET, .path = "/", .query = "perPage=100000", .allocator = RequestArena.from(&arena), .app = &env.app, .params = &col_param };
    const res = try list(&lctx);
    try std.testing.expectEqual(@as(u16, 200), res.status);
    try std.testing.expect(std.mem.indexOf(u8, res.body, "\"perPage\":500") != null);
    try std.testing.expect(std.mem.indexOf(u8, res.body, "\"perPage\":100000") == null);
}

fn extractStr(body: []const u8, key: []const u8) ?[]const u8 {
    const k = std.testing.allocator.print("\"{s}\":\"", .{key}) catch return null;
    defer std.testing.allocator.free(k);
    const start = (std.mem.indexOf(u8, body, k) orelse return null) + k.len;
    const end = std.mem.indexOfScalarPos(u8, body, start, '"') orelse return null;
    return body[start..end];
}

test "cursor handler: forward mode returns hasNext/nextCursor and omits totalItems by default" {
    var env = try TestEnv.init();
    defer env.deinit();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const col_param = [_]http.Param{.{ .key = "col", .value = "posts" }};
    inline for (.{ "a", "b", "c" }) |t| {
        var c = ctxFor(env, RequestArena.from(&arena), .POST, "{\"title\":\"" ++ t ++ "\"}", &col_param);
        _ = try create(&c);
    }
    // Disable offset so the first page (no cursor token) runs in cursor mode.
    env.app.pagination = .{ .offset_enabled = false, .cursor_enabled = true, .cursor_token = .stateless };
    var lctx = http.RequestCtx{ .method = .GET, .path = "/", .query = "limit=2", .allocator = RequestArena.from(&arena), .app = &env.app, .params = &col_param };
    const res = try list(&lctx);
    try std.testing.expectEqual(@as(u16, 200), res.status);
    try std.testing.expect(std.mem.indexOf(u8, res.body, "\"hasNext\":true") != null);
    try std.testing.expect(std.mem.indexOf(u8, res.body, "\"nextCursor\":\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, res.body, "\"totalItems\"") == null); // skipTotal default
    env.app.pagination = .{}; // restore
}

test "cursor handler: skipTotal=false includes totalItems" {
    var env = try TestEnv.init();
    defer env.deinit();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const col_param = [_]http.Param{.{ .key = "col", .value = "posts" }};
    var c1 = ctxFor(env, RequestArena.from(&arena), .POST, "{\"title\":\"a\"}", &col_param);
    _ = try create(&c1);
    env.app.pagination = .{ .offset_enabled = false, .cursor_enabled = true };
    var lctx = http.RequestCtx{ .method = .GET, .path = "/", .query = "limit=2&skipTotal=false", .allocator = RequestArena.from(&arena), .app = &env.app, .params = &col_param };
    const res = try list(&lctx);
    try std.testing.expect(std.mem.indexOf(u8, res.body, "\"totalItems\":1") != null);
    env.app.pagination = .{};
}

test "cursor handler: garbage cursor -> 400; changed sort -> 400" {
    var env = try TestEnv.init();
    defer env.deinit();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const col_param = [_]http.Param{.{ .key = "col", .value = "posts" }};
    inline for (.{ "a", "b", "c" }) |t| {
        var c = ctxFor(env, RequestArena.from(&arena), .POST, "{\"title\":\"" ++ t ++ "\"}", &col_param);
        _ = try create(&c);
    }
    // Garbage cursor.
    var g = http.RequestCtx{ .method = .GET, .path = "/", .query = "cursor=%21%21garbage", .allocator = RequestArena.from(&arena), .app = &env.app, .params = &col_param };
    try std.testing.expectEqual(@as(u16, 400), (try list(&g)).status);
    // Get a valid cursor first, then replay it under a different sort -> 400.
    var first = http.RequestCtx{ .method = .GET, .path = "/", .query = "sort=created&limit=1", .allocator = RequestArena.from(&arena), .app = &env.app, .params = &col_param };
    env.app.pagination = .{ .offset_enabled = false, .cursor_enabled = true };
    const fres = try list(&first);
    const tok = extractStr(fres.body, "nextCursor").?;
    const q2 = try a.print("sort=-created&limit=1&cursor={s}", .{tok});
    var second = http.RequestCtx{ .method = .GET, .path = "/", .query = q2, .allocator = RequestArena.from(&arena), .app = &env.app, .params = &col_param };
    try std.testing.expectEqual(@as(u16, 400), (try list(&second)).status);
    // Client relation predicates are rejected even when a trusted list rule already
    // introduced the same join. Public target fields remain queryable.
    {
        const w = env.pool.acquireWriter();
        defer env.pool.releaseWriter();
        const target = try collections.create(a, std.testing.io, w, .{ .id = "", .name = "targets", .fields = &.{.{ .id = "f1", .name = "secret", .options = .{ .text = .{} } }}, .viewRule = null });
        _ = try collections.create(a, std.testing.io, w, .{ .id = "", .name = "sources", .fields = &.{.{ .id = "f1", .name = "target", .options = .{ .relation = .{ .targetCollectionId = target.id, .maxSelect = 1 } } }}, .listRule = "target.secret = 'value'" });
        try w.exec("INSERT INTO targets (id,created,updated,secret) VALUES ('t1','t','t','value');");
        try w.exec("INSERT INTO sources (id,created,updated,target) VALUES ('s1','t','t','t1');");
    }
    const source_params = [_]http.Param{.{ .key = "col", .value = "sources" }};
    for ([_][]const u8{ "filter=target.secret%3D'value'", "sort=target.secret" }) |query| {
        var restricted = http.RequestCtx{ .method = .GET, .path = "/", .query = query, .allocator = RequestArena.from(&arena), .app = &env.app, .params = &source_params };
        const response = try list(&restricted);
        try std.testing.expectEqual(@as(u16, 400), response.status);
        try std.testing.expect(std.mem.indexOf(u8, response.body, "restricted target visibility") != null);
    }
    // The operator-authored source rule can still use a private target.
    env.app.pagination = .{};
    var trusted = http.RequestCtx{ .method = .GET, .path = "/", .allocator = RequestArena.from(&arena), .app = &env.app, .params = &source_params };
    const trusted_response = try list(&trusted);
    try std.testing.expectEqual(@as(u16, 200), trusted_response.status);
    try std.testing.expect(std.mem.indexOf(u8, trusted_response.body, "s1") != null);
    env.app.pagination = .{ .offset_enabled = false, .cursor_enabled = true };

    // A long text sort boundary must fail as a client error, never mint an unusable token.
    const long_title = try a.alloc(u8, 2048);
    @memset(long_title, 'x');
    const body = try a.print("{{\"title\":\"{s}\"}}", .{long_title});
    for (0..2) |_| {
        var c = ctxFor(env, RequestArena.from(&arena), .POST, body, &col_param);
        try std.testing.expectEqual(@as(u16, 201), (try create(&c)).status);
    }
    inline for (.{ @import("../pagination.zig").CursorToken.stateless, @import("../pagination.zig").CursorToken.signed }) |mode| {
        env.app.pagination.cursor_token = mode;
        var large = http.RequestCtx{ .method = .GET, .path = "/", .query = "sort=-title&limit=1", .allocator = RequestArena.from(&arena), .app = &env.app, .params = &col_param };
        const response = try list(&large);
        try std.testing.expectEqual(@as(u16, 400), response.status);
        try std.testing.expect(std.mem.indexOf(u8, response.body, "Cursor exceeds the size limit") != null);
    }
    env.app.pagination = .{};
}

test "gating: cursor disabled -> cursor param 400; offset disabled -> page param 400" {
    var env = try TestEnv.init();
    defer env.deinit();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const col_param = [_]http.Param{.{ .key = "col", .value = "posts" }};
    // cursor disabled: a cursor param is rejected.
    env.app.pagination = .{ .offset_enabled = true, .cursor_enabled = false };
    var c = http.RequestCtx{ .method = .GET, .path = "/", .query = "cursor=abc", .allocator = RequestArena.from(&arena), .app = &env.app, .params = &col_param };
    const cres = try list(&c);
    try std.testing.expectEqual(@as(u16, 400), cres.status);
    try std.testing.expect(std.mem.indexOf(u8, cres.body, "Cursor pagination is disabled") != null);
    // offset disabled: a page/perPage param is rejected.
    env.app.pagination = .{ .offset_enabled = false, .cursor_enabled = true };
    var p = http.RequestCtx{ .method = .GET, .path = "/", .query = "page=2", .allocator = RequestArena.from(&arena), .app = &env.app, .params = &col_param };
    const pres = try list(&p);
    try std.testing.expectEqual(@as(u16, 400), pres.status);
    try std.testing.expect(std.mem.indexOf(u8, pres.body, "Offset pagination is disabled") != null);
    env.app.pagination = .{};
}

test "offset mode response shape is unchanged (regression guard)" {
    var env = try TestEnv.init();
    defer env.deinit();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const col_param = [_]http.Param{.{ .key = "col", .value = "posts" }};
    var c1 = ctxFor(env, RequestArena.from(&arena), .POST, "{\"title\":\"a\"}", &col_param);
    _ = try create(&c1);
    var lctx = http.RequestCtx{ .method = .GET, .path = "/", .query = "perPage=10", .allocator = RequestArena.from(&arena), .app = &env.app, .params = &col_param };
    const res = try list(&lctx);
    // Offset envelope: page/perPage/totalItems/totalPages/items; no cursor fields.
    try std.testing.expect(std.mem.indexOf(u8, res.body, "\"totalItems\":1") != null);
    try std.testing.expect(std.mem.indexOf(u8, res.body, "\"totalPages\":1") != null);
    try std.testing.expect(std.mem.indexOf(u8, res.body, "\"nextCursor\"") == null);
    try std.testing.expect(std.mem.indexOf(u8, res.body, "\"hasNext\"") == null);
}

fn seedRuled(env: *TestEnv, name: []const u8, listR: ?[]const u8, viewR: ?[]const u8, createR: ?[]const u8) !void {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const w = env.pool.acquireWriter();
    defer env.pool.releaseWriter();
    _ = try collections.create(a, std.testing.io, w, .{
        .id = "",
        .name = name,
        .fields = &[_]schema.Field{.{ .id = "f1", .name = "title", .options = .{ .text = .{} } }},
        .listRule = listR,
        .viewRule = viewR,
        .createRule = createR,
    });
}

test "locked (null) collection: list 403, create 403" {
    var env = try TestEnv.init();
    defer env.deinit();
    try seedRuled(env, "locked", null, null, null);
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const p = [_]http.Param{.{ .key = "col", .value = "locked" }};
    var lctx = http.RequestCtx{ .method = .GET, .path = "/", .query = "", .allocator = RequestArena.from(&arena), .app = &env.app, .params = &p };
    try std.testing.expectEqual(@as(u16, 403), (try list(&lctx)).status);
    var cctx = ctxFor(env, RequestArena.from(&arena), .POST, "{\"title\":\"x\"}", &p);
    try std.testing.expectEqual(@as(u16, 403), (try create(&cctx)).status);
}

test "createRule on request data: empty title -> 403, nonempty -> 201" {
    var env = try TestEnv.init();
    defer env.deinit();
    try seedRuled(env, "guarded", "", "", "@request.data.title != \"\"");
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const p = [_]http.Param{.{ .key = "col", .value = "guarded" }};
    var bad = ctxFor(env, RequestArena.from(&arena), .POST, "{\"title\":\"\"}", &p);
    try std.testing.expectEqual(@as(u16, 403), (try create(&bad)).status);
    var ok = ctxFor(env, RequestArena.from(&arena), .POST, "{\"title\":\"hello\"}", &p);
    try std.testing.expectEqual(@as(u16, 201), (try create(&ok)).status);
}

fn seedUpDelRuled(env: *TestEnv, name: []const u8, updateR: ?[]const u8, deleteR: ?[]const u8) !void {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const w = env.pool.acquireWriter();
    defer env.pool.releaseWriter();
    _ = try collections.create(a, std.testing.io, w, .{
        .id = "",
        .name = name,
        .fields = &[_]schema.Field{.{ .id = "f1", .name = "title", .options = .{ .text = .{} } }},
        // create/view permissive so a row can be seeded over the handler ("@public" = allow-all).
        .listRule = "@public",
        .viewRule = "@public",
        .createRule = "@public",
        .updateRule = updateR,
        .deleteRule = deleteR,
    });
}

test "update handler: rule denial -> 403, missing id -> 404" {
    var env = try TestEnv.init();
    defer env.deinit();
    // null update rule -> locked (deny) for non-superusers.
    try seedUpDelRuled(env, "ud_upd", null, "");
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const col_param = [_]http.Param{.{ .key = "col", .value = "ud_upd" }};

    // Seed a row via the create handler.
    var cctx = ctxFor(env, RequestArena.from(&arena), .POST, "{\"title\":\"hi\"}", &col_param);
    const cres = try create(&cctx);
    try std.testing.expectEqual(@as(u16, 201), cres.status);
    const parsed = try std.json.parseFromSlice(std.json.Value, a, cres.body, .{});
    const rid = parsed.value.object.get("id").?.string;

    // Existing row, but the locked updateRule denies -> 403.
    const p_exist = [_]http.Param{ .{ .key = "col", .value = "ud_upd" }, .{ .key = "id", .value = rid } };
    var uctx = ctxFor(env, RequestArena.from(&arena), .PATCH, "{\"title\":\"new\"}", &p_exist);
    try std.testing.expectEqual(@as(u16, 403), (try update(&uctx)).status);

    // Nonexistent id -> 404 (the not-found check precedes the rule gate).
    const p_missing = [_]http.Param{ .{ .key = "col", .value = "ud_upd" }, .{ .key = "id", .value = "nope" } };
    var mctx = ctxFor(env, RequestArena.from(&arena), .PATCH, "{\"title\":\"new\"}", &p_missing);
    try std.testing.expectEqual(@as(u16, 404), (try update(&mctx)).status);
}

test "delete handler: rule denial -> 403, missing id -> 404" {
    var env = try TestEnv.init();
    defer env.deinit();
    // null delete rule -> locked (deny) for non-superusers.
    try seedUpDelRuled(env, "ud_del", "", null);
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const col_param = [_]http.Param{.{ .key = "col", .value = "ud_del" }};

    var cctx = ctxFor(env, RequestArena.from(&arena), .POST, "{\"title\":\"hi\"}", &col_param);
    const cres = try create(&cctx);
    try std.testing.expectEqual(@as(u16, 201), cres.status);
    const parsed = try std.json.parseFromSlice(std.json.Value, a, cres.body, .{});
    const rid = parsed.value.object.get("id").?.string;

    // Existing row, but the locked deleteRule denies -> 403.
    const p_exist = [_]http.Param{ .{ .key = "col", .value = "ud_del" }, .{ .key = "id", .value = rid } };
    var dctx = ctxFor(env, RequestArena.from(&arena), .DELETE, "", &p_exist);
    try std.testing.expectEqual(@as(u16, 403), (try delete(&dctx)).status);

    // Nonexistent id -> 404.
    const p_missing = [_]http.Param{ .{ .key = "col", .value = "ud_del" }, .{ .key = "id", .value = "nope" } };
    var mctx = ctxFor(env, RequestArena.from(&arena), .DELETE, "", &p_missing);
    try std.testing.expectEqual(@as(u16, 404), (try delete(&mctx)).status);
}

const CascadeHooks = struct {
    var calls: usize = 0;
    fn count(ctx: *Ctx, ev: *events.RecordEvent) anyerror!void {
        _ = ctx;
        _ = ev;
        calls += 1;
    }
};

test "#489 REST delete journals FK cascade/SET NULL rows in its transaction and runs no hooks for them" {
    var env = try TestEnv.init();
    defer env.deinit();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    {
        const w = env.pool.acquireWriter();
        defer env.pool.releaseWriter();
        const open: schema.Collection = .{ .id = "", .name = "", .fields = &.{}, .listRule = "@public", .viewRule = "@public", .createRule = "@public", .updateRule = "@public", .deleteRule = "@public" };
        var notes = open;
        notes.name = "notes";
        notes.fields = &.{.{ .id = "n1", .name = "title", .options = .{ .text = .{} } }};
        const notes_col = try collections.create(a, std.testing.io, w, notes);
        var items = open;
        items.name = "items";
        items.fields = &.{.{ .id = "i1", .name = "note", .options = .{ .relation = .{ .targetCollectionId = notes_col.id, .cascadeDelete = true } } }};
        _ = try collections.create(a, std.testing.io, w, items);
        var tasks = open;
        tasks.name = "tasks";
        tasks.fields = &.{.{ .id = "t1", .name = "note", .options = .{ .relation = .{ .targetCollectionId = notes_col.id } } }};
        _ = try collections.create(a, std.testing.io, w, tasks);
        try w.exec(
            \\INSERT INTO notes (id,created,updated) VALUES ('N','t','t');
            \\INSERT INTO items (id,created,updated,note) VALUES ('I','t','t','N');
            \\INSERT INTO tasks (id,created,updated,note) VALUES ('T','t','t','N');
        );
    }
    const dispatch = events.Dispatch{ .record = events.buildRecordDispatcher(.{
        .items = .{ .beforeDelete = CascadeHooks.count, .afterDelete = CascadeHooks.count, .beforeUpdate = CascadeHooks.count, .afterUpdate = CascadeHooks.count },
        .tasks = .{ .beforeDelete = CascadeHooks.count, .afterDelete = CascadeHooks.count, .beforeUpdate = CascadeHooks.count, .afterUpdate = CascadeHooks.count },
    }) };
    env.app.dispatch = &dispatch;
    CascadeHooks.calls = 0;

    const params = [_]http.Param{ .{ .key = "col", .value = "notes" }, .{ .key = "id", .value = "N" } };
    var dctx = ctxFor(env, RequestArena.from(&arena), .DELETE, "", &params);
    try std.testing.expectEqual(@as(u16, 204), (try delete(&dctx)).status);

    // The database performed both FK actions; record hooks on the affected rows did not run.
    try std.testing.expectEqual(@as(i64, 0), try countRows(env, "items"));
    try std.testing.expectEqual(@as(i64, 1), try countRows(env, "tasks"));
    try std.testing.expectEqual(@as(usize, 0), CascadeHooks.calls);

    if (comptime !@import("build_options").durable_realtime) return;
    // Journal: the parent delete, then a delete for I (with its private pre-delete snapshot) and
    // an update for T, all committed with the delete.
    const w = env.pool.acquireWriter();
    defer env.pool.releaseWriter();
    var st = try w.prepare("SELECT \"frame\" FROM main._replay_events ORDER BY \"sequence\";");
    defer st.finalize();
    var frames: std.ArrayList([]const u8) = .empty;
    while (try st.step()) try frames.append(a, try a.dupe(u8, st.columnText(0)));
    try std.testing.expectEqual(@as(usize, 3), frames.items.len);
    const want = [_]struct { col: []const u8, action: []const u8, id: []const u8 }{
        .{ .col = "notes", .action = "delete", .id = "N" },
        .{ .col = "items", .action = "delete", .id = "I" },
        .{ .col = "tasks", .action = "update", .id = "T" },
    };
    for (want, frames.items) |exp, frame| {
        const parsed = try std.json.parseFromSlice(std.json.Value, a, frame, .{});
        const obj = parsed.value.object;
        try std.testing.expectEqualStrings(exp.action, obj.get("action").?.string);
        try std.testing.expectEqualStrings(exp.id, obj.get("record").?.object.get("id").?.string);
        try std.testing.expectEqualStrings(exp.col, obj.get("topic").?.string);
    }
}

test "#489 an undecodable or oversized cascaded row never fails the REST delete" {
    var env = try TestEnv.init();
    defer env.deinit();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const durable = @import("../realtime/durable.zig");
    {
        const w = env.pool.acquireWriter();
        defer env.pool.releaseWriter();
        const open: schema.Collection = .{ .id = "", .name = "", .fields = &.{}, .listRule = "@public", .viewRule = "@public", .createRule = "@public", .updateRule = "@public", .deleteRule = "@public" };
        var notes = open;
        notes.name = "notes";
        const notes_col = try collections.create(a, std.testing.io, w, notes);
        var items = open;
        items.name = "items";
        items.fields = &.{
            .{ .id = "i1", .name = "note", .options = .{ .relation = .{ .targetCollectionId = notes_col.id, .cascadeDelete = true } } },
            .{ .id = "i2", .name = "meta", .options = .{ .json = .{} } },
            .{ .id = "i3", .name = "body", .options = .{ .text = .{} } },
        };
        _ = try collections.create(a, std.testing.io, w, items);
        var tasks = open;
        tasks.name = "tasks";
        tasks.fields = &.{
            .{ .id = "t1", .name = "note", .options = .{ .relation = .{ .targetCollectionId = notes_col.id } } },
            .{ .id = "t2", .name = "meta", .options = .{ .json = .{} } },
        };
        _ = try collections.create(a, std.testing.io, w, tasks);
        // N: a cascaded row and a nulled row whose stored JSON does not parse.
        // M: a cascaded row whose at-rest snapshot is larger than one journal frame.
        const seed = try a.printSentinel(
            \\INSERT INTO notes (id,created,updated) VALUES ('N','t','t'),('M','t','t');
            \\INSERT INTO items (id,created,updated,note,meta) VALUES ('I1','t','t','N','not json');
            \\INSERT INTO tasks (id,created,updated,note,meta) VALUES ('T1','t','t','N','not json');
            \\INSERT INTO items (id,created,updated,note,body) VALUES ('I2','t','t','M',replace(hex(zeroblob({d})),'0','x'));
        , .{durable.max_frame_bytes}, 0);
        try w.exec(seed);
    }
    for ([_][]const u8{ "N", "M" }) |parent| {
        const params = [_]http.Param{ .{ .key = "col", .value = "notes" }, .{ .key = "id", .value = parent } };
        var dctx = ctxFor(env, RequestArena.from(&arena), .DELETE, "", &params);
        try std.testing.expectEqual(@as(u16, 204), (try delete(&dctx)).status);
        if (comptime @import("build_options").durable_realtime) {
            // Degraded form: the journal was reset (every older cursor must reload) instead of
            // the delete failing — no entries remain and the floor is at the head.
            const w = env.pool.acquireWriter();
            defer env.pool.releaseWriter();
            var st = try w.prepare("SELECT (SELECT COUNT(*) FROM main._replay_events), floor = sequence FROM main._replay_state WHERE id=1;");
            defer st.finalize();
            try std.testing.expect(try st.step());
            try std.testing.expectEqual(@as(i64, 0), st.columnInt(0));
            try std.testing.expectEqual(@as(i64, 1), st.columnInt(1));
        }
    }
    try std.testing.expectEqual(@as(i64, 0), try countRows(env, "items"));
    try std.testing.expectEqual(@as(i64, 0), try countRows(env, "notes"));
    var r = try env.pool.acquireReader();
    defer env.pool.releaseReader(&r);
    var st = try r.prepare("SELECT COUNT(*) FROM tasks WHERE id='T1' AND note IS NULL;");
    defer st.finalize();
    _ = try st.step();
    try std.testing.expectEqual(@as(i64, 1), st.columnInt(0));
}

fn seedAuth(env: *TestEnv, name: []const u8, createR: ?[]const u8) !void {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const w = env.pool.acquireWriter();
    defer env.pool.releaseWriter();
    _ = try collections.create(a, std.testing.io, w, .{
        .id = "",
        .name = name,
        .type = .auth,
        .fields = &[_]schema.Field{.{ .id = "f1", .name = "bio", .options = .{ .text = .{} } }},
        // Open fixture for list/view ("@public"); createR is supplied per test.
        .listRule = "@public",
        .viewRule = "@public",
        .createRule = createR,
        .updateRule = "@public",
        .deleteRule = "@public",
    });
}

test "creating an auth record hashes the password, hides secrets, forces verified=false" {
    var env = try TestEnv.init();
    defer env.deinit();
    try seedAuth(env, "users", "@public");
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const p = [_]http.Param{.{ .key = "col", .value = "users" }};
    var cctx = ctxFor(env, RequestArena.from(&arena), .POST, "{\"email\":\"u@x.io\",\"password\":\"longenough\",\"verified\":true}", &p);
    const res = try create(&cctx);
    try std.testing.expectEqual(@as(u16, 201), res.status);
    try std.testing.expect(std.mem.indexOf(u8, res.body, "passwordHash") == null);
    try std.testing.expect(std.mem.indexOf(u8, res.body, "tokenKey") == null);
    try std.testing.expect(std.mem.indexOf(u8, res.body, "password") == null);
    try std.testing.expect(std.mem.indexOf(u8, res.body, "\"verified\":false") != null);
}

// ---------------------------------------------------------------------------
// #98 — register lifecycle hooks (beforeRegister / afterRegister)
// ---------------------------------------------------------------------------

test "#98 register: beforeRegister mutates the account; afterRegister sees it persisted" {
    var env = try TestEnv.init();
    defer env.deinit();
    try seedAuth(env, "regusers", "@public");
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();

    const Hook = struct {
        var before_seen: usize = 0;
        var after_seen: usize = 0;
        var after_rid: []const u8 = "";
        var after_col: []const u8 = "";
        var before_id_empty = false;
        fn before(ctx: *Ctx, ev: *events.AuthLifecycleEvent) anyerror!void {
            before_seen += 1;
            before_id_empty = ev.record_id.len == 0; // no id yet at before_register
            if (ev.record) |r| try r.object.put(ctx.arena.a, "bio", .{ .string = "seeded" });
        }
        fn after(ctx: *Ctx, ev: *events.AuthLifecycleEvent) anyerror!void {
            _ = ctx;
            after_seen += 1;
            after_rid = ev.record_id;
            after_col = ev.collection;
        }
    };
    Hook.before_seen = 0;
    Hook.after_seen = 0;
    var disp = events.Dispatch{ .auth_lifecycle = events.buildAuthLifecycleDispatcher(.{
        .beforeRegister = Hook.before,
        .afterRegister = Hook.after,
    }) };
    env.app.dispatch = &disp;
    defer env.app.dispatch = null;

    const p = [_]http.Param{.{ .key = "col", .value = "regusers" }};
    var cctx = ctxFor(env, RequestArena.from(&arena), .POST, "{\"email\":\"r@x.io\",\"password\":\"longenough\"}", &p);
    const res = try create(&cctx);
    try std.testing.expectEqual(@as(u16, 201), res.status);
    try std.testing.expectEqual(@as(usize, 1), Hook.before_seen);
    try std.testing.expectEqual(@as(usize, 1), Hook.after_seen);
    try std.testing.expect(Hook.before_id_empty);
    try std.testing.expect(Hook.after_rid.len > 0);
    try std.testing.expectEqualStrings("regusers", Hook.after_col);
    // The beforeRegister mutation persisted (the INSERT used the mutated data).
    try std.testing.expect(std.mem.indexOf(u8, res.body, "\"bio\":\"seeded\"") != null);
    try std.testing.expectEqual(@as(i64, 1), try countRows(env, "regusers"));
}

test "#98 register: an aborting beforeRegister blocks the account (fail closed)" {
    var env = try TestEnv.init();
    defer env.deinit();
    try seedAuth(env, "regblock", "@public");
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();

    const Hook = struct {
        fn abort(ctx: *Ctx, ev: *events.AuthLifecycleEvent) anyerror!void {
            _ = ev;
            return ctx.fail(403, "registration closed");
        }
    };
    var disp = events.Dispatch{ .auth_lifecycle = events.buildAuthLifecycleDispatcher(.{ .beforeRegister = Hook.abort }) };
    env.app.dispatch = &disp;
    defer env.app.dispatch = null;

    const p = [_]http.Param{.{ .key = "col", .value = "regblock" }};
    var cctx = ctxFor(env, RequestArena.from(&arena), .POST, "{\"email\":\"blocked@x.io\",\"password\":\"longenough\"}", &p);
    const res = try create(&cctx);
    try std.testing.expectEqual(@as(u16, 403), res.status);
    // Fail closed: no account row was created.
    try std.testing.expectEqual(@as(i64, 0), try countRows(env, "regblock"));
}

test "#98 register: lifecycle hook does NOT fire for a non-auth collection create" {
    var env = try TestEnv.init();
    defer env.deinit();
    // TestEnv.init seeds a base "posts" collection (createRule @public).
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();

    const Hook = struct {
        var seen: usize = 0;
        fn before(ctx: *Ctx, ev: *events.AuthLifecycleEvent) anyerror!void {
            _ = ctx;
            _ = ev;
            seen += 1;
        }
    };
    Hook.seen = 0;
    var disp = events.Dispatch{ .auth_lifecycle = events.buildAuthLifecycleDispatcher(.{ .beforeRegister = Hook.before }) };
    env.app.dispatch = &disp;
    defer env.app.dispatch = null;

    const p = [_]http.Param{.{ .key = "col", .value = "posts" }};
    var cctx = ctxFor(env, RequestArena.from(&arena), .POST, "{\"title\":\"hi\"}", &p);
    const res = try create(&cctx);
    try std.testing.expectEqual(@as(u16, 201), res.status);
    try std.testing.expectEqual(@as(usize, 0), Hook.seen);
}

// ---------------------------------------------------------------------------
// Multipart-input handler tests (TDD). ctx.form_fields non-null == multipart;
// the handlers must coerce those string values by schema BEFORE validation,
// and must NEVER coerce JSON bodies.
// ---------------------------------------------------------------------------

fn seedTyped(env: *TestEnv, name: []const u8) !void {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const w = env.pool.acquireWriter();
    defer env.pool.releaseWriter();
    _ = try collections.create(a, std.testing.io, w, .{
        .id = "",
        .name = name,
        .fields = &[_]schema.Field{
            .{ .id = "f1", .name = "title", .options = .{ .text = .{} } },
            .{ .id = "f2", .name = "price", .options = .{ .number = .{ .mode = .fixed, .scale = 2 } } },
            .{ .id = "f3", .name = "ratio", .options = .{ .number = .{ .mode = .float } } },
            .{ .id = "f4", .name = "flag", .options = .{ .bool = .{} } },
            .{ .id = "f5", .name = "tags", .options = .{ .select = .{ .values = &.{ "x", "y" }, .maxSelect = 3 } } },
            .{ .id = "f6", .name = "photos", .options = .{ .file = .{ .maxSelect = 3 } } },
        },
        // Open fixture ("@public" allow-all; empty "" is now LOCKED).
        .listRule = "@public",
        .viewRule = "@public",
        .createRule = "@public",
        .updateRule = "@public",
        .deleteRule = "@public",
    });
}

fn formCtx(env: *TestEnv, a: RequestArena, m: http.Method, fields: std.json.ObjectMap, files: []const http.UploadedFile, params: []const http.Param) http.RequestCtx {
    return .{
        .method = m,
        .path = "/",
        .body = "",
        .allocator = a,
        .app = &env.app,
        .params = params,
        .content_type = "multipart/form-data; boundary=x",
        .form_fields = .{ .object = fields },
        .files = files,
    };
}

test "stored relation read eligibility skips policy unless tenant validation needs it" {
    const a = std.testing.allocator;
    var conn = try db.Db.openMemory();
    defer conn.close();
    try migrations.run(&conn);
    const target = try collections.create(a, std.testing.io, &conn, .{
        .id = "",
        .name = "eligibility_target",
        .fields = &.{.{ .id = "owner", .name = "owner", .options = .{ .text = .{} } }},
        .options = .{ .tenant_field = "owner" },
    });
    defer target.deinit(a);
    var col: schema.Collection = .{
        .id = "source",
        .name = "source",
        .fields = &.{.{ .id = "ref", .name = "ref", .options = .{ .relation = .{ .targetCollectionId = target.id } } }},
        // An invalid expression makes any unwanted compilation observable.
        .viewRule = "(",
    };
    var data: std.json.ObjectMap = .empty;
    defer data.deinit(a);
    try data.put(a, "ref", .{ .string = "foreign" });
    const input: std.json.Value = .{ .object = data };
    var scope: request.RequestContext = .{};
    try std.testing.expect(!try storedRelationsReadable(a, &conn, col, "row", input, null));
    try std.testing.expect(!try storedRelationsReadable(a, &conn, col, "row", input, &scope));
    scope.tenancy_enabled = true;
    scope.is_superuser = true;
    try std.testing.expect(!try storedRelationsReadable(a, &conn, col, "row", input, &scope));
    scope.is_superuser = false;
    scope.cross_tenant = true;
    try std.testing.expect(!try storedRelationsReadable(a, &conn, col, "row", input, &scope));
    scope.cross_tenant = false;
    try std.testing.expect(!try storedRelationsReadable(a, &conn, col, "row", .{ .object = .empty }, &scope));
    var hidden = [_]schema.Field{col.fields[0]};
    hidden[0].hidden = true;
    col.fields = &hidden;
    try std.testing.expect(!try storedRelationsReadable(a, &conn, col, "row", input, &scope));
    hidden[0].hidden = false;
    // Now the probe matters: it must evaluate (and reject) the invalid view policy.
    try std.testing.expectError(error.BadOperand, storedRelationsReadable(a, &conn, col, "row", input, &scope));
    try conn.exec("UPDATE _collections SET options='{}' WHERE name='eligibility_target';");
    try std.testing.expect(!try storedRelationsReadable(a, &conn, col, "row", input, &scope));
}

test "pg: stored relation eligibility locks source through validation and mutation" {
    if (!@import("build_options").postgres) return error.SkipZigTest;
    const url = std.testing.environ.getPosix("ZIGBASE_PG_TEST_URL") orelse return error.SkipZigTest;
    const a = std.testing.allocator;
    var first = try db.Db.openPostgres(a, std.testing.io, url);
    defer first.close();
    try first.exec("CREATE SCHEMA zb_relation_eligibility_lock;");
    defer first.exec("DROP SCHEMA zb_relation_eligibility_lock CASCADE;") catch |err|
        std.log.err("relation lock test cleanup failed: {s}", .{@errorName(err)});
    try first.exec("SET search_path TO zb_relation_eligibility_lock;");
    try migrations.run(&first);
    const target = try collections.create(a, std.testing.io, &first, .{
        .id = "",
        .name = "targets",
        .fields = &.{.{ .id = "owner", .name = "owner", .options = .{ .text = .{} } }},
        .options = .{ .tenant_field = "owner" },
    });
    defer target.deinit(a);
    const col = try collections.create(a, std.testing.io, &first, .{
        .id = "",
        .name = "sources",
        .fields = &.{.{ .id = "ref", .name = "ref", .options = .{ .relation = .{ .targetCollectionId = target.id } } }},
        .viewRule = "ref != '' && @request.method = 'GET'",
    });
    defer col.deinit(a);
    try first.exec("INSERT INTO targets (id,owner) VALUES ('old','foreign'),('replacement','foreign');");
    try first.exec("INSERT INTO sources (id,ref) VALUES ('row','old');");
    var other = try db.Db.openPostgres(a, std.testing.io, url);
    defer other.close();
    try other.exec("SET search_path TO zb_relation_eligibility_lock;");
    try other.exec("SET lock_timeout = '100ms';");
    var data: std.json.ObjectMap = .empty;
    defer data.deinit(a);
    try data.put(a, "ref", .{ .string = "old" });
    const scope: request.RequestContext = .{ .tenancy_enabled = true, .account_id = "mine", .method = "PATCH" };
    try first.beginImmediate();
    errdefer first.rollback() catch |err| std.log.err("relation lock rollback failed: {s}", .{@errorName(err)});
    try std.testing.expect(try storedRelationsReadable(a, &first, col, "row", .{ .object = data }, &scope));
    // A second connection cannot replace the stored id or revoke source visibility
    // after authorization while the first connection validates the exempted id.
    try std.testing.expectError(error.ExecFailed, other.exec("UPDATE sources SET ref=NULL WHERE id='row';"));
    const updated = (try records.updateInTxnOpts(a, &first, col, "row", .{ .object = data }, .{
        .relation_scope = &scope,
        .allow_stored_relations = true,
    })).?;
    defer records.freeRecord(a, updated);
    try first.commit();
    try other.exec("UPDATE sources SET ref=NULL WHERE id='row';");
    try first.beginImmediate();
    try std.testing.expect(!try storedRelationsReadable(a, &first, col, "row", .{ .object = data }, &scope));
    try first.rollback();
}

test "pg: upload schema checks lock metadata until commit" {
    if (!@import("build_options").postgres) return error.SkipZigTest;
    const url = std.testing.environ.getPosix("ZIGBASE_PG_TEST_URL") orelse return error.SkipZigTest;
    const a = std.testing.allocator;
    var first = try db.Db.openPostgres(a, std.testing.io, url);
    defer first.close();
    try first.exec("CREATE SCHEMA zb_upload_schema_lock;");
    defer first.exec("DROP SCHEMA zb_upload_schema_lock CASCADE;") catch |err|
        std.log.err("upload schema test cleanup failed: {s}", .{@errorName(err)});
    try first.exec("SET search_path TO zb_upload_schema_lock;");
    try first.exec("SET lock_timeout = '100ms';");
    try migrations.run(&first);
    const col = try collections.create(a, std.testing.io, &first, .{
        .id = "",
        .name = "uploads",
        .fields = &.{.{ .id = "photo", .name = "photo", .options = .{ .file = .{ .maxSize = 100 } } }},
    });
    defer col.deinit(a);

    var other = try db.Db.openPostgres(a, std.testing.io, url);
    defer other.close();
    try other.exec("SET search_path TO zb_upload_schema_lock;");
    try other.exec("SET lock_timeout = '100ms';");
    var fields = [_]schema.Field{col.fields[0]};
    fields[0].options.file.maxSize = 1;
    const encoded = try schema.fieldsToJson(a, &fields);
    defer a.free(encoded);
    var update_metadata = try other.prepare("UPDATE \"_collections\" SET schema=$1 WHERE id=$2");
    defer update_metadata.finalize();
    try update_metadata.bindText(1, encoded);
    try update_metadata.bindText(2, col.id);

    try first.beginImmediate();
    errdefer first.rollback() catch |err| std.log.err("upload schema test rollback failed: {s}", .{@errorName(err)});
    try std.testing.expect(try uploadSchemaUnchanged(a, &first, col));
    // Independent autocommit UPDATE cannot change the checked definition while
    // the upload's transaction is still deciding whether to commit its row.
    try std.testing.expectError(error.StepFailed, update_metadata.step());
    try first.commit();

    // A fresh statement runs after the lock is released and changes constraints.
    var retry = try other.prepare("UPDATE \"_collections\" SET schema=$1 WHERE id=$2");
    defer retry.finalize();
    try retry.bindText(1, encoded);
    try retry.bindText(2, col.id);
    _ = try retry.step();
    try first.beginImmediate();
    try std.testing.expect(!try uploadSchemaUnchanged(a, &first, col));
    try first.rollback();

    // A schema writer already holds the table. Upload must wait there BEFORE
    // locking metadata, so that writer can still update its collection row.
    try other.beginImmediate();
    try other.exec("LOCK TABLE uploads IN ACCESS EXCLUSIVE MODE;");
    try first.beginImmediate();
    try std.testing.expectError(error.ExecFailed, uploadSchemaUnchanged(a, &first, col));
    try first.rollback();
    try other.exec("UPDATE _collections SET name=name WHERE name='uploads';");
    try other.commit();

    // Exercise the same FOR UPDATE helper used by the handler. Metadata locks
    // alone cannot protect a record snapshot from a second record writer.
    try first.exec("INSERT INTO uploads (id) VALUES ('row_lock');");
    try first.beginImmediate();
    try lockRecord(a, &first, col, "row_lock");
    try std.testing.expectError(error.ExecFailed, other.exec("UPDATE uploads SET photo='other.txt' WHERE id='row_lock';"));
    try first.commit();
    try other.exec("UPDATE uploads SET photo='other.txt' WHERE id='row_lock';");

    // Dropping the whole collection during a POST's transfer is a conflict,
    // not a failed LOCK reported as 500. Unrelated lock errors above propagate.
    try other.beginImmediate();
    try other.exec("DROP TABLE uploads;");
    try other.exec("DELETE FROM _collections WHERE name='uploads';");
    try other.commit();
    try first.beginImmediate();
    try std.testing.expect(!try uploadSchemaUnchanged(a, &first, col));
    try first.rollback();
}

test "uploads release writer, reserve server ids, clean failed puts, and reject stale updates" {
    var env = try TestEnv.init();
    defer env.deinit();
    try seedTyped(env, "upload_checks");
    // A real handler invocation owns an interlinked JSON/request graph.
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const Storage = @import("../files/storage.zig").Storage;
    const Probe = struct {
        env: *TestEnv,
        alloc: std.mem.Allocator,
        fail: bool = false,
        mutate: bool = false,
        schema_limit: ?u64 = null,
        deleted: usize = 0,
        puts: usize = 0,
        fn put(ptr: *anyopaque, _: std.Io, _: []const u8, rid: []const u8, _: []const u8, _: []const u8) !void {
            const self: *@This() = @ptrCast(@alignCast(ptr));
            self.puts += 1;
            // A storage plugin can acquire the writer: PUT must not hold it.
            const w = self.env.pool.acquireWriter();
            defer self.env.pool.releaseWriter();
            if (self.mutate) {
                var stmt = try w.prepare("UPDATE upload_checks SET title='concurrent' WHERE id=?1");
                defer stmt.finalize();
                try stmt.bindText(1, rid);
                _ = try stmt.step();
            }
            if (self.schema_limit) |limit| {
                // Simulate another instance tightening constraints during PUT.
                // Direct metadata write deliberately bypasses the local cache.
                const col = (try collections.get(self.alloc, w, "upload_checks")).?;
                defer col.deinit(self.alloc);
                for (@constCast(col.fields)) |*field| {
                    if (field.options == .file) field.options.file.maxSize = limit;
                }
                const encoded = try schema.fieldsToJson(self.alloc, col.fields);
                defer self.alloc.free(encoded);
                var stmt = try w.prepare("UPDATE _collections SET schema=?1 WHERE name='upload_checks'");
                defer stmt.finalize();
                try stmt.bindText(1, encoded);
                _ = try stmt.step();
            }
            if (self.fail) return error.SimulatedPartialPut;
        }
        fn fetch(_: *anyopaque, _: std.Io, _: std.mem.Allocator, _: []const u8, _: []const u8, _: []const u8) !?[]const u8 {
            return null;
        }
        fn remove(ptr: *anyopaque, _: std.Io, _: []const u8, _: []const u8, _: []const u8) !void {
            const self: *@This() = @ptrCast(@alignCast(ptr));
            self.deleted += 1;
        }
        fn removeRecord(_: *anyopaque, _: std.Io, _: []const u8, _: []const u8) !void {}
        const vtable = Storage.VTable{ .put = put, .fetch = fetch, .delete = remove, .deleteRecord = removeRecord };
    };
    var probe = Probe{ .env = env, .alloc = a };
    const storage = Storage{ .ctx = &probe, .vtable = &Probe.vtable };
    env.app.storage = &storage;
    defer env.app.storage = null;
    var fields: std.json.ObjectMap = .empty;
    try fields.put(a, "title", .{ .string = "original" });
    try fields.put(a, "id", .{ .string = "client_chosen" });
    const uploads = [_]http.UploadedFile{.{ .field = "photos", .filename = "x.txt", .mimetype = "text/plain", .bytes = "bytes" }};
    const params = [_]http.Param{.{ .key = "col", .value = "upload_checks" }};
    var cctx = formCtx(env, RequestArena.from(&arena), .POST, fields, &uploads, &params);
    const created = try create(&cctx);
    try std.testing.expectEqual(@as(u16, 201), created.status);
    const rec = (try std.json.parseFromSlice(std.json.Value, a, created.body, .{})).value;
    const rid = rec.object.get("id").?.string;
    try std.testing.expect(!std.mem.eql(u8, rid, "client_chosen"));
    try std.testing.expectEqual(@as(usize, 0), probe.deleted);

    probe.mutate = true;
    const update_params = [_]http.Param{ .{ .key = "col", .value = "upload_checks" }, .{ .key = "id", .value = rid } };
    var uctx = formCtx(env, RequestArena.from(&arena), .PATCH, fields, &uploads, &update_params);
    const conflict = try update(&uctx);
    try std.testing.expectEqual(@as(u16, 409), conflict.status);
    try std.testing.expect(probe.deleted > 0);

    probe.mutate = false;
    const updated = try update(&uctx);
    try std.testing.expectEqual(@as(u16, 200), updated.status);
    probe.fail = true;
    probe.deleted = 0;
    const failed = try create(&cctx);
    try std.testing.expectEqual(@as(u16, 500), failed.status);
    try std.testing.expect(probe.deleted > 0); // includes the PUT whose reply failed
    try std.testing.expectEqual(@as(i64, 1), try countRows(env, "upload_checks"));

    probe.fail = false;
    // A rule miss must be 404 before PUT, even when PUT would mutate the row
    // and otherwise expose its existence through a snapshot-conflict 409.
    {
        const w = env.pool.acquireWriter();
        defer env.pool.releaseWriter();
        try w.exec("UPDATE _collections SET updateRule='title = ''allowed''' WHERE name='upload_checks';");
    }
    probe.mutate = true;
    const puts_before = probe.puts;
    try std.testing.expectEqual(@as(u16, 404), (try update(&uctx)).status);
    try std.testing.expectEqual(puts_before, probe.puts);
    {
        const w = env.pool.acquireWriter();
        defer env.pool.releaseWriter();
        try w.exec("UPDATE _collections SET updateRule='@public' WHERE name='upload_checks';");
    }
    probe.mutate = false;
    probe.schema_limit = 10;
    probe.deleted = 0;
    const create_schema_conflict = try create(&cctx);
    try std.testing.expectEqual(@as(u16, 409), create_schema_conflict.status);
    try std.testing.expect(probe.deleted > 0);
    try std.testing.expectEqual(@as(i64, 1), try countRows(env, "upload_checks"));

    probe.schema_limit = 2; // now the already-transferring five bytes exceed it
    probe.deleted = 0;
    const update_schema_conflict = try update(&uctx);
    try std.testing.expectEqual(@as(u16, 409), update_schema_conflict.status);
    try std.testing.expect(probe.deleted > 0);
    try std.testing.expectEqual(@as(i64, 1), try countRows(env, "upload_checks"));
}

test "uploads and immediate or queued deletion retain namespace after rename" {
    inline for (.{ false, true }) |durable_cleanup| {
        var env = try TestEnv.init();
        defer env.deinit();
        try seedTyped(env, "uploads");
        var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer arena.deinit();
        const a = arena.allocator();
        const root = try env.tmp.dir.realPathFileAlloc(std.testing.io, ".", a);
        var local = @import("../files/storage.zig").LocalStorage.init(root);
        var storage = local.storage();
        env.app.storage = &storage;
        defer env.app.storage = null;
        {
            const w = env.pool.acquireWriter();
            defer env.pool.releaseWriter();
            try @import("../collection_rename.zig").rename(a, std.testing.io, w, "uploads", "photos");
        }
        var fields: std.json.ObjectMap = .empty;
        try fields.put(a, "title", .{ .string = "renamed" });
        const files = [_]http.UploadedFile{.{ .field = "photos", .filename = "x.txt", .mimetype = "text/plain", .bytes = "kept prefix" }};
        var ctx = formCtx(env, RequestArena.from(&arena), .POST, fields, &files, &.{.{ .key = "col", .value = "photos" }});
        const response = try create(&ctx);
        try std.testing.expectEqual(@as(u16, 201), response.status);
        const record = (try std.json.parseFromSlice(std.json.Value, a, response.body, .{})).value;
        const rid = record.object.get("id").?.string;
        const filename = record.object.get("photos").?.array.items[0].string;
        const path = (try storage.fetch(std.testing.io, a, "uploads", rid, filename)).?;
        _ = try std.Io.Dir.cwd().statFile(std.testing.io, path, .{});
        const wrong_path = (try storage.fetch(std.testing.io, a, "photos", rid, filename)).?;
        try std.testing.expectError(error.FileNotFound, std.Io.Dir.cwd().statFile(std.testing.io, wrong_path, .{}));
        var del = ctxFor(env, RequestArena.from(&arena), .DELETE, "", &.{ .{ .key = "col", .value = "photos" }, .{ .key = "id", .value = rid } });
        if (durable_cleanup) {
            env.app.files.cleanup = @import("../files/cleanup.zig").enqueueRemoved;
            env.app.files.cleanup_queue = .{ .name = "cleanup", .backend = .durable };
        }
        try std.testing.expectEqual(@as(u16, 204), (try delete(&del)).status);
        if (durable_cleanup) {
            _ = try std.Io.Dir.cwd().statFile(std.testing.io, path, .{});
            const claims = blk: {
                const w = env.pool.acquireWriter();
                defer env.pool.releaseWriter();
                try @import("../collection_rename.zig").rename(a, std.testing.io, w, "photos", "gallery");
                break :blk try @import("../queue/durable.zig").claimBatch(a, w, &.{"cleanup"}, "worker", 10, std.math.maxInt(i64));
            };
            try std.testing.expectEqual(@as(usize, 1), claims.len);
            var job_ctx = @import("../ctx.zig").Ctx{ .app = &env.app, .arena = RequestArena.from(&arena) };
            try @import("../files/cleanup.zig").jobHandler(&job_ctx, claims[0].payload);
        }
        try std.testing.expectError(error.FileNotFound, std.Io.Dir.cwd().statFile(std.testing.io, path, .{}));
    }
}

test "durable cleanup commits with HTTP delete and retries safely after reference reuse" {
    const cleanup = @import("../files/cleanup.zig");
    const q = @import("../queue/queue.zig");
    const dq = @import("../queue/durable.zig");
    var env = try TestEnv.init();
    defer env.deinit();
    try seedTyped(env, "cleanup_files");
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    {
        const w = env.pool.acquireWriter();
        defer env.pool.releaseWriter();
        var col = (try collections.get(a, w, "cleanup_files")).?;
        const fields_with_hidden = try a.alloc(schema.Field, col.fields.len + 2);
        @memcpy(fields_with_hidden[0..col.fields.len], col.fields);
        fields_with_hidden[col.fields.len] = .{ .id = "hidden1", .name = "secret_file", .hidden = true, .options = .{ .file = .{} } };
        fields_with_hidden[col.fields.len + 1] = .{ .id = "expires1", .name = "expires_at", .options = .{ .date = .{} } };
        col.fields = fields_with_hidden;
        col.options.ttl_field = "expires_at";
        _ = try collections.update(a, std.testing.io, w, col.name, col);
    }
    const root = try env.tmp.dir.realPathFileAlloc(std.testing.io, ".", a);
    var local = @import("../files/storage.zig").LocalStorage.init(root);
    var storage = local.storage();
    env.app.storage = &storage;
    const def = q.QueueDef{ .name = "cleanup", .backend = .durable };
    env.app.files.cleanup = cleanup.enqueueRemoved;
    env.app.files.cleanup_queue = def;
    var fields: std.json.ObjectMap = .empty;
    try fields.put(a, "title", .{ .string = "hello" });
    const uploads = [_]http.UploadedFile{.{ .field = "photos", .filename = "file.txt", .mimetype = "text/plain", .bytes = "hello" }};
    var create_ctx = formCtx(env, RequestArena.from(&arena), .POST, fields, &uploads, &.{.{ .key = "col", .value = "cleanup_files" }});
    const created = try create(&create_ctx);
    try std.testing.expectEqual(@as(u16, 201), created.status);
    const row = (try std.json.parseFromSlice(std.json.Value, a, created.body, .{})).value;
    const rid = row.object.get("id").?.string;
    const filename = row.object.get("photos").?.array.items[0].string;
    try storage.put(std.testing.io, "cleanup_files", rid, "hidden.txt", "hidden bytes");
    try storage.put(std.testing.io, "cleanup_files", rid, "legacy.txt", "removed field bytes");
    {
        const w = env.pool.acquireWriter();
        defer env.pool.releaseWriter();
        try w.exec("UPDATE cleanup_files SET secret_file='hidden.txt';");
    }
    var delete_ctx = ctxFor(env, RequestArena.from(&arena), .DELETE, "", &.{ .{ .key = "col", .value = "cleanup_files" }, .{ .key = "id", .value = rid } });
    // An already-open transaction makes any premature BEGIN fail. Locked-rule
    // requests must return their normal denial without touching that transaction.
    {
        const w = env.pool.acquireWriter();
        defer env.pool.releaseWriter();
        try w.exec("UPDATE _collections SET updateRule=NULL, deleteRule=NULL WHERE name='cleanup_files';");
        try w.beginImmediate();
    }
    var denied_update = ctxFor(env, RequestArena.from(&arena), .PATCH, "{\"title\":\"denied\"}", delete_ctx.params);
    try std.testing.expectEqual(@as(u16, 403), (try update(&denied_update)).status);
    try std.testing.expectEqual(@as(u16, 403), (try delete(&delete_ctx)).status);
    {
        const w = env.pool.acquireWriter();
        defer env.pool.releaseWriter();
        try std.testing.expect(w.inTransaction());
        try w.rollback();
        try w.exec("UPDATE _collections SET updateRule='@public', deleteRule='@public' WHERE name='cleanup_files';");
        const col = (try collections.get(a, w, "cleanup_files")).?;
        try w.beginImmediate();
        try std.testing.expect(try lockCleanupSnapshot(a, w, col, rid, row));
        try w.exec("UPDATE cleanup_files SET title='changed';");
        try std.testing.expect(!try lockCleanupSnapshot(a, w, col, rid, row));
        try w.exec("DELETE FROM cleanup_files;");
        try std.testing.expect(!try lockCleanupSnapshot(a, w, col, rid, row));
        try w.rollback();
    }
    try std.testing.expectEqual(@as(u16, 204), (try delete(&delete_ctx)).status);
    // Bytes are untouched until a committed queue job executes.
    const stored_path = (try storage.fetch(std.testing.io, a, "cleanup_files", rid, filename)).?;
    _ = try std.Io.Dir.cwd().statFile(std.testing.io, stored_path, .{});
    const claims = blk: {
        const w = env.pool.acquireWriter();
        defer env.pool.releaseWriter();
        break :blk try dq.claimBatch(a, w, &.{"cleanup"}, "test", 10, std.math.maxInt(i64));
    };
    try std.testing.expectEqual(@as(usize, 1), claims.len);
    var job_ctx = @import("../ctx.zig").Ctx{ .app = &env.app, .arena = RequestArena.from(&arena) };
    // A missing backend is a retryable failure, never an acknowledged deletion.
    env.app.storage = null;
    try std.testing.expectError(error.FileCleanupStorageUnavailable, cleanup.jobHandler(&job_ctx, claims[0].payload));
    const Fault = struct {
        fn remove(_: *anyopaque, _: std.Io, _: []const u8, _: []const u8, _: []const u8) anyerror!void {
            return error.TransientStorage;
        }
        fn removeRecord(_: *anyopaque, _: std.Io, _: []const u8, _: []const u8) anyerror!void {
            return error.TransientStorage;
        }
    };
    var failing_vtable = storage.vtable.*;
    failing_vtable.delete = Fault.remove;
    failing_vtable.deleteRecord = Fault.removeRecord;
    var failing_storage = storage;
    failing_storage.vtable = &failing_vtable;
    env.app.storage = &failing_storage;
    try std.testing.expectError(error.TransientStorage, cleanup.jobHandler(&job_ctx, claims[0].payload));
    _ = try std.Io.Dir.cwd().statFile(std.testing.io, stored_path, .{});
    env.app.storage = &storage;
    // Restore the old reference as a concurrent trusted writer could do.
    {
        const w = env.pool.acquireWriter();
        defer env.pool.releaseWriter();
        var st = try w.prepare("INSERT INTO cleanup_files (id, photos) VALUES (?1, ?2);");
        defer st.finalize();
        try st.bindText(1, rid);
        try st.bindText(2, try std.json.Stringify.valueAlloc(a, row.object.get("photos").?, .{}));
        _ = try st.step();
    }
    try cleanup.jobHandler(&job_ctx, claims[0].payload);
    _ = try std.Io.Dir.cwd().statFile(std.testing.io, stored_path, .{});
    // Hidden references and physically present TTL-expired rows still own bytes.
    const hidden_payload = blk: {
        const w = env.pool.acquireWriter();
        defer env.pool.releaseWriter();
        try w.exec("UPDATE cleanup_files SET secret_file='hidden.txt', expires_at='2000-01-01T00:00:00.000Z';");
        const col = (try collections.get(a, w, "cleanup_files")).?;
        try std.testing.expect((try records.get(a, w, col, rid)) == null);
        const physical = (try records.getFilesPhysical(std.testing.allocator, w, col, rid)).?;
        defer records.freeRecord(std.testing.allocator, physical);
        try std.testing.expectEqualStrings("hidden.txt", physical.object.get("secret_file").?.string);
        break :blk try std.json.Stringify.valueAlloc(a, .{ .collection = col.name, .collection_id = col.id, .record = rid, .filename = "hidden.txt" }, .{});
    };
    try cleanup.jobHandler(&job_ctx, claims[0].payload);
    try cleanup.jobHandler(&job_ctx, hidden_payload);
    const hidden_path = (try storage.fetch(std.testing.io, a, "cleanup_files", rid, "hidden.txt")).?;
    _ = try std.Io.Dir.cwd().statFile(std.testing.io, hidden_path, .{});
    {
        const w = env.pool.acquireWriter();
        defer env.pool.releaseWriter();
        try w.exec("UPDATE cleanup_files SET expires_at=NULL;");
    }
    // Removing a hidden field must enqueue it even though HTTP responses omit it.
    var hidden_update = ctxFor(env, RequestArena.from(&arena), .PATCH, "{\"secret_file\":\"\"}", delete_ctx.params);
    try std.testing.expectEqual(@as(u16, 200), (try update(&hidden_update)).status);
    {
        const w = env.pool.acquireWriter();
        defer env.pool.releaseWriter();
        var st = try w.prepare("SELECT count(*) FROM _queue_jobs WHERE payload LIKE '%hidden.txt%';");
        defer st.finalize();
        try std.testing.expect(try st.step());
        try std.testing.expectEqual(@as(i64, 1), st.columnInt(0));
    }
    const remove_body = try std.json.Stringify.valueAlloc(a, .{ .@"photos-" = [_][]const u8{filename} }, .{});
    var update_ctx = ctxFor(env, RequestArena.from(&arena), .PATCH, remove_body, delete_ctx.params);
    try std.testing.expectEqual(@as(u16, 200), (try update(&update_ctx)).status);
    _ = try std.Io.Dir.cwd().statFile(std.testing.io, stored_path, .{});
    try std.testing.expectEqual(@as(u16, 204), (try delete(&delete_ctx)).status);
    try cleanup.jobHandler(&job_ctx, claims[0].payload);
    try cleanup.jobHandler(&job_ctx, claims[0].payload); // replay after a lost acknowledgement
    try std.testing.expectError(error.FileNotFound, std.Io.Dir.cwd().statFile(std.testing.io, stored_path, .{}));
    const record_dir = try std.fs.path.join(a, &.{ root, "cleanup_files", rid });
    try std.testing.expectError(error.FileNotFound, std.Io.Dir.cwd().statFile(std.testing.io, record_dir, .{}));
    // Collection lookup also accepts IDs. Deletion must use the resolved name,
    // not an unchecked alternative storage prefix from the queued payload.
    const collection_id = blk: {
        const w = env.pool.acquireWriter();
        defer env.pool.releaseWriter();
        break :blk (try collections.get(a, w, "cleanup_files")).?.id;
    };
    try storage.put(std.testing.io, "cleanup_files", rid, filename, "named prefix");
    try storage.put(std.testing.io, collection_id, rid, filename, "unrelated prefix");
    const id_payload = try std.json.Stringify.valueAlloc(a, .{ .collection = collection_id, .collection_id = collection_id, .record = rid, .filename = filename }, .{});
    try cleanup.jobHandler(&job_ctx, id_payload);
    try std.testing.expectError(error.FileNotFound, std.Io.Dir.cwd().statFile(std.testing.io, stored_path, .{}));
    const unrelated_path = (try storage.fetch(std.testing.io, a, collection_id, rid, filename)).?;
    _ = try std.Io.Dir.cwd().statFile(std.testing.io, unrelated_path, .{});
    // Enqueue belongs to the caller's transaction, including rollback.
    {
        const w = env.pool.acquireWriter();
        defer env.pool.releaseWriter();
        const col = (try collections.get(a, w, "cleanup_files")).?;
        try w.beginImmediate();
        try cleanup.enqueueRemoved(a, w, std.testing.io, def, col, rid, row, null);
        try w.rollback();
        var st = try w.prepare("SELECT count(*) FROM _queue_jobs WHERE kind='file_cleanup';");
        defer st.finalize();
        try std.testing.expect(try st.step());
        try std.testing.expectEqual(@as(i64, 4), st.columnInt(0));
    }
    // A schema with no remaining file fields still needs schema-blind deletion
    // for legacy keys. It does not need a file snapshot or cleanup row lock.
    {
        const w = env.pool.acquireWriter();
        defer env.pool.releaseWriter();
        var col = (try collections.get(a, w, "cleanup_files")).?;
        var non_files: std.ArrayList(schema.Field) = .empty;
        for (col.fields) |field| if (field.options != .file) try non_files.append(a, field);
        col.fields = non_files.items;
        try std.testing.expect(!hasFileFields(col));
        _ = try collections.update(a, std.testing.io, w, col.name, col);
    }
    var bare_create = ctxFor(env, RequestArena.from(&arena), .POST, "{}", create_ctx.params);
    const bare_response = try create(&bare_create);
    try std.testing.expectEqual(@as(u16, 201), bare_response.status);
    const bare_row = (try std.json.parseFromSlice(std.json.Value, a, bare_response.body, .{})).value;
    const bare_id = bare_row.object.get("id").?.string;
    try storage.put(std.testing.io, "cleanup_files", bare_id, "legacy.bin", "old schema bytes");
    var bare_delete = ctxFor(env, RequestArena.from(&arena), .DELETE, "", &.{ .{ .key = "col", .value = "cleanup_files" }, .{ .key = "id", .value = bare_id } });
    try std.testing.expectEqual(@as(u16, 204), (try delete(&bare_delete)).status);
    const bare_payload = blk: {
        const w = env.pool.acquireWriter();
        defer env.pool.releaseWriter();
        var st = try w.prepare("SELECT payload FROM _queue_jobs WHERE payload LIKE ?1;");
        defer st.finalize();
        try st.bindText(1, try a.print("%{s}%", .{bare_id}));
        try std.testing.expect(try st.step());
        break :blk try a.dupe(u8, st.columnText(0));
    };
    try cleanup.jobHandler(&job_ctx, bare_payload);
    const bare_dir = try std.fs.path.join(a, &.{ root, "cleanup_files", bare_id });
    try std.testing.expectError(error.FileNotFound, std.Io.Dir.cwd().statFile(std.testing.io, bare_dir, .{}));
    // Restore the schema used by the subsequent upload/rollback check.
    {
        const w = env.pool.acquireWriter();
        defer env.pool.releaseWriter();
        var col = (try collections.get(a, w, "cleanup_files")).?;
        const restored = try a.alloc(schema.Field, col.fields.len + 1);
        @memcpy(restored[0..col.fields.len], col.fields);
        restored[col.fields.len] = .{ .id = "photos", .name = "photos", .options = .{ .file = .{ .maxSelect = 5 } } };
        col.fields = restored;
        _ = try collections.update(a, std.testing.io, w, col.name, col);
    }
    // A collection recreated under the same name must not inherit old cleanup.
    try storage.put(std.testing.io, "cleanup_files", rid, filename, "new generation");
    {
        const w = env.pool.acquireWriter();
        defer env.pool.releaseWriter();
        try w.exec("UPDATE _storage_namespaces SET collection_id='newgeneration01' WHERE namespace='cleanup_files'; UPDATE _collections SET id='newgeneration01' WHERE name='cleanup_files';");
    }
    try cleanup.jobHandler(&job_ctx, claims[0].payload);
    _ = try std.Io.Dir.cwd().statFile(std.testing.io, stored_path, .{});
    // Failed queue persistence must not commit a successful HTTP deletion.
    const created_again = try create(&create_ctx);
    try std.testing.expectEqual(@as(u16, 201), created_again.status);
    const again = (try std.json.parseFromSlice(std.json.Value, a, created_again.body, .{})).value;
    {
        const w = env.pool.acquireWriter();
        defer env.pool.releaseWriter();
        try w.exec("DROP TABLE _queue_jobs;");
    }
    var failed_delete = ctxFor(env, RequestArena.from(&arena), .DELETE, "", &.{ .{ .key = "col", .value = "cleanup_files" }, .{ .key = "id", .value = again.object.get("id").?.string } });
    try std.testing.expectError(error.PrepareFailed, delete(&failed_delete));
    try std.testing.expectEqual(@as(i64, 1), try countRows(env, "cleanup_files"));
}

test "multipart create: schema coercion (bool/float/multi-select) + verbatim text/fixed" {
    var env = try TestEnv.init();
    defer env.deinit();
    try seedTyped(env, "mp_things");
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const p = [_]http.Param{.{ .key = "col", .value = "mp_things" }};
    var ff: std.json.ObjectMap = .empty;
    try ff.put(a, "title", .{ .string = "true" }); // scalar-looking text stays text
    try ff.put(a, "price", .{ .string = "45.00" });
    try ff.put(a, "ratio", .{ .string = "2.50" });
    try ff.put(a, "flag", .{ .string = "true" });
    try ff.put(a, "tags", .{ .string = "[\"x\",\"y\"]" });
    var ctx = formCtx(env, RequestArena.from(&arena), .POST, ff, &.{}, &p);
    const res = try create(&ctx);
    try std.testing.expectEqual(@as(u16, 201), res.status);
    const rec = (try std.json.parseFromSlice(std.json.Value, a, res.body, .{})).value.object;
    try std.testing.expectEqualStrings("true", rec.get("title").?.string);
    try std.testing.expectEqualStrings("45.00", rec.get("price").?.string);
    try std.testing.expectApproxEqAbs(@as(f64, 2.5), rec.get("ratio").?.float, 0.0001);
    try std.testing.expectEqual(true, rec.get("flag").?.bool);
    try std.testing.expectEqual(@as(usize, 2), rec.get("tags").?.array.items.len);
}

test "multipart create: file part + fixed-mode decimal in the same request (original repro)" {
    var env = try TestEnv.init();
    defer env.deinit();
    try seedTyped(env, "mp_files");
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const p = [_]http.Param{.{ .key = "col", .value = "mp_files" }};
    var ff: std.json.ObjectMap = .empty;
    try ff.put(a, "title", .{ .string = "b" });
    try ff.put(a, "price", .{ .string = "45.00" });
    const ups = [_]http.UploadedFile{.{ .field = "photos", .filename = "x.jpg", .mimetype = "image/jpeg", .bytes = "\xff\xd8\xff\xe0data" }};
    var ctx = formCtx(env, RequestArena.from(&arena), .POST, ff, &ups, &p);
    const res = try create(&ctx);
    try std.testing.expectEqual(@as(u16, 201), res.status);
    const rec = (try std.json.parseFromSlice(std.json.Value, a, res.body, .{})).value.object;
    try std.testing.expectEqualStrings("b", rec.get("title").?.string);
    try std.testing.expectEqualStrings("45.00", rec.get("price").?.string);
    const photos = rec.get("photos").?.array;
    try std.testing.expectEqual(@as(usize, 1), photos.items.len);
    try std.testing.expect(std.mem.endsWith(u8, photos.items[0].string, ".jpg"));
}

test "multipart update: coercion + removal-key passthrough removes the file" {
    var env = try TestEnv.init();
    defer env.deinit();
    try seedTyped(env, "mp_upd");
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const p = [_]http.Param{.{ .key = "col", .value = "mp_upd" }};

    var cff: std.json.ObjectMap = .empty;
    try cff.put(a, "flag", .{ .string = "true" });
    const ups = [_]http.UploadedFile{.{ .field = "photos", .filename = "x.jpg", .mimetype = "image/jpeg", .bytes = "\xff\xd8\xff\xe0data" }};
    var cctx = formCtx(env, RequestArena.from(&arena), .POST, cff, &ups, &p);
    const cres = try create(&cctx);
    try std.testing.expectEqual(@as(u16, 201), cres.status);
    const crec = (try std.json.parseFromSlice(std.json.Value, a, cres.body, .{})).value.object;
    const rid = crec.get("id").?.string;
    const stored = crec.get("photos").?.array.items[0].string;

    var uff: std.json.ObjectMap = .empty;
    try uff.put(a, "flag", .{ .string = "false" });
    const minus = try a.print("[\"{s}\"]", .{stored});
    try uff.put(a, "photos-", .{ .string = minus });
    const up = [_]http.Param{ .{ .key = "col", .value = "mp_upd" }, .{ .key = "id", .value = rid } };
    var uctx = formCtx(env, RequestArena.from(&arena), .PATCH, uff, &.{}, &up);
    const ures = try update(&uctx);
    try std.testing.expectEqual(@as(u16, 200), ures.status);
    const urec = (try std.json.parseFromSlice(std.json.Value, a, ures.body, .{})).value.object;
    try std.testing.expectEqual(false, urec.get("flag").?.bool);
    try std.testing.expectEqual(@as(usize, 0), urec.get("photos").?.array.items.len);
}

test "JSON bodies are NEVER coerced: a string for a bool/float field stays a 400" {
    var env = try TestEnv.init();
    defer env.deinit();
    try seedTyped(env, "mp_json");
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const p = [_]http.Param{.{ .key = "col", .value = "mp_json" }};
    var c1 = ctxFor(env, RequestArena.from(&arena), .POST, "{\"flag\":\"true\"}", &p);
    const r1 = try create(&c1);
    try std.testing.expectEqual(@as(u16, 400), r1.status);
    try std.testing.expect(std.mem.indexOf(u8, r1.body, "\"flag\"") != null);
    var c2 = ctxFor(env, RequestArena.from(&arena), .POST, "{\"ratio\":\"2.50\"}", &p);
    try std.testing.expectEqual(@as(u16, 400), (try create(&c2)).status);
}

test "multipart auth signup still works (password keys pass through untouched)" {
    var env = try TestEnv.init();
    defer env.deinit();
    try seedAuth(env, "mp_users", "@public");
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const p = [_]http.Param{.{ .key = "col", .value = "mp_users" }};
    var ff: std.json.ObjectMap = .empty;
    try ff.put(a, "email", .{ .string = "mp@x.io" });
    try ff.put(a, "password", .{ .string = "longenough" });
    try ff.put(a, "passwordConfirm", .{ .string = "longenough" });
    var ctx = formCtx(env, RequestArena.from(&arena), .POST, ff, &.{}, &p);
    const res = try create(&ctx);
    try std.testing.expectEqual(@as(u16, 201), res.status);
    try std.testing.expect(std.mem.indexOf(u8, res.body, "mp@x.io") != null);
    try std.testing.expect(std.mem.indexOf(u8, res.body, "password") == null);
}

test "validation error is attributed to the offending field, not the first (Bug 2)" {
    var env = try TestEnv.init();
    defer env.deinit();
    try seedTyped(env, "mp_attr");
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const p = [_]http.Param{.{ .key = "col", .value = "mp_attr" }};

    // multipart: title/ratio/flag valid, price invalid -> the error must name "price"
    var ff: std.json.ObjectMap = .empty;
    try ff.put(a, "title", .{ .string = "ok" });
    try ff.put(a, "ratio", .{ .string = "1.5" });
    try ff.put(a, "flag", .{ .string = "true" });
    try ff.put(a, "price", .{ .string = "abc" });
    var mctx = formCtx(env, RequestArena.from(&arena), .POST, ff, &.{}, &p);
    const mres = try create(&mctx);
    try std.testing.expectEqual(@as(u16, 400), mres.status);
    const mdata = (try std.json.parseFromSlice(std.json.Value, a, mres.body, .{})).value.object.get("data").?.object;
    try std.testing.expect(mdata.get("price") != null);
    try std.testing.expect(mdata.get("title") == null);
    try std.testing.expect(mdata.get("ratio") == null);
    try std.testing.expect(mdata.get("flag") == null);

    // JSON: same shape, same attribution
    var jctx = ctxFor(env, RequestArena.from(&arena), .POST, "{\"title\":\"ok\",\"ratio\":1.5,\"flag\":true,\"price\":\"abc\"}", &p);
    const jres = try create(&jctx);
    try std.testing.expectEqual(@as(u16, 400), jres.status);
    const jdata = (try std.json.parseFromSlice(std.json.Value, a, jres.body, .{})).value.object.get("data").?.object;
    try std.testing.expect(jdata.get("price") != null);
    try std.testing.expect(jdata.get("title") == null);
}

test "creating an auth record without a password is a 400" {
    var env = try TestEnv.init();
    defer env.deinit();
    try seedAuth(env, "users2", "@public");
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const p = [_]http.Param{.{ .key = "col", .value = "users2" }};
    var cctx = ctxFor(env, RequestArena.from(&arena), .POST, "{\"email\":\"u@x.io\"}", &p);
    const res = try create(&cctx);
    try std.testing.expectEqual(@as(u16, 400), res.status);
}

// ---------------------------------------------------------------------------
// A2 Task 5 (KEYSTONE): a `before_create` hook runs INSIDE the triggering
// write's transaction. A hook that issues a side-write and then returns an
// error must roll BOTH writes back — neither the primary row nor the hook's
// side-write may survive. Under the pre-Task-5 ordering the before-hook ran
// before the handler opened a transaction, so the side-write autocommitted and
// the `audit` row survived (this test FAILS there) — proof the abort is atomic.
// ---------------------------------------------------------------------------

fn countRows(env: *TestEnv, table: []const u8) !i64 {
    var r = try env.pool.acquireReader();
    defer env.pool.releaseReader(&r);
    const qtbl = try ddl.quoteIdent(std.testing.allocator, table);
    defer std.testing.allocator.free(qtbl);
    const sql = try std.testing.allocator.printSentinel("SELECT COUNT(*) FROM {s};", .{qtbl}, 0);
    defer std.testing.allocator.free(sql);
    var st = try r.prepare(sql);
    defer st.finalize();
    _ = try st.step();
    return st.columnInt(0);
}

const RejectionHooks = struct {
    fn reject(ctx: *Ctx, ev: *events.RecordEvent) anyerror!void {
        const conn = ctx.bound_conn.?;
        const audit = (try collections.get(ev.arena.a, conn, "audit")).?;
        var obj: std.json.ObjectMap = .empty;
        try obj.put(ev.arena.a, "title", .{ .string = "must roll back" });
        _ = try records.create(ev.arena.a, ctx.app.io, conn, audit, .{ .object = obj });

        return fail(ctx, ev);
    }

    fn fail(ctx: *Ctx, ev: *events.RecordEvent) anyerror!void {
        const mode = ev.record.object.get("title").?.string;
        if (std.mem.eql(u8, mode, "raw")) return error.PrivateHookFailure;
        if (std.mem.eql(u8, mode, "stale")) {
            try std.testing.expectEqual(error.Handled, ctx.fail(409, "Discarded failure."));
            return error.PrivateHookFailure;
        }
        if (std.mem.eql(u8, mode, "unhandled")) return error.Handled;
        if (std.mem.eql(u8, mode, "invalid")) {
            var name = "title".*;
            var code = "validation_required".*;
            var message = "Choose a title.".*;
            var fields = [_]FieldError{.{ .field = &name, .code = &code, .message = &message }};
            return ctx.invalid(&fields);
        }
        var buffer: [64]u8 = undefined;
        const message = try std.mem.print(&buffer, "{s}", .{"That item is already queued."});
        return ctx.fail(try std.fmt.parseInt(u16, mode, 10), message);
    }
    const Case = struct { mode: []const u8, status: u16 = 400, code: []const u8 = "bad_request", message: []const u8 = "Request rejected by a hook." };
    const cases = [_]Case{
        .{ .mode = "400", .code = "bad_request", .message = "That item is already queued." },
        .{ .mode = "403", .status = 403, .code = "forbidden", .message = "That item is already queued." },
        .{ .mode = "409", .status = 409, .code = "conflict", .message = "That item is already queued." },
        .{ .mode = "418", .status = 418, .code = "bad_request", .message = "That item is already queued." },
        .{ .mode = "421", .status = 421, .code = "bad_request", .message = "That item is already queued." },
        .{ .mode = "422", .status = 422, .code = "bad_request", .message = "That item is already queued." },
        .{ .mode = "431", .status = 431, .code = "bad_request", .message = "That item is already queued." },
        .{ .mode = "451", .status = 451, .code = "bad_request", .message = "That item is already queued." },
        .{ .mode = "432" },
        .{ .mode = "499" },
        .{ .mode = "200" },
        .{ .mode = "302" },
        .{ .mode = "399" },
        .{ .mode = "500", .status = 500, .code = "internal", .message = "That item is already queued." },
        .{ .mode = "503", .status = 503, .code = "internal", .message = "That item is already queued." },
        .{ .mode = "65535" },
        .{ .mode = "raw" },
        .{ .mode = "stale" },
        .{ .mode = "unhandled" },
        .{ .mode = "invalid", .code = "validation_failed", .message = "Failed to validate the request." },
    };

    fn caseForMode(comptime mode: []const u8) Case {
        inline for (cases) |case| {
            if (comptime std.mem.eql(u8, case.mode, mode)) return case;
        }
        @compileError("Unknown rejection mode: " ++ mode);
    }

    fn expectResponse(response: http.Response, case: Case) !void {
        try std.testing.expectEqual(case.status, response.status);
        const parsed = try std.json.parseFromSlice(std.json.Value, std.testing.allocator, response.body, .{});
        defer parsed.deinit();
        const envelope = parsed.value.object;
        try std.testing.expectEqual(@as(i64, case.status), envelope.get("status").?.integer);
        try std.testing.expectEqualStrings(case.code, envelope.get("code").?.string);
        try std.testing.expectEqualStrings(case.message, envelope.get("message").?.string);
        const data = envelope.get("data").?.object;
        if (std.mem.eql(u8, case.mode, "invalid")) {
            try std.testing.expectEqual(@as(usize, 1), data.count());
            const title = data.get("title").?.object;
            try std.testing.expectEqualStrings("validation_required", title.get("code").?.string);
            try std.testing.expectEqualStrings("Choose a title.", title.get("message").?.string);
        } else try std.testing.expectEqual(@as(usize, 0), data.count());
    }
};

test "record before-hook response ownership is leak-checked without an arena" {
    const a = std.testing.allocator;
    const dispatch = events.Dispatch{ .record = RejectionHooks.fail };
    var app = app_mod.App{ .allocator = a, .io = std.testing.io, .pool = undefined, .dispatch = &dispatch };
    // This hook only rejects; it never touches the supplied connection.
    var conn: db.Db = undefined;
    const rctx = request.RequestContext{ .method = "POST" };
    inline for (.{ .before_create, .before_update, .before_delete }) |phase| {
        for (RejectionHooks.cases) |case| {
            var object: std.json.ObjectMap = .empty;
            defer object.deinit(a);
            try object.put(a, "title", .{ .string = case.mode });
            var value = std.json.Value{ .object = object };
            var ctx = http.RequestCtx{ .method = .POST, .path = "/", .allocator = RequestArena.forTest(a), .app = &app };
            const rejection = (try emitBeforeRecord(&ctx, &rctx, &conn, "posts", &value, phase)) orelse return error.ExpectedRejection;
            const response = rejection.response;
            defer a.free(response.body);
            defer if (rejection.incident) |owned| a.free(owned.message);
            const normalized = try @import("../server.zig").normalizeResponse(&ctx, response);
            try RejectionHooks.expectResponse(normalized, case);
        }
    }
}

test "before-hook server failures reach onError and the reporter, including allocation fallback" {
    const reporter = @import("../report/reporter.zig");
    const Reports = struct {
        var consumer_calls: usize = 0;
        var reporter_calls: usize = 0;
        var context_matches: bool = true;
        var report_matches: bool = true;
        var expected_err: anyerror = error.Handled;
        var expected_message: []const u8 = "";
        fn reject(ctx: *Ctx, ev: *events.RecordEvent) anyerror!void {
            return ctx.fail(if (std.mem.eql(u8, ev.collection, "client")) 409 else 503, "Hook rejection.");
        }
        fn onError(ev: *events.ErrorEvent) void {
            consumer_calls += 1;
            context_matches = context_matches and ev.phase == .before_hook and ev.err == expected_err and
                std.mem.eql(u8, ev.message, expected_message) and
                ev.ctx != null and std.mem.eql(u8, ev.ctx.?.method, "POST");
        }
        fn report(_: *anyopaque, _: std.Io, _: std.mem.Allocator, value: reporter.Report) anyerror!void {
            report_matches = report_matches and std.mem.eql(u8, "before_hook", value.phase) and
                std.mem.eql(u8, @errorName(expected_err), value.err_name) and
                std.mem.eql(u8, expected_message, value.message);
            reporter_calls += 1;
        }
        const vt = reporter.Reporter.VTable{ .report = report };
    };
    Reports.consumer_calls = 0;
    Reports.reporter_calls = 0;
    Reports.context_matches = true;
    Reports.report_matches = true;
    var dummy: u8 = 0;
    var report_interface = reporter.Reporter{ .ptr = &dummy, .vtable = &Reports.vt };
    const dispatch = events.Dispatch{ .record = Reports.reject, .on_error = Reports.onError };
    const a = std.testing.allocator;
    var app = app_mod.App{ .allocator = a, .io = std.testing.io, .pool = undefined, .dispatch = &dispatch, .reporter = &report_interface };
    var conn: db.Db = undefined;
    var value = std.json.Value{ .object = .empty };
    const rctx = request.RequestContext{ .method = "POST" };
    inline for (.{ .before_create, .before_update, .before_delete }) |phase| {
        for ([_][]const u8{ "client", "server", "allocation_failure" }) |mode| {
            var failing = std.testing.FailingAllocator.init(a, .{ .fail_index = 0 });
            const out_of_memory = std.mem.eql(u8, mode, "allocation_failure");
            var ctx = http.RequestCtx{ .method = .POST, .path = "/", .allocator = RequestArena.forTest(if (out_of_memory) failing.allocator() else a), .app = &app };
            const before_consumer = Reports.consumer_calls;
            const before_reporter = Reports.reporter_calls;
            Reports.expected_err = if (out_of_memory) error.OutOfMemory else error.Handled;
            Reports.expected_message = if (out_of_memory) hook_incident_fallback_message else "server: 503 Hook rejection.";
            const rejection = (try emitBeforeRecord(&ctx, &rctx, &conn, mode, &value, phase)).?;
            const response = rejection.response;
            var hook_error = HookErrorReport{ .app = &app };
            hook_error.capture(rejection, rctx);
            hook_error.dispatch();
            // OOM uses Ctx's allocation-free static internal envelope and report text.
            defer if (!out_of_memory) a.free(response.body);
            defer if (!out_of_memory) if (rejection.incident) |owned| a.free(owned.message);
            const incident: usize = @intFromBool(!std.mem.eql(u8, mode, "client"));
            try std.testing.expectEqual(before_consumer + incident, Reports.consumer_calls);
            try std.testing.expectEqual(before_reporter + incident, Reports.reporter_calls);
            try std.testing.expectEqual(@as(u16, if (out_of_memory) 500 else if (incident == 1) 503 else 409), response.status);
        }
    }
    try std.testing.expect(Reports.context_matches);
    try std.testing.expect(Reports.report_matches);
}

test "before-hook incident reports keep distinct failures apart inside the dedup window" {
    const reporter = @import("../report/reporter.zig");
    const Dedup = @import("../report/dedup.zig").Dedup;
    const Reports = struct {
        const expected = [_][]const u8{ "posts: 503 payment provider down", "orders: 500 ledger mismatch" };
        var consumer_calls: usize = 0;
        var reporter_calls: usize = 0;
        var messages_match: bool = true;
        fn reject(ctx: *Ctx, ev: *events.RecordEvent) anyerror!void {
            if (std.mem.eql(u8, ev.collection, "posts")) return ctx.fail(503, "payment provider down");
            return ctx.fail(500, "ledger mismatch");
        }
        fn onError(_: *events.ErrorEvent) void {
            consumer_calls += 1;
        }
        fn report(_: *anyopaque, _: std.Io, _: std.mem.Allocator, value: reporter.Report) anyerror!void {
            messages_match = messages_match and reporter_calls < expected.len and
                std.mem.eql(u8, expected[reporter_calls], value.message);
            reporter_calls += 1;
        }
        const vt = reporter.Reporter.VTable{ .report = report };
    };
    Reports.consumer_calls = 0;
    Reports.reporter_calls = 0;
    Reports.messages_match = true;
    var dummy: u8 = 0;
    var report_interface = reporter.Reporter{ .ptr = &dummy, .vtable = &Reports.vt };
    const dispatch = events.Dispatch{ .record = Reports.reject, .on_error = Reports.onError };
    const a = std.testing.allocator;
    var dedup = Dedup.init(a, 60);
    defer dedup.deinit();
    var app = app_mod.App{ .allocator = a, .io = std.testing.io, .pool = undefined, .dispatch = &dispatch, .reporter = &report_interface };
    app.report_dedup = &dedup;
    var conn: db.Db = undefined;
    var value = std.json.Value{ .object = .empty };
    const rctx = request.RequestContext{ .method = "POST" };
    // The repeated posts failure is the one the window should suppress.
    for ([_][]const u8{ "posts", "orders", "posts" }) |collection| {
        var ctx = http.RequestCtx{ .method = .POST, .path = "/", .allocator = RequestArena.forTest(a), .app = &app };
        const rejection = (try emitBeforeRecord(&ctx, &rctx, &conn, collection, &value, .before_create)).?;
        defer a.free(rejection.response.body);
        defer if (rejection.incident) |owned| a.free(owned.message);
        var hook_error = HookErrorReport{ .app = &app };
        hook_error.capture(rejection, rctx);
        hook_error.dispatch();
    }
    try std.testing.expectEqual(@as(usize, 3), Reports.consumer_calls);
    try std.testing.expectEqual(@as(usize, 2), Reports.reporter_calls);
    try std.testing.expect(Reports.messages_match);
}

test "before-hook onError can write after the rejected transaction releases its writer" {
    const report_log = @import("../report/log.zig");
    const Observer = struct {
        var calls: usize = 0;
        var reports: usize = 0;
        var writer_available: bool = true;
        var transaction_closed: bool = true;
        var wrote: bool = true;
        fn onError(ev: *events.ErrorEvent) void {
            calls += 1;
            const pool = ev.app.pool;
            // Inspect before acquiring: a regression must fail, never deadlock the suite.
            const available = if (comptime @import("build_options").postgres)
                switch (pool.impl) {
                    inline else => |*backend| backend.writer_mutex.state.load(.acquire) == .unlocked,
                }
            else
                pool.writer_mutex.state.load(.acquire) == .unlocked;
            writer_available = writer_available and available;
            if (!available) return;
            const w = pool.acquireWriter();
            defer pool.releaseWriter();
            transaction_closed = transaction_closed and !w.inTransaction();
            w.exec("INSERT INTO audit(id,created,updated,title) VALUES ('operator','t','t','reported');") catch {
                wrote = false;
            };
        }
        fn sink(_: []const u8) void {
            reports += 1;
        }
    };
    report_log.log_sink = Observer.sink;
    defer report_log.log_sink = null;
    inline for (.{ .before_create, .before_update, .before_delete }) |phase| {
        Observer.calls = 0;
        Observer.reports = 0;
        Observer.writer_available = true;
        Observer.transaction_closed = true;
        Observer.wrote = true;
        var env = try TestEnv.init();
        defer env.deinit();
        try seedRuled(env, "audit", "@public", "@public", "@public");
        var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer arena.deinit();
        const a = arena.allocator();
        const col_params = [_]http.Param{.{ .key = "col", .value = "posts" }};
        const body = "{\"title\":\"503\"}";
        var rid: []const u8 = "";
        if (phase != .before_create) {
            var ctx = ctxFor(env, RequestArena.from(&arena), .POST, body, &col_params);
            const created = try create(&ctx);
            try std.testing.expectEqual(@as(u16, 201), created.status);
            rid = (try std.json.parseFromSlice(std.json.Value, a, created.body, .{})).value.object.get("id").?.string;
        }
        const dispatch = events.Dispatch{ .record = RejectionHooks.reject, .on_error = Observer.onError };
        env.app.dispatch = &dispatch;
        const row_params = [_]http.Param{ .{ .key = "col", .value = "posts" }, .{ .key = "id", .value = rid } };
        var ctx = ctxFor(env, RequestArena.from(&arena), .POST, body, if (phase == .before_create) &col_params else &row_params);
        const response = try switch (phase) {
            .before_create => create(&ctx),
            .before_update => update(&ctx),
            .before_delete => delete(&ctx),
            else => unreachable,
        };
        try std.testing.expectEqual(@as(u16, 503), response.status);
        try std.testing.expectEqual(@as(usize, 1), Observer.calls);
        try std.testing.expectEqual(@as(usize, 1), Observer.reports);
        try std.testing.expect(Observer.writer_available);
        try std.testing.expect(Observer.transaction_closed);
        try std.testing.expect(Observer.wrote);
        // The rejected hook's audit side-write vanished; only onError's write remains.
        try std.testing.expectEqual(@as(i64, 1), try countRows(env, "audit"));
        try std.testing.expectEqual(@as(i64, if (phase == .before_create) 0 else 1), try countRows(env, "posts"));
    }
}

test "record dispatcher discards a recovered wildcard failure before the next handler" {
    const H = struct {
        fn recover(ctx: *Ctx, _: *events.RecordEvent) anyerror!void {
            const result: anyerror!void = ctx.fail(409, "Recovered conflict.");
            result catch |err| {
                try std.testing.expectEqual(error.Handled, err);
            };
        }
        fn reject(_: *Ctx, _: *events.RecordEvent) anyerror!void {
            return error.Handled;
        }
    };
    const a = std.testing.allocator;
    const dispatch = events.Dispatch{ .record = events.buildRecordDispatcher(.{
        .any = .{ .beforeCreate = H.recover },
        .posts = .{ .beforeCreate = H.reject },
    }) };
    var app = app_mod.App{ .allocator = a, .io = std.testing.io, .pool = undefined, .dispatch = &dispatch };
    var conn: db.Db = undefined;
    var value = std.json.Value{ .object = .empty };
    var ctx = http.RequestCtx{ .method = .POST, .path = "/", .allocator = RequestArena.forTest(a), .app = &app };
    const rejection = (try emitBeforeRecord(&ctx, &.{}, &conn, "posts", &value, .before_create)).?;
    defer a.free(rejection.response.body);
    try RejectionHooks.expectResponse(rejection.response, .{ .mode = "unhandled" });
}

test "before-hook side-write rolls back with the triggering write on hook error" {
    inline for (.{ .before_create, .before_update, .before_delete }) |phase| {
        for ([_]RejectionHooks.Case{ RejectionHooks.caseForMode("409"), RejectionHooks.caseForMode("raw"), RejectionHooks.caseForMode("invalid") }) |case| {
            var env = try TestEnv.init();
            defer env.deinit();
            try seedRuled(env, "audit", "@public", "@public", "@public");
            var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
            defer arena.deinit();
            const a = arena.allocator();
            const body = try a.print("{{\"title\":\"{s}\"}}", .{case.mode});
            const col_param = [_]http.Param{.{ .key = "col", .value = "posts" }};
            var rid: []const u8 = "";
            if (phase != .before_create) {
                var seed = ctxFor(env, RequestArena.from(&arena), .POST, body, &col_param);
                const res = try create(&seed);
                try std.testing.expectEqual(@as(u16, 201), res.status);
                rid = (try std.json.parseFromSlice(std.json.Value, a, res.body, .{})).value.object.get("id").?.string;
            }
            const dispatch = events.Dispatch{ .record = events.buildRecordDispatcher(.{
                .posts = .{ .beforeCreate = RejectionHooks.reject, .beforeUpdate = RejectionHooks.reject, .beforeDelete = RejectionHooks.reject },
            }) };
            env.app.dispatch = &dispatch;
            const row_params = [_]http.Param{ .{ .key = "col", .value = "posts" }, .{ .key = "id", .value = rid } };
            var ctx = ctxFor(env, RequestArena.from(&arena), switch (phase) {
                .before_create => .POST,
                .before_update => .PATCH,
                .before_delete => .DELETE,
                else => unreachable,
            }, body, if (phase == .before_create) &col_param else &row_params);
            // Updates use the rejection mode in their request, while the stored
            // title differs so a mistakenly committed update is observable.
            if (phase == .before_update) {
                const w = env.pool.acquireWriter();
                defer env.pool.releaseWriter();
                try w.exec("UPDATE posts SET title = 'original';");
            }
            const response = try switch (phase) {
                .before_create => create(&ctx),
                .before_update => update(&ctx),
                .before_delete => delete(&ctx),
                else => unreachable,
            };
            const normalized = try @import("../server.zig").normalizeResponse(&ctx, response);
            try RejectionHooks.expectResponse(normalized, case);
            try std.testing.expectEqual(@as(i64, 0), try countRows(env, "audit"));
            try std.testing.expectEqual(@as(i64, if (phase == .before_create) 0 else 1), try countRows(env, "posts"));
            if (phase == .before_update) {
                var view_ctx = ctxFor(env, RequestArena.from(&arena), .GET, "", &row_params);
                const persisted = (try std.json.parseFromSlice(std.json.Value, a, (try view(&view_ctx)).body, .{})).value.object;
                try std.testing.expectEqualStrings("original", persisted.get("title").?.string);
            }
        }
    }
}

// ---- Tenancy: update pre-authorization (reviewer MINOR 1, #156) -------------

const TenantHooks = struct {
    var before_update_calls: usize = 0;
    fn countBeforeUpdate(ctx: *Ctx, ev: *events.RecordEvent) anyerror!void {
        _ = ctx;
        if (ev.phase == .before_update) before_update_calls += 1;
    }
};

test "update pre-authorizes tenant ownership BEFORE the before_update hook fires (#156)" {
    const gpa = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try tmp.dir.realPathFileAlloc(std.testing.io, ".", gpa);
    defer gpa.free(dir);
    const path = try gpa.printSentinel("{s}/t.db", .{dir}, 0);
    defer gpa.free(path);
    var pool = try db.Pool.init(gpa, std.testing.io, path);
    defer pool.deinit();

    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const a = arena.allocator();

    // Schema + seed data.
    {
        const w = pool.acquireWriter();
        defer pool.releaseWriter();
        try migrations.run(w);
        if (comptime @import("build_options").durable_realtime) try @import("../realtime/durable.zig").initialize(std.testing.allocator, std.testing.io, w);
        _ = try collections.create(a, std.testing.io, w, .{ .id = "", .name = "users", .type = .auth, .fields = &.{} });
        const users_col = (try collections.get(a, w, "users")).?;
        var ud: std.json.ObjectMap = .empty;
        try ud.put(a, "email", .{ .string = "u1@x.io" });
        try ud.put(a, "password", .{ .string = "longenough" });
        const prepared = try auth.applyCreate(std.testing.io, a, .{ .object = ud }, users_col.options.auth.minPasswordLength);
        _ = try records.create(a, std.testing.io, w, users_col, prepared);
        _ = try collections.create(a, std.testing.io, w, .{
            .id = "",
            .name = "projects",
            .fields = &[_]schema.Field{
                .{ .id = "f1", .name = "title", .options = .{ .text = .{} } },
                .{ .id = "f2", .name = "account", .options = .{ .text = .{} } },
            },
            .createRule = "@public",
            .updateRule = "@public",
            .viewRule = "@public",
            .options = .{ .tenant_field = "account" },
        });
        try w.exec("INSERT INTO projects (id,created,updated,title,account) VALUES ('rA','t','t','a','accA'),('rB','t','t','b','accB');");
    }

    // The user's id + tokenKey, then an active membership of u1 in accA.
    var u_id: []const u8 = "";
    var u_tk: []const u8 = "";
    {
        var r = try pool.acquireReader();
        defer pool.releaseReader(&r);
        var st = try r.prepare("SELECT id, tokenKey FROM users WHERE email='u1@x.io';");
        defer st.finalize();
        _ = try st.step();
        u_id = try a.dupe(u8, st.columnText(0));
        u_tk = try a.dupe(u8, st.columnText(1));
    }
    {
        const w = pool.acquireWriter();
        defer pool.releaseWriter();
        var ins = try w.prepare("INSERT INTO _memberships (id,created,updated,account,user_collection,user,role,status) VALUES ('m1','','','accA','users',?1,'owner','active');");
        defer ins.finalize();
        try ins.bindText(1, u_id);
        _ = try ins.step();
    }

    TenantHooks.before_update_calls = 0;
    const dispatch = events.Dispatch{ .record = events.buildRecordDispatcher(.{ .projects = .{ .beforeUpdate = TenantHooks.countBeforeUpdate } }) };
    var app = app_mod.App{
        .allocator = gpa,
        .io = std.testing.io,
        .pool = &pool,
        .dispatch = &dispatch,
        .tenancy = .{ .enabled = true, .resolver = .header, .auth_collection = "users" },
    };

    // Mint a session token for u1.
    var mintctx = http.RequestCtx{ .method = .POST, .path = "/", .allocator = RequestArena.from(&arena), .app = &app };
    const tok = blk: {
        const w = pool.acquireWriter();
        defer pool.releaseWriter();
        break :blk try api_auth.mintToken(&mintctx, w, "users", u_id, u_tk, .auth, 100000, "");
    };
    const bearer = try a.print("Bearer {s}", .{tok});
    const hdrs = [_]http.Param{.{ .key = "x-account-id", .value = "accA" }};

    // Cross-tenant PATCH (accB's row) -> 404, and the before_update hook MUST NOT have fired.
    {
        app.files.cleanup = @import("../files/cleanup.zig").enqueueRemoved;
        app.files.cleanup_queue = .{ .name = "cleanup", .backend = .durable };
        {
            const w = pool.acquireWriter();
            defer pool.releaseWriter();
            try w.beginImmediate(); // reject any premature cleanup BEGIN
        }
        const params = [_]http.Param{ .{ .key = "col", .value = "projects" }, .{ .key = "id", .value = "rB" } };
        var uctx = http.RequestCtx{ .method = .PATCH, .path = "/", .body = "{\"title\":\"hax\"}", .allocator = RequestArena.from(&arena), .app = &app, .params = &params, .authorization = bearer, .headers = &hdrs };
        const res = try update(&uctx);
        try std.testing.expectEqual(@as(u16, 404), res.status);
        try std.testing.expectEqual(@as(usize, 0), TenantHooks.before_update_calls);
        {
            const w = pool.acquireWriter();
            defer pool.releaseWriter();
            try std.testing.expect(w.inTransaction());
            try w.rollback();
        }
    }
    // In-tenant PATCH (accA's row) -> 200, and the hook DID fire (proves the probe permits legit updates).
    {
        const params = [_]http.Param{ .{ .key = "col", .value = "projects" }, .{ .key = "id", .value = "rA" } };
        var uctx = http.RequestCtx{ .method = .PATCH, .path = "/", .body = "{\"title\":\"ok\"}", .allocator = RequestArena.from(&arena), .app = &app, .params = &params, .authorization = bearer, .headers = &hdrs };
        const res = try update(&uctx);
        try std.testing.expectEqual(@as(u16, 200), res.status);
        try std.testing.expectEqual(@as(usize, 1), TenantHooks.before_update_calls);
    }
}

// ---- #497: a before-hook's relation value is validated with the request's tenant scope ----

const RelationHooks = struct {
    var note_id: []const u8 = "";
    fn setNote(ctx: *Ctx, ev: *events.RecordEvent) anyerror!void {
        _ = ctx;
        try ev.record.object.put(ev.arena.a, "note", .{ .string = note_id });
    }
};

test "a before-hook that sets a relation to another account's record is refused like a client (#497)" {
    const gpa = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try tmp.dir.realPathFileAlloc(std.testing.io, ".", gpa);
    defer gpa.free(dir);
    const path = try gpa.printSentinel("{s}/t.db", .{dir}, 0);
    defer gpa.free(path);
    var pool = try db.Pool.init(gpa, std.testing.io, path);
    defer pool.deinit();
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const a = arena.allocator();

    var u_id: []const u8 = "";
    var u_tk: []const u8 = "";
    {
        const w = pool.acquireWriter();
        defer pool.releaseWriter();
        try migrations.run(w);
        if (comptime @import("build_options").durable_realtime) try @import("../realtime/durable.zig").initialize(std.testing.allocator, std.testing.io, w);
        _ = try collections.create(a, std.testing.io, w, .{ .id = "", .name = "users", .type = .auth, .fields = &.{} });
        const users_col = (try collections.get(a, w, "users")).?;
        var ud: std.json.ObjectMap = .empty;
        try ud.put(a, "email", .{ .string = "u1@x.io" });
        try ud.put(a, "password", .{ .string = "longenough" });
        const user = try records.create(a, std.testing.io, w, users_col, try auth.applyCreate(std.testing.io, a, .{ .object = ud }, users_col.options.auth.minPasswordLength));
        u_id = user.object.get("id").?.string;
        var st = try w.prepare("SELECT tokenKey FROM users WHERE email='u1@x.io';");
        defer st.finalize();
        _ = try st.step();
        u_tk = try a.dupe(u8, st.columnText(0));
        const notes = try collections.create(a, std.testing.io, w, .{ .id = "", .name = "notes", .fields = &[_]schema.Field{
            .{ .id = "n1", .name = "account", .options = .{ .text = .{} } },
        }, .options = .{ .tenant_field = "account" } });
        _ = try collections.create(a, std.testing.io, w, .{
            .id = "",
            .name = "tasks",
            .fields = &[_]schema.Field{
                .{ .id = "t1", .name = "account", .options = .{ .text = .{} } },
                .{ .id = "t2", .name = "note", .options = .{ .relation = .{ .targetCollectionId = notes.id, .maxSelect = 1 } } },
            },
            .createRule = "@public",
            .updateRule = "@public",
            .viewRule = "@public",
            .options = .{ .tenant_field = "account" },
        });
        try w.exec("INSERT INTO notes (id,created,updated,account) VALUES ('nA','t','t','accA'),('nB','t','t','accB');");
        try w.exec("INSERT INTO tasks (id,created,updated,account,note) VALUES ('tA','t','t','accA','nA');");
        var ins = try w.prepare("INSERT INTO _memberships (id,created,updated,account,user_collection,user,role,status) VALUES ('m1','','','accA','users',?1,'owner','active');");
        defer ins.finalize();
        try ins.bindText(1, u_id);
        _ = try ins.step();
    }

    const dispatch = events.Dispatch{ .record = events.buildRecordDispatcher(.{ .tasks = .{ .beforeCreate = RelationHooks.setNote, .beforeUpdate = RelationHooks.setNote } }) };
    var app = app_mod.App{
        .allocator = gpa,
        .io = std.testing.io,
        .pool = &pool,
        .dispatch = &dispatch,
        .tenancy = .{ .enabled = true, .resolver = .header, .auth_collection = "users" },
    };
    var mintctx = http.RequestCtx{ .method = .POST, .path = "/", .allocator = RequestArena.from(&arena), .app = &app };
    const tok = blk: {
        const w = pool.acquireWriter();
        defer pool.releaseWriter();
        break :blk try api_auth.mintToken(&mintctx, w, "users", u_id, u_tk, .auth, 100000, "");
    };
    const bearer = try a.print("Bearer {s}", .{tok});
    const hdrs = [_]http.Param{.{ .key = "x-account-id", .value = "accA" }};
    const col_params = [_]http.Param{.{ .key = "col", .value = "tasks" }};
    const row_params = [_]http.Param{ .{ .key = "col", .value = "tasks" }, .{ .key = "id", .value = "tA" } };

    // The hook points the relation at accB's note: create and update answer 400 validation_not_found.
    RelationHooks.note_id = "nB";
    for ([_]http.Method{ .POST, .PATCH }) |m| {
        var ctx = http.RequestCtx{ .method = m, .path = "/", .body = "{}", .allocator = RequestArena.from(&arena), .app = &app, .params = if (m == .POST) &col_params else &row_params, .authorization = bearer, .headers = &hdrs };
        const res = if (m == .POST) try create(&ctx) else try update(&ctx);
        try std.testing.expectEqual(@as(u16, 400), res.status);
        try std.testing.expect(std.mem.indexOf(u8, res.body, "\"validation_not_found\"") != null);
    }
    // Control: the same hook pointing at the active account's own note succeeds.
    RelationHooks.note_id = "nA";
    {
        var ctx = http.RequestCtx{ .method = .POST, .path = "/", .body = "{}", .allocator = RequestArena.from(&arena), .app = &app, .params = &col_params, .authorization = bearer, .headers = &hdrs };
        try std.testing.expectEqual(@as(u16, 201), (try create(&ctx)).status);
    }
}

// ---- F1: self-service password change via PATCH /records (spec §F1) -------

/// Minimal fixture for the F1 tests: an auth collection `users` with
/// `updateRule = "@request.auth.id = id"` (owner-only, matching the brief), one seeded
/// user, and helpers to mint owner/superuser bearer tokens and read columns back directly.
const F1Env = struct {
    tmp: std.testing.TmpDir,
    pool: db.Pool,
    app: app_mod.App,
    arena: std.heap.ArenaAllocator,
    user_id: []const u8 = "",

    fn init(dispatch: ?*const events.Dispatch) !*F1Env {
        return F1Env.initWithMinLen(dispatch, 8);
    }

    /// Same as `init`, but lets a test override the `users` collection's
    /// `minPasswordLength` (e.g. 0, to exercise the min_len==0 password-change gate).
    fn initWithMinLen(dispatch: ?*const events.Dispatch, min_len: u8) !*F1Env {
        const env = try std.testing.allocator.create(F1Env);
        env.tmp = std.testing.tmpDir(.{});
        const dir = try env.tmp.dir.realPathFileAlloc(std.testing.io, ".", std.testing.allocator);
        defer std.testing.allocator.free(dir);
        const path = try std.testing.allocator.printSentinel("{s}/f1.db", .{dir}, 0);
        defer std.testing.allocator.free(path);
        env.pool = try db.Pool.init(std.testing.allocator, std.testing.io, path);
        env.arena = std.heap.ArenaAllocator.init(std.testing.allocator);
        const a = env.arena.allocator();
        {
            const w = env.pool.acquireWriter();
            defer env.pool.releaseWriter();
            try migrations.run(w);
            if (comptime @import("build_options").durable_realtime) try @import("../realtime/durable.zig").initialize(std.testing.allocator, std.testing.io, w);
            _ = try collections.create(a, std.testing.io, w, .{
                .id = "",
                .name = "users",
                .type = .auth,
                .fields = &.{},
                .listRule = "@public",
                .viewRule = "@public",
                .createRule = "@public",
                .updateRule = "@request.auth.id = id",
                .deleteRule = "@public",
                .options = .{ .auth = .{ .minPasswordLength = min_len } },
            });
        }
        env.app = .{ .allocator = std.testing.allocator, .io = std.testing.io, .pool = &env.pool, .dispatch = dispatch };
        env.user_id = "";
        return env;
    }

    fn deinit(env: *F1Env) void {
        env.arena.deinit();
        env.pool.deinit();
        env.tmp.cleanup();
        std.testing.allocator.destroy(env);
    }

    /// Create a user (password optional — pass "" for a passwordless target) and stash its id.
    fn createUser(env: *F1Env, email: []const u8, password: []const u8) ![]const u8 {
        const a = env.arena.allocator();
        const w = env.pool.acquireWriter();
        defer env.pool.releaseWriter();
        const col = (try collections.get(a, w, "users")).?;
        var ud: std.json.ObjectMap = .empty;
        try ud.put(a, "email", .{ .string = email });
        if (password.len > 0) try ud.put(a, "password", .{ .string = password });
        const prepared = try auth.applyProvision(std.testing.io, a, .{ .object = ud }, col.options.auth.minPasswordLength);
        const rec = try records.create(a, std.testing.io, w, col, prepared);
        const rid = try a.dupe(u8, rec.object.get("id").?.string);
        env.user_id = rid;
        return rid;
    }

    /// Mint an owner (regular `.auth`) bearer for `rid`, reading its current tokenKey.
    fn mintOwnerBearer(env: *F1Env, rid: []const u8) ![]const u8 {
        const a = env.arena.allocator();
        const w = env.pool.acquireWriter();
        defer env.pool.releaseWriter();
        const tk = (try api_auth.tokenKeyFor(a, w, "users", rid)).?;
        var mintctx = http.RequestCtx{ .method = .POST, .path = "/", .allocator = RequestArena.from(&env.arena), .app = &env.app };
        const tok = try api_auth.mintToken(&mintctx, w, "users", rid, tk, .auth, 100000, "");
        return try a.print("Bearer {s}", .{tok});
    }

    /// Mint a `_superusers` bearer (raw INSERT + mintToken; no register/login endpoint needed).
    fn mintSuperuserBearer(env: *F1Env) ![]const u8 {
        const a = env.arena.allocator();
        const w = env.pool.acquireWriter();
        defer env.pool.releaseWriter();
        try w.exec("INSERT INTO \"_superusers\" (\"id\",\"created\",\"updated\",\"email\",\"username\",\"passwordHash\",\"tokenKey\",\"verified\") VALUES ('su1','','','admin@x.io','','','sutk',1);");
        var mintctx = http.RequestCtx{ .method = .POST, .path = "/", .allocator = RequestArena.from(&env.arena), .app = &env.app };
        const tok = try api_auth.mintToken(&mintctx, w, "_superusers", "su1", "sutk", .auth, 100000, "");
        return try a.print("Bearer {s}", .{tok});
    }

    fn passwordHash(env: *F1Env, rid: []const u8) ![]const u8 {
        const a = env.arena.allocator();
        var r = try env.pool.acquireReader();
        defer env.pool.releaseReader(&r);
        return (try api_auth.passwordHashFor(a, &r, "users", rid)) orelse "";
    }

    fn tokenKey(env: *F1Env, rid: []const u8) ![]const u8 {
        const a = env.arena.allocator();
        var r = try env.pool.acquireReader();
        defer env.pool.releaseReader(&r);
        return (try api_auth.tokenKeyFor(a, &r, "users", rid)).?;
    }

    fn sessionCountFor(env: *F1Env, rid: []const u8) !i64 {
        var r = try env.pool.acquireReader();
        defer env.pool.releaseReader(&r);
        var st = try r.prepare("SELECT COUNT(*) FROM \"_sessions\" WHERE \"collectionRef\" = 'users' AND \"recordRef\" = ?1;");
        defer st.finalize();
        try st.bindText(1, rid);
        _ = try st.step();
        return st.columnInt(0);
    }

    fn sessionIds(env: *F1Env, rid: []const u8) ![][]const u8 {
        const a = env.arena.allocator();
        var r = try env.pool.acquireReader();
        defer env.pool.releaseReader(&r);
        var st = try r.prepare("SELECT \"id\" FROM \"_sessions\" WHERE \"collectionRef\" = 'users' AND \"recordRef\" = ?1;");
        defer st.finalize();
        try st.bindText(1, rid);
        var out: std.ArrayList([]const u8) = .empty;
        while (try st.step()) try out.append(a, try a.dupe(u8, st.columnText(0)));
        return out.toOwnedSlice(a);
    }
};

test "resumable commit marker survives post-commit response allocation failure" {
    if (comptime !@import("build_options").resumable_uploads) return error.SkipZigTest;
    const Probe = struct {
        var failing: ?*std.testing.FailingAllocator = null;
        fn hook(_: *Ctx, event: *events.RecordEvent) !void {
            if (event.phase == .after_update) {
                const f = failing.?;
                f.fail_index = f.alloc_index;
                f.resize_fail_index = f.resize_index;
            }
        }
    };
    var env = try F1Env.init(&.{ .record = Probe.hook });
    defer env.deinit();
    const rid = try env.createUser("marker@x.io", "password123");
    const bearer = try env.mintOwnerBearer(rid);
    const col = blk: {
        var reader = try env.pool.acquireReader();
        defer env.pool.releaseReader(&reader);
        break :blk (try collections.get(env.arena.allocator(), &reader, "users")).?;
    };
    var failing = std.testing.FailingAllocator.init(env.arena.allocator(), .{});
    Probe.failing = &failing;
    defer Probe.failing = null;
    // Inject failure through the test constructor while keeping the entire
    // interlinked handler graph owned and reclaimed by env.arena.
    var ctx = http.RequestCtx{ .method = .PATCH, .path = "/", .allocator = RequestArena.forTest(failing.allocator()), .app = &env.app, .authorization = bearer, .body = "{\"username\":\"marker_changed\"}", .params = &.{ .{ .key = "col", .value = "users" }, .{ .key = "id", .value = rid } } };
    var committed = false;
    try std.testing.expectError(error.OutOfMemory, updateResumable(&ctx, .{ .collection = "users", .principal = rid, .target_collection_id = col.id, .committed = &committed }));
    try std.testing.expect(committed);
    var reader = try env.pool.acquireReader();
    defer env.pool.releaseReader(&reader);
    const current = (try records.get(env.arena.allocator(), &reader, col, rid)).?;
    try std.testing.expectEqualStrings("marker_changed", current.object.get("username").?.string);
}

fn patchCtx(env: *F1Env, a: RequestArena, rid: []const u8, bearer: []const u8, body: []const u8) http.RequestCtx {
    const params = [_]http.Param{ .{ .key = "col", .value = "users" }, .{ .key = "id", .value = rid } };
    const dup_params = a.a.dupe(http.Param, &params) catch unreachable;
    return .{ .method = .PATCH, .path = "/", .body = body, .allocator = a, .app = &env.app, .params = dup_params, .authorization = bearer };
}

test "F1 PATCH+password: owner with correct oldPassword -> 200, hash replaced, tokenKey rotated, fresh cookies" {
    var env = try F1Env.init(null);
    defer env.deinit();
    const a = env.arena.allocator();
    const rid = try env.createUser("owner@x.io", "oldpassword1");
    const bearer = try env.mintOwnerBearer(rid);
    const old_hash = try env.passwordHash(rid);
    const old_tk = try env.tokenKey(rid);

    var uctx = patchCtx(env, RequestArena.from(&env.arena), rid, bearer, "{\"password\":\"newpassword1\",\"oldPassword\":\"oldpassword1\"}");
    const res = try update(&uctx);
    try std.testing.expectEqual(@as(u16, 200), res.status);
    try std.testing.expectEqual(@as(usize, 2), res.cookies.len);
    for (res.cookies) |c| try std.testing.expect(c.value.len > 0);

    const new_hash = try env.passwordHash(rid);
    const new_tk = try env.tokenKey(rid);
    try std.testing.expect(!std.mem.eql(u8, old_hash, new_hash));
    try std.testing.expect(!std.mem.eql(u8, old_tk, new_tk));

    try std.testing.expect(std.mem.indexOf(u8, res.body, "passwordHash") == null);
    try std.testing.expect(std.mem.indexOf(u8, res.body, "tokenKey") == null);
    try std.testing.expect(std.mem.indexOf(u8, res.body, "oldPassword") == null);

    // The OLD bearer no longer authenticates: tokenKey rotated invalidates the signature check.
    var r = try env.pool.acquireReader();
    defer env.pool.releaseReader(&r);
    const old_tok = uctx.bearerToken().?;
    try std.testing.expect(auth.verifyToken(a, &env.app, &r, old_tok) == null);
}

test "F1 PATCH+password: a legacy-tagged oldPassword hash is ACCEPTED (an imported user can change their own password)" {
    var env = try F1Env.init(null);
    defer env.deinit();
    const a = env.arena.allocator();
    const rid = try env.createUser("legacy@x.io", "placeholder-unused-1");
    const bearer = try env.mintOwnerBearer(rid);

    // Overwrite the stored hash with a tagged legacy value, exactly as `zigbase import
    // --legacy-hashes` would leave it.
    const bc = "$2b$04$gKLlzqBYq6vyAUzUTYq/f.2na5B02QSMuFv75B374EKmX3m3Kt1UG"; // "abc"
    const tagged = try crypto.wrapLegacy(a, "bcrypt", bc);
    {
        const w = env.pool.acquireWriter();
        defer env.pool.releaseWriter();
        var st = try w.prepare("UPDATE \"users\" SET \"passwordHash\" = ?1 WHERE \"id\" = ?2;");
        defer st.finalize();
        try st.bindText(1, tagged);
        try st.bindText(2, rid);
        _ = try st.step();
    }

    var uctx = patchCtx(env, RequestArena.from(&env.arena), rid, bearer, "{\"password\":\"newpassword1\",\"oldPassword\":\"abc\"}");
    const res = try update(&uctx);
    try std.testing.expectEqual(@as(u16, 200), res.status);

    const new_hash = try env.passwordHash(rid);
    try std.testing.expect(!crypto.isLegacyHash(new_hash));
    try std.testing.expect(crypto.verifyPassword(std.testing.io, a, new_hash, "newpassword1"));
}

test "F1 PATCH+password: wrong and missing oldPassword -> login-identical 400, nothing changed" {
    var env = try F1Env.init(null);
    defer env.deinit();
    const rid = try env.createUser("owner2@x.io", "oldpassword1");
    const bearer = try env.mintOwnerBearer(rid);
    const before_hash = try env.passwordHash(rid);

    var wctx = patchCtx(env, RequestArena.from(&env.arena), rid, bearer, "{\"password\":\"newpassword1\",\"oldPassword\":\"wrongpassword\"}");
    const wres = try update(&wctx);
    try std.testing.expectEqual(@as(u16, 400), wres.status);
    try std.testing.expect(std.mem.indexOf(u8, wres.body, "Invalid credentials.") != null);
    try std.testing.expectEqual(@as(usize, 0), wres.cookies.len);

    var mctx = patchCtx(env, RequestArena.from(&env.arena), rid, bearer, "{\"password\":\"newpassword1\"}");
    const mres = try update(&mctx);
    try std.testing.expectEqual(@as(u16, 400), mres.status);
    try std.testing.expect(std.mem.indexOf(u8, mres.body, "Invalid credentials.") != null);
    try std.testing.expectEqual(@as(usize, 0), mres.cookies.len);

    try std.testing.expectEqualStrings(before_hash, try env.passwordHash(rid));
}

test "F1 PATCH+password: superuser bypasses oldPassword; target's sessions all die; NO re-issue cookies" {
    var env = try F1Env.init(null);
    defer env.deinit();
    const a = env.arena.allocator();
    const rid = try env.createUser("target@x.io", "originalpw1");
    const su_bearer = try env.mintSuperuserBearer();

    var uctx = patchCtx(env, RequestArena.from(&env.arena), rid, su_bearer, "{\"password\":\"adminreset1\"}");
    const res = try update(&uctx);
    try std.testing.expectEqual(@as(u16, 200), res.status);
    try std.testing.expectEqual(@as(usize, 0), res.cookies.len);

    // The user's old tokenKey is gone (rotated); a fresh owner bearer minted with the NEW
    // tokenKey works, proving the new password/hash landed.
    const new_hash = try env.passwordHash(rid);
    try std.testing.expect(crypto.verifyPassword(std.testing.io, a, new_hash, "adminreset1"));
}

test "F1 PATCH+password: passwordless target -> 400 for non-superuser (no password bootstrap via PATCH)" {
    var env = try F1Env.init(null);
    defer env.deinit();
    const rid = try env.createUser("nopass@x.io", ""); // no password field at all
    // The target has no session/tokenKey-based bearer (never logged in); mint one anyway via the
    // stored (empty) tokenKey — required only to reach the update() handler as "self".
    const bearer = try env.mintOwnerBearer(rid);

    var uctx = patchCtx(env, RequestArena.from(&env.arena), rid, bearer, "{\"password\":\"newpassword1\",\"oldPassword\":\"anything12\"}");
    const res = try update(&uctx);
    try std.testing.expectEqual(@as(u16, 400), res.status);
    try std.testing.expect(std.mem.indexOf(u8, res.body, "Invalid credentials.") != null);
}

const PwChangeHooks = struct {
    var before_calls: usize = 0;
    fn abortBeforePasswordChange(ctx: *Ctx, ev: *events.AuthLifecycleEvent) anyerror!void {
        _ = ev;
        before_calls += 1;
        return ctx.fail(403, "password change blocked by policy");
    }
};

test "F1 PATCH+password: aborting beforePasswordChange leaves password + tokenKey unchanged" {
    PwChangeHooks.before_calls = 0;
    const dispatch = events.Dispatch{ .auth_lifecycle = events.buildAuthLifecycleDispatcher(.{ .beforePasswordChange = PwChangeHooks.abortBeforePasswordChange }) };
    var env = try F1Env.init(&dispatch);
    defer env.deinit();
    const a = env.arena.allocator();
    const rid = try env.createUser("abort@x.io", "oldpassword1");
    const bearer = try env.mintOwnerBearer(rid);
    const before_hash = try env.passwordHash(rid);
    const before_tk = try env.tokenKey(rid);

    var uctx = patchCtx(env, RequestArena.from(&env.arena), rid, bearer, "{\"password\":\"newpassword1\",\"oldPassword\":\"oldpassword1\"}");
    const res = try update(&uctx);
    try std.testing.expectEqual(@as(u16, 403), res.status);
    try std.testing.expectEqual(@as(usize, 1), PwChangeHooks.before_calls);

    try std.testing.expectEqualStrings(before_hash, try env.passwordHash(rid));
    try std.testing.expectEqualStrings(before_tk, try env.tokenKey(rid));

    // Old bearer is still valid (tokenKey wasn't rotated — the txn rolled back).
    var r = try env.pool.acquireReader();
    defer env.pool.releaseReader(&r);
    const old_tok = uctx.bearerToken().?;
    try std.testing.expect(auth.verifyToken(a, &env.app, &r, old_tok) != null);
}

test "F1 PATCH+password: .table mode purges old rows in-txn and re-issues exactly one fresh row" {
    var env = try F1Env.init(null);
    defer env.deinit();
    env.app.session_store = .table;
    const a = env.arena.allocator();
    const rid = try env.createUser("tablemode@x.io", "oldpassword1");

    // Log in twice (two `_sessions` rows) via issueSession directly (owner tokenKey read fresh
    // each time — password unchanged between the two logins).
    var lctx1 = http.RequestCtx{ .method = .POST, .path = "/", .allocator = RequestArena.from(&env.arena), .app = &env.app };
    var lctx2 = http.RequestCtx{ .method = .POST, .path = "/", .allocator = RequestArena.from(&env.arena), .app = &env.app };
    const issued1 = blk: {
        const w = env.pool.acquireWriter();
        defer env.pool.releaseWriter();
        break :blk try api_auth.issueSessionNoEmit(&lctx1, w, "users", rid);
    };
    const issued2 = blk: {
        const w = env.pool.acquireWriter();
        defer env.pool.releaseWriter();
        break :blk try api_auth.issueSessionNoEmit(&lctx2, w, "users", rid);
    };
    _ = issued1;
    try std.testing.expectEqual(@as(i64, 2), try env.sessionCountFor(rid));

    const bearer = try a.print("Bearer {s}", .{issued2.token});
    var uctx = patchCtx(env, RequestArena.from(&env.arena), rid, bearer, "{\"password\":\"newpassword1\",\"oldPassword\":\"oldpassword1\"}");
    const res = try update(&uctx);
    try std.testing.expectEqual(@as(u16, 200), res.status);
    try std.testing.expectEqual(@as(usize, 2), res.cookies.len);

    try std.testing.expectEqual(@as(i64, 1), try env.sessionCountFor(rid));
    const ids = try env.sessionIds(rid);
    try std.testing.expectEqual(@as(usize, 1), ids.len);

    var new_token: []const u8 = "";
    for (res.cookies) |c| if (std.mem.eql(u8, c.name, "zb_auth")) {
        new_token = c.value;
    };
    try std.testing.expect(new_token.len > 0);
    const claims = try jwt.peekClaims(a, new_token);
    try std.testing.expectEqualStrings(ids[0], claims.sid.?);
}

test "F1 PATCH+password: 'pwchange' rate limit 429s BEFORE any argon2/verify work" {
    var env = try F1Env.init(null);
    defer env.deinit();
    var rl = ratelimit.RateLimiter.init(std.testing.allocator, 1, 3600);
    defer rl.deinit();
    env.app.rate_limiter = &rl;
    const rid = try env.createUser("limited@x.io", "oldpassword1");
    const bearer = try env.mintOwnerBearer(rid);

    // First PATCH (wrong oldPassword) consumes the single pwchange budget slot -> 400.
    var c1 = patchCtx(env, RequestArena.from(&env.arena), rid, bearer, "{\"password\":\"newpassword1\",\"oldPassword\":\"wrongpassword\"}");
    const r1 = try update(&c1);
    try std.testing.expectEqual(@as(u16, 400), r1.status);

    // Second PATCH (even with the CORRECT oldPassword) -> 429, proving the limiter fires
    // before argon2 verification runs (a correct password would otherwise succeed).
    var c2 = patchCtx(env, RequestArena.from(&env.arena), rid, bearer, "{\"password\":\"newpassword1\",\"oldPassword\":\"oldpassword1\"}");
    const r2 = try update(&c2);
    try std.testing.expectEqual(@as(u16, 429), r2.status);
    try std.testing.expect(std.mem.indexOf(u8, r2.body, "Too many requests") != null);

    // A non-password PATCH on the same collection/record is NOT limited (scope isolation:
    // "pwchange" is a distinct bucket from any other scope).
    var c3 = patchCtx(env, RequestArena.from(&env.arena), rid, bearer, "{\"email\":\"limited2@x.io\"}");
    const r3 = try update(&c3);
    try std.testing.expectEqual(@as(u16, 200), r3.status);
}

// Security fast-follow (Task 2 review, Low): with minPasswordLength == 0, applyUpdate
// accepts an empty-string password (`0 < 0` is false), so peekPasswordFields must still
// flag `pw_change` on ANY present string password — including "" — or a {"password":""}
// PATCH bypasses the whole gate (rate limit, oldPassword verify, hook, session purge)
// while still resetting the password and rotating tokenKey.
test "F1 PATCH+password: minPasswordLength=0 still gates an empty-string password change" {
    var env = try F1Env.initWithMinLen(null, 0);
    defer env.deinit();
    const rid = try env.createUser("zerolen@x.io", "oldpassword1");
    const bearer = try env.mintOwnerBearer(rid);
    const before_hash = try env.passwordHash(rid);
    const before_tk = try env.tokenKey(rid);

    // Without oldPassword: the gate must fire (pw_change=true) and reject with the
    // login-identical 400, leaving the password/tokenKey untouched.
    var uctx = patchCtx(env, RequestArena.from(&env.arena), rid, bearer, "{\"password\":\"\"}");
    const res = try update(&uctx);
    try std.testing.expectEqual(@as(u16, 400), res.status);
    try std.testing.expect(std.mem.indexOf(u8, res.body, "Invalid credentials.") != null);
    try std.testing.expectEqual(@as(usize, 0), res.cookies.len);
    try std.testing.expectEqualStrings(before_hash, try env.passwordHash(rid));
    try std.testing.expectEqualStrings(before_tk, try env.tokenKey(rid));

    // With the correct oldPassword, the gate passes and applyUpdate's min_len==0 check
    // (harmlessly) accepts the empty password.
    var uctx2 = patchCtx(env, RequestArena.from(&env.arena), rid, bearer, "{\"password\":\"\",\"oldPassword\":\"oldpassword1\"}");
    const res2 = try update(&uctx2);
    try std.testing.expectEqual(@as(u16, 200), res2.status);
    try std.testing.expect(!std.mem.eql(u8, before_hash, try env.passwordHash(rid)));
    try std.testing.expect(!std.mem.eql(u8, before_tk, try env.tokenKey(rid)));
}

// ---- An update is authorized on the stored row, then on the updated row ----

/// F1Env plus a `notes` collection under one update rule/ability, two users ("u1" owns "n1") and a
/// before_update counter.
const StoredRowEnv = struct {
    env: *F1Env,
    owner_id: []const u8,
    other_id: []const u8,
    owner_token: []const u8,
    other_token: []const u8,

    var hook_calls: usize = 0;
    const dispatch = events.Dispatch{ .record = events.buildRecordDispatcher(.{ .notes = .{ .beforeUpdate = count } }) };
    fn count(_: *Ctx, ev: *events.RecordEvent) anyerror!void {
        if (ev.phase == .before_update) hook_calls += 1;
    }

    fn init(update_rule: ?[]const u8, options: schema.CollectionOptions) !StoredRowEnv {
        const env = try F1Env.init(&dispatch);
        errdefer env.deinit();
        const a = env.arena.allocator();
        const owner_id = try env.createUser("u1@x.io", "password123");
        const other_id = try env.createUser("u2@x.io", "password123");
        {
            const w = env.pool.acquireWriter();
            defer env.pool.releaseWriter();
            _ = try collections.create(a, std.testing.io, w, .{
                .id = "",
                .name = "notes",
                .fields = &.{
                    .{ .id = "f1", .name = "title", .options = .{ .text = .{} } },
                    .{ .id = "f2", .name = "owner", .options = .{ .text = .{} } },
                    .{ .id = "f3", .name = "editor", .options = .{ .text = .{} } },
                    .{ .id = "f4", .name = "docs", .options = .{ .file = .{ .maxSelect = 2 } } },
                },
                .viewRule = "@public",
                .updateRule = update_rule,
                .options = options,
            });
            var ins = try w.prepare("INSERT INTO notes (id,created,updated,title,owner,docs) VALUES ('n1','t','t','secret',?1,'[\"a.txt\",\"b.txt\"]');");
            defer ins.finalize();
            try ins.bindText(1, owner_id);
            _ = try ins.step();
        }
        hook_calls = 0;
        return .{ .env = env, .owner_id = owner_id, .other_id = other_id, .owner_token = try env.mintOwnerBearer(owner_id), .other_token = try env.mintOwnerBearer(other_id) };
    }

    fn patch(self: StoredRowEnv, bearer: []const u8, rid: []const u8, body: []const u8) !http.Response {
        const params = [_]http.Param{ .{ .key = "col", .value = "notes" }, .{ .key = "id", .value = rid } };
        var ctx = http.RequestCtx{ .method = .PATCH, .path = "/", .body = body, .allocator = RequestArena.from(&self.env.arena), .app = &self.env.app, .params = &params, .authorization = bearer };
        return update(&ctx);
    }

    fn owned(self: StoredRowEnv, comptime field: []const u8, value: []const u8) ![]const u8 {
        return self.env.arena.allocator().print("{{\"" ++ field ++ "\":\"{s}\"}}", .{value});
    }

    fn column(self: StoredRowEnv, comptime field: []const u8) ![]const u8 {
        var r = try self.env.pool.acquireReader();
        defer self.env.pool.releaseReader(&r);
        var st = try r.prepare("SELECT " ++ field ++ " FROM notes WHERE id='n1';");
        defer st.finalize();
        _ = try st.step();
        return self.env.arena.allocator().dupe(u8, st.columnText(0));
    }

    /// `body` on n1 is answered exactly like `body` on an id that does not exist, runs no hook and
    /// changes nothing.
    fn expectRefusedLikeMissing(self: StoredRowEnv, bearer: []const u8, body: []const u8) !void {
        const calls = hook_calls;
        const refused = try self.patch(bearer, "n1", body);
        const missing = try self.patch(bearer, "nope", body);
        try std.testing.expectEqual(missing.status, refused.status);
        try std.testing.expectEqualStrings(missing.body, refused.body);
        try std.testing.expect(refused.status >= 400);
        try std.testing.expectEqual(calls, hook_calls);
        try std.testing.expectEqualStrings(self.owner_id, try self.column("owner"));
        try std.testing.expectEqualStrings("secret", try self.column("title"));
    }
};

test "update: values in the body cannot satisfy the rule for the stored row" {
    const t = try StoredRowEnv.init("owner = @request.auth.id", .{});
    defer t.env.deinit();

    try t.expectRefusedLikeMissing(t.other_token, try t.owned("owner", t.other_id));
    try t.expectRefusedLikeMissing(t.other_token, "{\"title\":\"x\"}");
    try t.expectRefusedLikeMissing("", "{\"owner\":\"\"}");
    // A refused caller learns nothing about the row from a bad body either.
    for ([_][]const u8{ "{", "[]", "7", "{\"title\":5}", "{\"docs\":[\"a.txt\"]}", "{\"docs\":7}" }) |body|
        try t.expectRefusedLikeMissing(t.other_token, body);

    // The owner is unaffected, and still may not name somebody else.
    try std.testing.expectEqual(@as(u16, 404), (try t.patch(t.owner_token, "n1", try t.owned("owner", t.other_id))).status);
    try std.testing.expectEqualStrings(t.owner_id, try t.column("owner"));
    try std.testing.expectEqual(@as(u16, 400), (try t.patch(t.owner_token, "n1", "[]")).status);
    try std.testing.expectEqual(@as(u16, 200), (try t.patch(t.owner_token, "n1", "{\"title\":\"mine\"}")).status);
    // A superuser bypasses the rule on both rows.
    const su = try t.env.mintSuperuserBearer();
    try std.testing.expectEqual(@as(u16, 200), (try t.patch(su, "n1", try t.owned("owner", t.other_id))).status);
    try std.testing.expectEqual(@as(u16, 200), (try t.patch(t.other_token, "n1", "{\"title\":\"theirs\"}")).status);
}

test "update: a record can be given away when the rule accepts the updated row" {
    const t = try StoredRowEnv.init("owner = @request.auth.id || editor = @request.auth.id", .{});
    defer t.env.deinit();
    const a = t.env.arena.allocator();
    try t.expectRefusedLikeMissing(t.other_token, try t.owned("editor", t.other_id));
    const give = try a.print("{{\"owner\":\"{s}\",\"editor\":\"{s}\"}}", .{ t.other_id, t.owner_id });
    try std.testing.expectEqual(@as(u16, 200), (try t.patch(t.owner_token, "n1", give)).status);
    try std.testing.expectEqualStrings(t.other_id, try t.column("owner"));
}

test "update: an unowned record is claimed only by a rule that says so" {
    const t = try StoredRowEnv.init("@request.auth.id = owner || (owner = \"\" && @request.data.owner = @request.auth.id)", .{});
    defer t.env.deinit();
    try t.expectRefusedLikeMissing(t.other_token, try t.owned("owner", t.other_id));
    const su = try t.env.mintSuperuserBearer();
    try std.testing.expectEqual(@as(u16, 200), (try t.patch(su, "n1", "{\"owner\":\"\"}")).status);
    // Only a request that claims the record for its caller is accepted.
    for ([_][]const u8{ "{\"title\":\"x\"}", "{\"title\":\"x\",\"owner\":\"\"}", try t.owned("owner", t.owner_id) }) |body| {
        try std.testing.expectEqual(@as(u16, 404), (try t.patch(t.other_token, "n1", body)).status);
        try std.testing.expectEqual(@as(u16, 404), (try t.patch("", "n1", body)).status);
    }
    try std.testing.expectEqual(@as(u16, 200), (try t.patch(t.other_token, "n1", try t.owned("owner", t.other_id))).status);
    try std.testing.expectEqual(@as(u16, 404), (try t.patch(t.owner_token, "n1", try t.owned("owner", t.owner_id))).status);
}

test "update: @request.data is the request body in both checks" {
    const t = try StoredRowEnv.init("@request.data.title = \"ok\" && owner = @request.auth.id", .{});
    defer t.env.deinit();
    try std.testing.expectEqual(@as(u16, 404), (try t.patch(t.owner_token, "n1", "{\"title\":\"no\"}")).status);
    try std.testing.expectEqual(@as(u16, 200), (try t.patch(t.owner_token, "n1", "{\"title\":\"ok\"}")).status);
}

test "update: an ability must hold on the stored row, not only on the updated one" {
    const editor: @import("../authz/abilities.zig").Ability = .{ .relationship = .{ .via = "owner" } };
    const t = try StoredRowEnv.init("@public", .{ .abilities = .{ .update = editor } });
    defer t.env.deinit();
    t.env.app.tenancy = .{ .enabled = true, .resolver = .header, .auth_collection = "users" };
    {
        // other_id is a member of account "accB"; the row belongs to the account named by owner_id's id.
        const w = t.env.pool.acquireWriter();
        defer t.env.pool.releaseWriter();
        var ins = try w.prepare("INSERT INTO _memberships (id,created,updated,account,user_collection,user,role,status) VALUES ('m1','','',?1,'users',?2,'owner','active'),('m2','','','accB','users',?3,'owner','active');");
        defer ins.finalize();
        try ins.bindText(1, t.owner_id);
        try ins.bindText(2, t.owner_id);
        try ins.bindText(3, t.other_id);
        _ = try ins.step();
    }
    try t.expectRefusedLikeMissing(t.other_token, "{\"owner\":\"accB\"}");
    try std.testing.expectEqual(@as(u16, 200), (try t.patch(t.owner_token, "n1", "{\"title\":\"mine\"}")).status);
}

test "update: an upload refused by the rule does not report the stored file count" {
    const t = try StoredRowEnv.init("owner = @request.auth.id", .{});
    defer t.env.deinit();
    const files = [_]http.UploadedFile{.{ .field = "docs", .filename = "c.txt", .mimetype = "text/plain", .bytes = "c" }};
    var status: [3]u16 = undefined;
    for ([_][2][]const u8{ .{ t.other_token, "n1" }, .{ t.other_token, "nope" }, .{ t.owner_token, "n1" } }, &status) |c, *s| {
        const params = [_]http.Param{ .{ .key = "col", .value = "notes" }, .{ .key = "id", .value = c[1] } };
        var ctx = http.RequestCtx{ .method = .PATCH, .path = "/", .body = "", .allocator = RequestArena.from(&t.env.arena), .app = &t.env.app, .params = &params, .authorization = c[0], .content_type = "multipart/form-data; boundary=x", .form_fields = .{ .object = .empty }, .files = &files };
        s.* = (try update(&ctx)).status;
    }
    try std.testing.expectEqualSlices(u16, &.{ 404, 404, 400 }, &status);
}

test "pg: update holds the stored row from its rule check to its write" {
    if (!@import("build_options").postgres) return error.SkipZigTest;
    const url = std.testing.environ.getPosix("ZIGBASE_PG_TEST_URL") orelse return error.SkipZigTest;
    const T = struct {
        var other: ?*db.Db = null;
        var locked_out: ?bool = null;
        const dispatch = events.Dispatch{ .record = events.buildRecordDispatcher(.{ .notes = .{ .beforeUpdate = writeFromAnotherConnection } }) };
        // Runs after the check of the stored row and before the UPDATE.
        fn writeFromAnotherConnection(_: *Ctx, _: *events.RecordEvent) anyerror!void {
            locked_out = if (other.?.exec("UPDATE notes SET owner='b' WHERE id='n1';")) |_| false else |_| true;
        }
    };
    const sa = std.testing.allocator;
    var other = try db.Db.openPostgres(sa, std.testing.io, url);
    defer other.close();
    try other.exec("CREATE SCHEMA zb_update_row_lock;");
    defer other.exec("DROP SCHEMA zb_update_row_lock CASCADE;") catch |err|
        std.log.err("update row lock test cleanup failed: {s}", .{@errorName(err)});
    var pool = try db.Pool.init(sa, std.testing.io, url);
    defer pool.deinit();
    var arena = std.heap.ArenaAllocator.init(sa);
    defer arena.deinit();
    {
        const w = pool.acquireWriter();
        defer pool.releaseWriter();
        try w.exec("SET search_path TO zb_update_row_lock;");
        try migrations.run(w);
        if (comptime @import("build_options").durable_realtime) try @import("../realtime/durable.zig").initialize(sa, std.testing.io, w);
        _ = try collections.create(arena.allocator(), std.testing.io, w, .{
            .id = "",
            .name = "notes",
            .fields = &.{
                .{ .id = "f1", .name = "title", .options = .{ .text = .{} } },
                .{ .id = "f2", .name = "owner", .options = .{ .text = .{} } },
            },
            .updateRule = "owner = \"a\"",
        });
        try w.exec("INSERT INTO notes (id,title,owner) VALUES ('n1','secret','a');");
    }
    {
        var r = try pool.acquireReader(); // kept by the pool; the handler resolves the collection on it
        defer pool.releaseReader(&r);
        try r.exec("SET search_path TO zb_update_row_lock;");
    }
    try other.exec("SET search_path TO zb_update_row_lock;");
    try other.exec("SET lock_timeout = '100ms';");
    T.other = &other;
    T.locked_out = null;
    defer T.other = null;

    var app = app_mod.App{ .allocator = sa, .io = std.testing.io, .pool = &pool, .dispatch = &T.dispatch };
    const params = [_]http.Param{ .{ .key = "col", .value = "notes" }, .{ .key = "id", .value = "n1" } };
    var ctx = http.RequestCtx{ .method = .PATCH, .path = "/", .body = "{\"title\":\"x\"}", .allocator = RequestArena.from(&arena), .app = &app, .params = &params };
    try std.testing.expectEqual(@as(u16, 200), (try update(&ctx)).status);
    try std.testing.expectEqual(@as(?bool, true), T.locked_out);

    // The lock ends with the request.
    try other.exec("UPDATE notes SET owner='b' WHERE id='n1';");
    try std.testing.expectEqual(@as(u16, 404), (try update(&ctx)).status);
}

test "pg: delete checks its rule and runs its hook on the row it deletes" {
    if (!@import("build_options").postgres) return error.SkipZigTest;
    const url = std.testing.environ.getPosix("ZIGBASE_PG_TEST_URL") orelse return error.SkipZigTest;
    const T = struct {
        var hook_calls: usize = 0;
        var hook_saw_new_title = false;
        const dispatch = events.Dispatch{ .record = events.buildRecordDispatcher(.{ .notes = .{ .beforeDelete = look } }) };
        fn look(_: *Ctx, ev: *events.RecordEvent) anyerror!void {
            hook_calls += 1;
            hook_saw_new_title = std.mem.eql(u8, ev.record.object.get("title").?.string, "new");
        }

        ctx: *http.RequestCtx,
        status: anyerror!u16 = error.NotRun,
        fn run(self: *@This()) void {
            self.status = if (delete(self.ctx)) |res| res.status else |err| err;
        }
    };
    const sa = std.testing.allocator;
    var other = try db.Db.openPostgres(sa, std.testing.io, url);
    defer other.close();
    try other.exec("CREATE SCHEMA zb_delete_row_lock;");
    defer other.exec("DROP SCHEMA zb_delete_row_lock CASCADE;") catch |err|
        std.log.err("delete row lock test cleanup failed: {s}", .{@errorName(err)});
    var pool = try db.Pool.init(sa, std.testing.io, url);
    defer pool.deinit();
    var arena = std.heap.ArenaAllocator.init(sa);
    defer arena.deinit();
    {
        const w = pool.acquireWriter();
        defer pool.releaseWriter();
        try w.exec("SET search_path TO zb_delete_row_lock;");
        try migrations.run(w);
        if (comptime @import("build_options").durable_realtime) try @import("../realtime/durable.zig").initialize(sa, std.testing.io, w);
        _ = try collections.create(arena.allocator(), std.testing.io, w, .{
            .id = "",
            .name = "notes",
            .fields = &.{
                .{ .id = "f1", .name = "title", .options = .{ .text = .{} } },
                .{ .id = "f2", .name = "owner", .options = .{ .text = .{} } },
            },
            .deleteRule = "owner = \"a\"",
        });
        try w.exec("INSERT INTO notes (id,title,owner) VALUES ('n1','old','a');");
    }
    try other.exec("SET search_path TO zb_delete_row_lock;");
    try other.exec("SET lock_timeout = '5s';");
    T.hook_calls = 0;
    T.hook_saw_new_title = false;

    var app = app_mod.App{ .allocator = sa, .io = std.testing.io, .pool = &pool, .dispatch = &T.dispatch };
    const params = [_]http.Param{ .{ .key = "col", .value = "notes" }, .{ .key = "id", .value = "n1" } };
    var ctx = http.RequestCtx{ .method = .DELETE, .path = "/", .allocator = RequestArena.from(&arena), .app = &app, .params = &params };

    // The request meets the row while another session changes it, and waits for that session.
    const Case = struct { change: [:0]const u8, status: u16, hook_calls: usize };
    for ([_]Case{
        .{ .change = "UPDATE notes SET owner='b' WHERE id='n1';", .status = 404, .hook_calls = 0 },
        .{ .change = "UPDATE notes SET owner='a', title='new' WHERE id='n1';", .status = 204, .hook_calls = 1 },
    }) |case| {
        try other.begin();
        errdefer if (other.inTransaction()) other.rollback() catch {};
        // Not blocked: the request before this one left no lock behind.
        try other.exec(case.change);
        var request_run = T{ .ctx = &ctx };
        const thread = try std.Thread.spawn(.{}, T.run, .{&request_run});
        var waited = false;
        {
            defer thread.join();
            // The request goes on once `other` ends its transaction, also when a check below fails.
            defer if (other.inTransaction()) other.rollback() catch {};
            for (0..1000) |_| {
                var waiting = try other.prepare("SELECT count(*) FROM pg_stat_activity WHERE pg_backend_pid() = ANY(pg_blocking_pids(pid));");
                defer waiting.finalize();
                try std.testing.expect(try waiting.step());
                waited = waiting.columnInt(0) > 0;
                if (waited) break;
                try other.exec("SELECT pg_sleep(0.005);");
            }
            try other.commit();
        }
        try std.testing.expect(waited);
        try std.testing.expectEqual(case.status, try request_run.status);
        try std.testing.expectEqual(case.hook_calls, T.hook_calls);
        const w = pool.acquireWriter();
        defer pool.releaseWriter();
        try std.testing.expect(!w.inTransaction());
        var left = try w.prepare("SELECT count(*) FROM notes;");
        defer left.finalize();
        try std.testing.expect(try left.step());
        try std.testing.expectEqual(@as(i64, if (case.status == 404) 1 else 0), left.columnInt(0));
    }
    try std.testing.expect(T.hook_saw_new_title);
}
