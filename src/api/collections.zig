const std = @import("std");
const RequestArena = @import("../request_arena.zig").RequestArena;
const http = @import("../http.zig");
const app_mod = @import("../app.zig");
const db = @import("../db.zig");
const migrations = @import("../migrations.zig");
const schema = @import("../schema.zig");
const collections = @import("../collections.zig");
const auth = @import("../auth.zig");
const crypto = @import("../crypto.zig");
const jwt = @import("../jwt.zig");
const ApiError = @import("error.zig").ApiError;
const FieldError = @import("error.zig").FieldError;
const codes = @import("../error_codes.zig");
const secrets = @import("../oauth/secrets.zig");
const oauth_api = @import("oauth.zig");
const field_policy = @import("../field_policy.zig");

pub const OAuthPrepError = error{BadOAuthConfig} || std.mem.Allocator.Error;

/// Merge OAuth2 provider config from `def` with any stored secrets in `existing`: an EMPTY
/// incoming clientSecret preserves the stored one (secrets are redacted on read, so a
/// read-modify-write round trip must not blank them). Also encrypts a fresh plaintext secret
/// and validates provider endpoints (resolvable + https). Mutates `def.options.auth.oauth2` in
/// place using `alloc`. No HTTP dependency — shared by the REST handlers and `zigbase schema
/// apply` so both obey one rule. Callers that have a request context should use
/// `prepareOAuthConfig`.
pub fn mergeOAuthConfig(io: std.Io, alloc: std.mem.Allocator, jwt_secret: []const u8, def: *schema.Collection, existing: ?schema.Collection) OAuthPrepError!void {
    if (def.type != .auth) return;
    const provs = def.options.auth.oauth2.providers;
    if (provs.len == 0) return;
    const out = try alloc.alloc(schema.OAuth2Provider, provs.len);
    for (provs, 0..) |p, i| {
        var np = p;
        if (oauth_api.resolveProvider(np) == null) return error.BadOAuthConfig;
        if (np.clientSecret.len == 0) {
            if (existing) |ex| {
                for (ex.options.auth.oauth2.providers) |xp| {
                    if (std.mem.eql(u8, xp.name, np.name)) {
                        np.clientSecret = xp.clientSecret;
                        break;
                    }
                }
            }
            if (np.clientSecret.len == 0 and np.enabled) return error.BadOAuthConfig;
        } else if (!secrets.isEncrypted(np.clientSecret)) {
            np.clientSecret = try secrets.encryptSecret(io, alloc, jwt_secret, np.clientSecret);
        }
        out[i] = np;
    }
    def.options.auth.oauth2.providers = out;
}

/// HTTP wrapper around `mergeOAuthConfig`: on a config error, render the 400 the handlers
/// already return. Returns the response to short-circuit with, or null to continue.
pub fn prepareOAuthConfig(ctx: *http.RequestCtx, def: *schema.Collection, existing: ?schema.Collection) !?http.Response {
    const app = ctx.app.?;
    mergeOAuthConfig(app.io, ctx.allocator.a, app.jwt_secret, def, existing) catch |e| switch (e) {
        error.BadOAuthConfig => return try ApiError.badRequest("Invalid OAuth2 provider config (endpoints must be https).").toResponse(ctx.allocator.a),
        error.OutOfMemory => return error.OutOfMemory,
    };
    return null;
}

/// True if the request carries a valid superuser token. Uses a short-lived reader connection.
fn isSuperuser(ctx: *http.RequestCtx) bool {
    const app = ctx.app orelse return false;
    var r = app.pool.acquireReader() catch return false;
    defer app.pool.releaseReader(&r);
    const authed = (auth.authenticate(app.io, ctx.allocator.a, app, ctx, &r) catch null) orelse return false;
    return authed.is_superuser;
}

fn requireSuperuser(ctx: *http.RequestCtx) !?http.Response {
    if (isSuperuser(ctx)) return null;
    // Building the 403 body allocates (JSON on the request arena), so OutOfMemory is reachable —
    // propagate it to the server's 500 backstop rather than `catch unreachable` (#29).
    return try ApiError.forbidden().toResponse(ctx.allocator.a);
}

/// Frozen-collection-metadata mode (issue #234): when `app.collections_frozen` is set the
/// runtime collection-DDL endpoints are categorically disabled (schema evolves via
/// `.migrations` + a redeploy). Returns a 403 response to short-circuit; null when not frozen.
fn rejectIfFrozen(ctx: *http.RequestCtx, app: *app_mod.App) !?http.Response {
    if (!app.collections_frozen) return null;
    return try ApiError.withCode(
        403,
        .collections_frozen,
        "Collections are frozen (`.collections_frozen`); schema changes require a migration and a redeploy.",
    ).toResponse(ctx.allocator.a);
}

fn validationResponse(ctx: *http.RequestCtx) !http.Response {
    const verrs = collections.last_errors orelse &[_]schema.ValidationError{};
    const fes = try ctx.allocator.a.alloc(FieldError, verrs.len);
    for (verrs, 0..) |e, i| fes[i] = .{ .field = e.field, .code = e.code, .message = e.message };
    return ApiError.validation(fes).toResponse(ctx.allocator.a);
}

pub fn list(ctx: *http.RequestCtx) anyerror!http.Response {
    if (try requireSuperuser(ctx)) |resp| return resp;
    const app = ctx.app.?;
    const w = app.pool.acquireWriter();
    defer app.pool.releaseWriter();
    const cols = try collections.list(ctx.allocator.a, w);
    var arr: std.json.Array = std.json.Array.init(ctx.allocator.a);
    for (cols) |c| {
        const cj = try schema.collectionToJson(ctx.allocator.a, c);
        try arr.append((try std.json.parseFromSlice(std.json.Value, ctx.allocator.a, cj, .{})).value);
    }
    var root: std.json.ObjectMap = .empty;
    try root.put(ctx.allocator.a, "items", .{ .array = arr });
    const body = try std.json.Stringify.valueAlloc(ctx.allocator.a, std.json.Value{ .object = root }, .{});
    return .{ .status = 200, .body = body };
}

pub fn create(ctx: *http.RequestCtx) anyerror!http.Response {
    if (try requireSuperuser(ctx)) |resp| return resp;
    const app = ctx.app.?;
    if (try rejectIfFrozen(ctx, app)) |resp| return resp;
    const def = schema.parseCollectionInput(ctx.allocator.a, ctx.body, null) catch |err| switch (err) {
        error.InvalidMinPasswordLength => return ApiError.validation(&.{.{
            .field = "options.auth.minPasswordLength",
            .code = codes.s(.validation_value),
            .message = "Minimum password length must be an integer from 0 to 255.",
        }}).toResponse(ctx.allocator.a),
        error.OutOfMemory => return error.OutOfMemory,
        else => return ApiError.badRequest("Invalid request body.").toResponse(ctx.allocator.a),
    };
    // Fail-closed: can't create an encrypted field with no field key configured
    // (the startup guard only inspects comptime collections). Without this, an
    // encrypted field created at runtime would be unwritable / leak intent.
    if (schema.hasEncryptedField(def) and db.poolFieldCipher(app.pool) == null)
        return ApiError.badRequest("Encrypted fields require ZIGBASE_FIELD_KEY to be configured.").toResponse(ctx.allocator.a);
    const w = app.pool.acquireWriter();
    defer app.pool.releaseWriter();
    var def_mut = def;
    if (try prepareOAuthConfig(ctx, &def_mut, null)) |resp| return resp;
    try w.beginImmediate();
    defer if (w.inTransaction()) w.rollback() catch {};
    try @import("../schema_gen.zig").lock(w);
    if (try validateRules(ctx, w, def_mut)) |resp| return resp;
    const created = collections.create(ctx.allocator.a, app.io, w, def_mut) catch |e| switch (e) {
        error.AuthIdentityIndexConflict => return ApiError.badRequest(@import("../auth_identity_index.zig").last_error).toResponse(ctx.allocator.a),
        error.Validation => return validationResponse(ctx),
        // The pre-check (`get() != null`) catches the common duplicate; error.Constraint covers a
        // duplicate that races in between the pre-check and the write — still a 409, never a 500.
        error.StorageNamespaceConflict => return ApiError.conflict("Storage namespace remains reserved by an existing or deleted collection.").toResponse(ctx.allocator.a),
        error.Conflict, error.Constraint => return ApiError.conflict("Collection already exists.").toResponse(ctx.allocator.a),
        error.SearchDisabled => return ApiError.badRequest("Full-text search is not enabled in this build; remove `searchable` from the fields.").toResponse(ctx.allocator.a),
        else => return e,
    };
    try w.commit();
    if (app.col_cache) |cc| cc.invalidate(); // R1-4: collection DDL invalidates the metadata cache
    return .{ .status = 201, .body = try schema.collectionToJson(ctx.allocator.a, created) };
}

pub fn get(ctx: *http.RequestCtx) anyerror!http.Response {
    if (try requireSuperuser(ctx)) |resp| return resp;
    const app = ctx.app.?;
    const key = ctx.param("idOrName") orelse return ApiError.notFound().toResponse(ctx.allocator.a);
    const w = app.pool.acquireWriter();
    defer app.pool.releaseWriter();
    const col = (try collections.get(ctx.allocator.a, w, key)) orelse return ApiError.notFound().toResponse(ctx.allocator.a);
    return .{ .status = 200, .body = try schema.collectionToJson(ctx.allocator.a, col) };
}

pub fn update(ctx: *http.RequestCtx) anyerror!http.Response {
    if (try requireSuperuser(ctx)) |resp| return resp;
    const app = ctx.app.?;
    if (try rejectIfFrozen(ctx, app)) |resp| return resp;
    const key = ctx.param("idOrName") orelse return ApiError.notFound().toResponse(ctx.allocator.a);
    const w = app.pool.acquireWriter();
    defer app.pool.releaseWriter();
    const sqlite = db.dbDialect(w).kind == .sqlite;
    if (sqlite) try w.exec("PRAGMA foreign_keys=OFF;");
    defer if (sqlite) w.exec("PRAGMA foreign_keys=ON;") catch {};
    try w.beginImmediate();
    defer if (w.inTransaction()) w.rollback() catch {};
    try @import("../schema_gen.zig").lock(w);
    const existing = try collections.get(ctx.allocator.a, w, key);
    // Parsed against the stored collection: an update keeps its type.
    const def = schema.parseCollectionInput(ctx.allocator.a, ctx.body, if (existing) |old| old.type else null) catch |err| switch (err) {
        error.InvalidMinPasswordLength => return ApiError.validation(&.{.{
            .field = "options.auth.minPasswordLength",
            .code = codes.s(.validation_value),
            .message = "Minimum password length must be an integer from 0 to 255.",
        }}).toResponse(ctx.allocator.a),
        error.CollectionTypeChange => return ApiError.validation(&.{.{
            .field = schema.type_change.field,
            .code = schema.type_change.code,
            .message = schema.type_change.message,
        }}).toResponse(ctx.allocator.a),
        error.OutOfMemory => return error.OutOfMemory,
        else => return ApiError.badRequest("Invalid request body.").toResponse(ctx.allocator.a),
    };
    if (schema.hasEncryptedField(def) and db.poolFieldCipher(app.pool) == null)
        return ApiError.badRequest("Encrypted fields require ZIGBASE_FIELD_KEY to be configured.").toResponse(ctx.allocator.a);
    var def_mut = def;
    if (try prepareOAuthConfig(ctx, &def_mut, existing)) |resp| return resp;
    // The built-in superuser table is not an application schema: permit auth
    // options only, without rebuilding its table or relaxing reserved names.
    if (existing) |old| {
        if (std.mem.eql(u8, old.name, "_superusers")) {
            if (def_mut.fields.len != 0 or def_mut.indexes.len != 0 or
                def_mut.listRule != null or def_mut.viewRule != null or def_mut.createRule != null or
                def_mut.updateRule != null or def_mut.deleteRule != null)
                return ApiError.badRequest("Superuser updates accept auth options only; omit fields, indexes, and access rules.").toResponse(ctx.allocator.a);
            var updated = old;
            updated.options.auth = def_mut.options.auth;
            const identity_index = @import("../auth_identity_index.zig");
            for (updated.options.auth.identityFields) |field| {
                identity_index.ensure(ctx.allocator.a, w, updated.name, field) catch |err| switch (err) {
                    error.AuthIdentityIndexConflict => return ApiError.badRequest(identity_index.last_error).toResponse(ctx.allocator.a),
                    else => return err,
                };
            }
            const options = try schema.optionsToJson(ctx.allocator.a, updated, false);
            const dialect = db.dbDialect(w);
            var st = try w.prepare(try dialect.renumberPlaceholders(ctx.allocator.a, "UPDATE \"_collections\" SET \"options\"=?1 WHERE \"name\"='_superusers';"));
            defer st.finalize();
            try st.bindText(1, options);
            _ = try st.step();
            try w.commit();
            if (app.col_cache) |cc| cc.invalidate();
            return .{ .status = 200, .body = try schema.collectionToJson(ctx.allocator.a, updated) };
        }
    }
    // The engine preserves names on update; validate the same effective definition.
    if (existing) |old| def_mut.name = old.name;
    if (try validateRules(ctx, w, def_mut)) |resp| return resp;
    const updated = collections.update(ctx.allocator.a, app.io, w, key, def_mut) catch |e| switch (e) {
        error.AuthIdentityIndexConflict => return ApiError.badRequest(@import("../auth_identity_index.zig").last_error).toResponse(ctx.allocator.a),
        error.NotFound => return ApiError.notFound().toResponse(ctx.allocator.a),
        error.MigrationObjectConflict, error.UnsafeSqliteRebuild => return ApiError.badRequest(collections.last_rebuild_error).toResponse(ctx.allocator.a),
        error.Validation => return validationResponse(ctx),
        error.Conflict, error.Constraint => return ApiError.conflict(if (collections.last_rebuild_error.len > 0) collections.last_rebuild_error else "Conflict.").toResponse(ctx.allocator.a),
        error.SearchDisabled => return ApiError.badRequest("Full-text search is not enabled in this build; remove `searchable` from the fields.").toResponse(ctx.allocator.a),
        else => return e,
    };
    try w.commit();
    if (app.col_cache) |cc| cc.invalidate(); // R1-4: collection DDL invalidates the metadata cache
    return .{ .status = 200, .body = try schema.collectionToJson(ctx.allocator.a, updated) };
}

fn validateRules(ctx: *http.RequestCtx, w: *db.Db, def: schema.Collection) !?http.Response {
    const lint = @import("../rules_lint.zig");
    const live = try collections.list(ctx.allocator.a, w);
    const report = try lint.checkChanges(ctx.allocator.a, w, live, &.{def}, false);
    for (report.findings) |finding| {
        if (!std.mem.eql(u8, finding.severity, "error")) continue;
        const message = try ctx.allocator.a.print("{s} collection '{s}' {s}: {s} ({s}).", .{ if (std.mem.eql(u8, finding.collection, def.name)) "Proposed" else "Retained (different)", finding.collection, finding.rule, finding.message, finding.code });
        return try ApiError.badRequest(message).toResponse(ctx.allocator.a);
    }
    return null;
}

pub fn delete(ctx: *http.RequestCtx) anyerror!http.Response {
    if (try requireSuperuser(ctx)) |resp| return resp;
    const app = ctx.app.?;
    if (try rejectIfFrozen(ctx, app)) |resp| return resp;
    const key = ctx.param("idOrName") orelse return ApiError.notFound().toResponse(ctx.allocator.a);
    const w = app.pool.acquireWriter();
    defer app.pool.releaseWriter();
    collections.delete(ctx.allocator.a, w, key) catch |e| switch (e) {
        error.NotFound => return ApiError.notFound().toResponse(ctx.allocator.a),
        error.Conflict => return ApiError.conflict("Collection is referenced by a relation.").toResponse(ctx.allocator.a),
        error.SearchDisabled => return ApiError.badRequest("Full-text search is not enabled in this build, so its search index cannot be dropped.").toResponse(ctx.allocator.a),
        else => return e,
    };
    if (app.col_cache) |cc| cc.invalidate(); // R1-4: collection DDL invalidates the metadata cache
    return .{ .status = 204, .body = "" };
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
        }
        env.app = .{ .allocator = std.testing.allocator, .io = std.testing.io, .pool = &env.pool };
        return env;
    }
    fn deinit(env: *TestEnv) void {
        env.pool.deinit();
        env.tmp.cleanup();
        std.testing.allocator.destroy(env);
    }

    fn superuserToken(env: *TestEnv, a: std.mem.Allocator) ![]const u8 {
        const w = env.app.pool.acquireWriter();
        defer env.app.pool.releaseWriter();
        try w.exec("INSERT INTO \"_superusers\" (\"id\",\"created\",\"updated\",\"email\",\"username\",\"passwordHash\",\"tokenKey\",\"verified\") VALUES ('su1','','','admin@x.io','','','sutk',1);");
        const key = crypto.deriveKey(env.app.jwt_secret, "sutk");
        return jwt.sign(a, .{ .id = "su1", .collection = "_superusers", .type = .auth, .iat = 0, .exp = 9999999999 }, &key);
    }
};

fn ctxFor(env: *TestEnv, arena: RequestArena, method: http.Method, path: []const u8, body: []const u8, params: []const http.Param) http.RequestCtx {
    return .{ .method = method, .path = path, .body = body, .allocator = arena, .app = &env.app, .params = params };
}

test "create then get then list a collection over handlers" {
    var env = try TestEnv.init();
    defer env.deinit();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const auth_hdr = try a.print("Bearer {s}", .{try env.superuserToken(a)});

    const body =
        \\{"name":"posts","fields":[{"id":"","name":"title","type":"text","options":{}}]}
    ;
    var cctx = ctxFor(env, RequestArena.from(&arena), .POST, "/api/collections", body, &.{});
    cctx.authorization = auth_hdr;
    const cres = try create(&cctx);
    try std.testing.expectEqual(@as(u16, 201), cres.status);
    try std.testing.expect(std.mem.indexOf(u8, cres.body, "\"name\":\"posts\"") != null);

    var gctx = ctxFor(env, RequestArena.from(&arena), .GET, "/api/collections/posts", "", &.{.{ .key = "idOrName", .value = "posts" }});
    gctx.authorization = auth_hdr;
    const gres = try get(&gctx);
    try std.testing.expectEqual(@as(u16, 200), gres.status);

    var lctx = ctxFor(env, RequestArena.from(&arena), .GET, "/api/collections", "", &.{});
    lctx.authorization = auth_hdr;
    const lres = try list(&lctx);
    try std.testing.expectEqual(@as(u16, 200), lres.status);
    try std.testing.expect(std.mem.startsWith(u8, lres.body, "{\"items\":["));
    try std.testing.expect(std.mem.indexOf(u8, lres.body, "\"posts\"") != null);

    var bad_create = ctxFor(env, RequestArena.from(&arena), .POST, "/api/collections",
        \\{"name":"bad","fields":[],"viewRule":"missing = @request.auth.id"}
    , &.{});
    bad_create.authorization = auth_hdr;
    const refused = try create(&bad_create);
    try std.testing.expectEqual(@as(u16, 400), refused.status);
    try std.testing.expect(std.mem.indexOf(u8, refused.body, "UnknownField") != null);
    var bad_update = ctxFor(env, RequestArena.from(&arena), .PATCH, "/api/collections/posts",
        \\{"name":"posts","fields":[],"viewRule":"title = 'x'"}
    , &.{.{ .key = "idOrName", .value = "posts" }});
    bad_update.authorization = auth_hdr;
    try std.testing.expectEqual(@as(u16, 400), (try update(&bad_update)).status);
    const after = try get(&gctx);
    try std.testing.expect(std.mem.indexOf(u8, after.body, "\"title\"") != null);

    const posts = blk: {
        const writer = env.pool.acquireWriter();
        defer env.pool.releaseWriter();
        break :blk (try collections.get(a, writer, "posts")).?;
    };
    const comments_body = try a.print("{{\"name\":\"comments\",\"fields\":[{{\"id\":\"\",\"name\":\"author\",\"type\":\"relation\",\"options\":{{\"targetCollectionId\":\"{s}\",\"maxSelect\":1}}}}],\"viewRule\":\"author.title != ''\"}}", .{posts.id});
    var comments_ctx = ctxFor(env, RequestArena.from(&arena), .POST, "/api/collections", comments_body, &.{});
    comments_ctx.authorization = auth_hdr;
    try std.testing.expectEqual(@as(u16, 201), (try create(&comments_ctx)).status);
    // No local invalid rule: only comments' retained relation traversal becomes invalid.
    bad_update.body =
        \\{"name":"posts","fields":[]}
    ;
    const cross_refused = try update(&bad_update);
    try std.testing.expectEqual(@as(u16, 400), cross_refused.status);
    try std.testing.expect(std.mem.indexOf(u8, cross_refused.body, "comments") != null);
    try std.testing.expect(std.mem.indexOf(u8, cross_refused.body, "Retained (different)") != null);
    // A legacy invalid rule anywhere in the retained graph also blocks unrelated DDL.
    {
        const writer = env.pool.acquireWriter();
        defer env.pool.releaseWriter();
        try writer.exec("UPDATE _collections SET viewRule='missing = 1' WHERE name='comments';");
    }
    bad_create.body =
        \\{"name":"unrelated","fields":[]}
    ;
    const legacy_refused = try create(&bad_create);
    try std.testing.expectEqual(@as(u16, 400), legacy_refused.status);
    try std.testing.expect(std.mem.indexOf(u8, legacy_refused.body, "comments") != null);
}

test "collections_frozen 403s the runtime DDL endpoints without mutating collections (#234)" {
    var env = try TestEnv.init();
    defer env.deinit();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const auth_hdr = try a.print("Bearer {s}", .{try env.superuserToken(a)});

    // Seed a collection while NOT frozen — the default path is unchanged.
    {
        const body =
            \\{"name":"posts","fields":[{"id":"","name":"title","type":"text","options":{}}]}
        ;
        var cctx = ctxFor(env, RequestArena.from(&arena), .POST, "/api/collections", body, &.{});
        cctx.authorization = auth_hdr;
        try std.testing.expectEqual(@as(u16, 201), (try create(&cctx)).status);
    }
    const count_before = (try collections.list(a, env.pool.acquireWriter())).len;
    env.pool.releaseWriter();

    // Freeze: every runtime collection-DDL endpoint must now 403.
    env.app.collections_frozen = true;

    {
        const body =
            \\{"name":"comments","fields":[{"id":"","name":"body","type":"text","options":{}}]}
        ;
        var cctx = ctxFor(env, RequestArena.from(&arena), .POST, "/api/collections", body, &.{});
        cctx.authorization = auth_hdr;
        const res = try create(&cctx);
        try std.testing.expectEqual(@as(u16, 403), res.status);
        // Discriminating: the machine code, not an incidental substring of the message.
        const parsed = try std.json.parseFromSlice(std.json.Value, std.testing.allocator, res.body, .{});
        defer parsed.deinit();
        try std.testing.expectEqualStrings("collections_frozen", parsed.value.object.get("code").?.string);
        try std.testing.expectEqual(@as(i64, 403), parsed.value.object.get("status").?.integer);
    }
    {
        const body =
            \\{"name":"posts","fields":[{"id":"","name":"title","type":"text","options":{}},{"id":"","name":"extra","type":"text","options":{}}]}
        ;
        var uctx = ctxFor(env, RequestArena.from(&arena), .PUT, "/api/collections/posts", body, &.{.{ .key = "idOrName", .value = "posts" }});
        uctx.authorization = auth_hdr;
        try std.testing.expectEqual(@as(u16, 403), (try update(&uctx)).status);
    }
    {
        var dctx = ctxFor(env, RequestArena.from(&arena), .DELETE, "/api/collections/posts", "", &.{.{ .key = "idOrName", .value = "posts" }});
        dctx.authorization = auth_hdr;
        try std.testing.expectEqual(@as(u16, 403), (try delete(&dctx)).status);
    }

    // Nothing changed: same collection count, and reads (get/list) still work while frozen.
    const count_after = (try collections.list(a, env.pool.acquireWriter())).len;
    env.pool.releaseWriter();
    try std.testing.expectEqual(count_before, count_after);
    var gctx = ctxFor(env, RequestArena.from(&arena), .GET, "/api/collections/posts", "", &.{.{ .key = "idOrName", .value = "posts" }});
    gctx.authorization = auth_hdr;
    try std.testing.expectEqual(@as(u16, 200), (try get(&gctx)).status);
}

test "runtime API mirrors the comptime encryption guards (the bypass fix)" {
    var env = try TestEnv.init();
    defer env.deinit();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const auth_hdr = try a.print("Bearer {s}", .{try env.superuserToken(a)});

    // (4) No field key configured (pool.field_cipher == null): an encrypted field is
    // rejected BEFORE anything is stored — closes the startup-guard gap for the
    // runtime collections API.
    {
        const body =
            \\{"name":"vault","fields":[{"id":"","name":"secret","type":"text","encrypted":true,"options":{}}]}
        ;
        var cctx = ctxFor(env, RequestArena.from(&arena), .POST, "/api/collections", body, &.{});
        cctx.authorization = auth_hdr;
        const res = try create(&cctx);
        try std.testing.expectEqual(@as(u16, 400), res.status);
        try std.testing.expect(std.mem.indexOf(u8, res.body, "ZIGBASE_FIELD_KEY") != null);
    }

    // Configure a field key so the remaining cases reach schema validation.
    var cipher = field_policy.Cipher.fromEnv(std.testing.io, "runtime-test-field-key");
    db.poolSetFieldCipher(&env.pool, @ptrCast(&cipher));

    // (1) .encrypted on a NON-STRING type (number) is rejected — without this fix it
    // would be SILENTLY STORED AS PLAINTEXT. Verify 400 AND that nothing was created.
    {
        const body =
            \\{"name":"nums","fields":[{"id":"","name":"amount","type":"number","encrypted":true,"options":{}}]}
        ;
        var cctx = ctxFor(env, RequestArena.from(&arena), .POST, "/api/collections", body, &.{});
        cctx.authorization = auth_hdr;
        const res = try create(&cctx);
        try std.testing.expectEqual(@as(u16, 400), res.status);
        try std.testing.expect(std.mem.indexOf(u8, res.body, codes.s(.validation_encrypted_type)) != null);
        // Nothing stored: the collection does not exist.
        var gctx = ctxFor(env, RequestArena.from(&arena), .GET, "/api/collections/nums", "", &.{.{ .key = "idOrName", .value = "nums" }});
        gctx.authorization = auth_hdr;
        try std.testing.expectEqual(@as(u16, 404), (try get(&gctx)).status);
    }

    // (2) .encrypted + unique is rejected.
    {
        const body =
            \\{"name":"u","fields":[{"id":"","name":"secret","type":"text","unique":true,"encrypted":true,"options":{}}]}
        ;
        var cctx = ctxFor(env, RequestArena.from(&arena), .POST, "/api/collections", body, &.{});
        cctx.authorization = auth_hdr;
        const res = try create(&cctx);
        try std.testing.expectEqual(@as(u16, 400), res.status);
        try std.testing.expect(std.mem.indexOf(u8, res.body, codes.s(.validation_encrypted_unique)) != null);
    }

    // (3) An index over an encrypted field is rejected.
    {
        const body =
            \\{"name":"ix","fields":[{"id":"","name":"secret","type":"text","encrypted":true,"options":{}}],"indexes":[{"name":"idx_secret","fields":["secret"]}]}
        ;
        var cctx = ctxFor(env, RequestArena.from(&arena), .POST, "/api/collections", body, &.{});
        cctx.authorization = auth_hdr;
        const res = try create(&cctx);
        try std.testing.expectEqual(@as(u16, 400), res.status);
        try std.testing.expect(std.mem.indexOf(u8, res.body, codes.s(.validation_encrypted_index)) != null);
    }
}

test "create with invalid name returns 400 with field errors" {
    var env = try TestEnv.init();
    defer env.deinit();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var cctx = ctxFor(env, RequestArena.from(&arena), .POST, "/api/collections", "{\"name\":\"1bad\",\"fields\":[]}", &.{});
    cctx.authorization = try a.print("Bearer {s}", .{try env.superuserToken(a)});
    const res = try create(&cctx);
    try std.testing.expectEqual(@as(u16, 400), res.status);
    try std.testing.expect(std.mem.indexOf(u8, res.body, codes.s(.validation_invalid_name)) != null);
}

test "enabled oauth2 provider with no client secret is rejected at save" {
    var env = try TestEnv.init();
    defer env.deinit();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const token = try env.superuserToken(a);
    const body =
        \\{"name":"m3","type":"auth","fields":[],
        \\ "options":{"auth":{"oauth2":{"enabled":true,"providers":[
        \\   {"name":"google","clientId":"cid","clientSecret":"","enabled":true,"redirectUrls":["https://app/cb"]}
        \\ ]}}}}
    ;
    var c = ctxFor(env, RequestArena.from(&arena), .POST, "/api/collections", body, &.{});
    c.authorization = try a.print("Bearer {s}", .{token});
    try std.testing.expectEqual(@as(u16, 400), (try create(&c)).status);
}

test "collection management requires a superuser" {
    var env = try TestEnv.init();
    defer env.deinit();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    var anon = ctxFor(env, RequestArena.from(&arena), .GET, "/api/collections", "", &.{});
    try std.testing.expectEqual(@as(u16, 403), (try list(&anon)).status);

    const token = try env.superuserToken(a);
    var su = ctxFor(env, RequestArena.from(&arena), .GET, "/api/collections", "", &.{});
    su.authorization = try a.print("Bearer {s}", .{token});
    try std.testing.expectEqual(@as(u16, 200), (try list(&su)).status);
}

test "creating an oauth2 collection encrypts the clientSecret and redacts it in output" {
    var env = try TestEnv.init();
    defer env.deinit();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const token = try env.superuserToken(a);
    const body =
        \\{"name":"members","type":"auth","fields":[],
        \\ "options":{"auth":{"oauth2":{"enabled":true,"providers":[
        \\   {"name":"google","clientId":"cid","clientSecret":"PLAINTEXT","enabled":true,"redirectUrls":["https://app/cb"]}
        \\ ]}}}}
    ;
    var c = ctxFor(env, RequestArena.from(&arena), .POST, "/api/collections", body, &.{});
    c.authorization = try a.print("Bearer {s}", .{token});
    const res = try create(&c);
    try std.testing.expectEqual(@as(u16, 201), res.status);
    try std.testing.expect(std.mem.indexOf(u8, res.body, "PLAINTEXT") == null);
    const w = env.pool.acquireWriter();
    defer env.pool.releaseWriter();
    const col = (try collections.get(a, w, "members")).?;
    const stored = col.options.auth.oauth2.providers[0].clientSecret;
    try std.testing.expect(std.mem.startsWith(u8, stored, "v1:"));
    try std.testing.expect(std.mem.indexOf(u8, stored, "PLAINTEXT") == null);
}

test "non-https generic provider endpoint is rejected at save" {
    var env = try TestEnv.init();
    defer env.deinit();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const token = try env.superuserToken(a);
    const body =
        \\{"name":"m2","type":"auth","fields":[],
        \\ "options":{"auth":{"oauth2":{"enabled":true,"providers":[
        \\   {"name":"acme","clientId":"c","clientSecret":"s","redirectUrls":[],
        \\    "authURL":"http://a/auth","tokenURL":"http://a/tok","userinfoURL":"http://a/ui"}
        \\ ]}}}}
    ;
    var c = ctxFor(env, RequestArena.from(&arena), .POST, "/api/collections", body, &.{});
    c.authorization = try a.print("Bearer {s}", .{token});
    try std.testing.expectEqual(@as(u16, 400), (try create(&c)).status);
}

test "R1-4: collection DDL invalidates the metadata cache (negative entry cleared)" {
    const colcache = @import("../colcache.zig");
    var env = try TestEnv.init();
    defer env.deinit();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var cache = colcache.Cache.init(std.testing.allocator);
    defer cache.deinit();
    env.app.col_cache = &cache;
    defer env.app.col_cache = null;

    // Prime a NEGATIVE entry (the collection doesn't exist yet).
    {
        const w = env.pool.acquireWriter();
        defer env.pool.releaseWriter();
        var pre = try colcache.lease(&cache, w, a, "cachedcol");
        defer pre.release();
        try std.testing.expect(pre.col == null);
    }

    // Create it through the admin handler (mirrors the existing create-handler tests).
    const token = try env.superuserToken(a);
    const body =
        \\{"name":"cachedcol","fields":[{"id":"","name":"title","type":"text","options":{}}]}
    ;
    var ctx = ctxFor(env, RequestArena.from(&arena), .POST, "/api/collections", body, &.{});
    ctx.authorization = try a.print("Bearer {s}", .{token});
    const resp = try create(&ctx);
    try std.testing.expectEqual(@as(u16, 201), resp.status);

    // The stale negative entry MUST be gone: the cache now resolves the collection.
    const w2 = env.pool.acquireWriter();
    defer env.pool.releaseWriter();
    var post = try colcache.lease(&cache, w2, a, "cachedcol");
    defer post.release();
    try std.testing.expect(post.col != null);
}

/// The pool on a private PostgreSQL schema; the reader carries the search path too, because the
/// token check runs on it.
const PgEnv = struct {
    const sn = "zb_update_type";
    admin: db.Db,
    pool: db.Pool,

    fn init(self: *PgEnv) !void {
        if (comptime !@import("build_options").postgres) return error.SkipZigTest;
        const url = std.testing.environ.getPosix("ZIGBASE_PG_TEST_URL") orelse return error.SkipZigTest;
        self.admin = try db.Db.openPostgres(std.testing.allocator, std.testing.io, url);
        errdefer self.admin.close();
        try self.admin.exec("DROP SCHEMA IF EXISTS " ++ sn ++ " CASCADE;");
        try self.admin.exec("CREATE SCHEMA " ++ sn ++ ";");
        self.pool = try db.Pool.init(std.testing.allocator, std.testing.io, url);
        errdefer self.pool.deinit();
        {
            const w = self.pool.acquireWriter();
            defer self.pool.releaseWriter();
            try w.exec("SET search_path TO " ++ sn ++ ";");
            try migrations.run(w);
        }
        var r = try self.pool.acquireReader();
        defer self.pool.releaseReader(&r);
        try r.exec("SET search_path TO " ++ sn ++ ";");
    }
    fn deinit(self: *PgEnv) void {
        self.pool.deinit();
        self.admin.exec("DROP SCHEMA " ++ sn ++ " CASCADE;") catch |err|
            std.log.err("update type test cleanup failed: {s}", .{@errorName(err)});
        self.admin.close();
    }
};

fn updateKeepsType(env: *TestEnv) !void {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const auth_hdr = try a.print("Bearer {s}", .{try env.superuserToken(a)});
    const Api = struct {
        env: *TestEnv,
        arena: *std.heap.ArenaAllocator,
        auth: []const u8,
        fn call(self: @This(), comptime handler: anytype, name: []const u8, body: []const u8) !http.Response {
            const params = [_]http.Param{.{ .key = "idOrName", .value = name }};
            var ctx = ctxFor(self.env, RequestArena.from(self.arena), .PATCH, "/", body, &params);
            ctx.authorization = self.auth;
            return handler(&ctx);
        }
        fn exec(self: @This(), sql: [:0]const u8) !void {
            const w = self.env.app.pool.acquireWriter();
            defer self.env.app.pool.releaseWriter();
            try w.exec(sql);
        }
        fn expectCredentials(self: @This()) !void {
            const w = self.env.app.pool.acquireWriter();
            defer self.env.app.pool.releaseWriter();
            var st = try w.prepare("SELECT \"email\" || '/' || \"passwordHash\" || '/' || \"tokenKey\" || '/' || \"bio\" FROM people;");
            defer st.finalize();
            try std.testing.expect(try st.step());
            try std.testing.expectEqualStrings("p@x.io/hash/key/hi", st.columnText(0));
        }
    };
    const api = Api{ .env = env, .arena = &arena, .auth = auth_hdr };

    try std.testing.expectEqual(@as(u16, 201), (try api.call(create, "",
        \\{"name":"people","type":"auth","fields":[{"id":"bio_fid","name":"bio","type":"text"}],"options":{}}
    )).status);
    try api.exec("INSERT INTO people (id,created,updated,email,username,\"passwordHash\",\"tokenKey\",bio) VALUES ('p1','','','p@x.io','','hash','key','hi');");

    // A user field renamed to an engine column must survive the rejected PATCH.
    for ([_][]const u8{
        \\{"name":"people","fields":[{"id":"bio_fid","name":"email","type":"text"}],"options":{}}
        ,
        \\{"name":"people","type":"auth","fields":[{"id":"bio_fid","name":"email","type":"text"}],"options":{}}
    }) |body| {
        const res = try api.call(update, "people", body);
        try std.testing.expectEqual(@as(u16, 400), res.status);
        try std.testing.expect(std.mem.indexOf(u8, res.body, "\"email\":{\"code\":\"validation_reserved_name\"") != null);
        try api.expectCredentials();
        const stored = try api.call(get, "people", "");
        try std.testing.expect(std.mem.indexOf(u8, stored.body, "\"id\":\"bio_fid\"") != null);
    }

    // No type: still an auth collection, whether or not the body repeats the engine's fields.
    for ([_][]const u8{
        \\{"name":"people","fields":[{"id":"bio_fid","name":"bio","type":"text"},{"id":"one_fid","name":"one","type":"text"}],"options":{}}
        ,
        \\{"name":"people","type":null,"fields":[{"id":"_email","name":"email","type":"email"},{"id":"bio_fid","name":"bio","type":"text"},{"id":"one_fid","name":"one","type":"text"}],"options":{}}
    }) |body| {
        const res = try api.call(update, "people", body);
        try std.testing.expectEqual(@as(u16, 200), res.status);
        try std.testing.expect(std.mem.indexOf(u8, res.body, "\"type\":\"auth\"") != null);
        try api.expectCredentials();
    }
    // Another type is refused, and nothing of the request is applied.
    for ([_][]const u8{ "base", "view", "nonsense" }) |t| {
        const res = try api.call(update, "people", try a.print("{{\"name\":\"people\",\"type\":\"{s}\",\"fields\":[{{\"id\":\"two_fid\",\"name\":\"two\",\"type\":\"text\"}}],\"options\":{{}}}}", .{t}));
        try std.testing.expectEqual(@as(u16, 400), res.status);
        try std.testing.expect(std.mem.indexOf(u8, res.body, "\"type\":{\"code\":\"validation_value\"") != null);
        try api.expectCredentials();
    }
    try std.testing.expect(std.mem.indexOf(u8, (try api.call(get, "people", "")).body, "\"two\"") == null);
    try std.testing.expectEqual(@as(u16, 200), (try api.call(update, "_superusers",
        \\{"name":"_superusers","options":{"auth":{"minPasswordLength":9}}}
    )).status);

    // A tenant-owned base collection keeps its unique values per tenant.
    const slugs = "\"fields\":[{\"id\":\"acct_fid\",\"name\":\"account\",\"type\":\"text\"},{\"id\":\"slug_fid\",\"name\":\"slug\",\"type\":\"text\",\"unique\":true}],\"options\":{\"tenant\":{\"field\":\"account\"}}}";
    try std.testing.expectEqual(@as(u16, 201), (try api.call(create, "", "{\"name\":\"slugs\"," ++ slugs)).status);
    try api.exec("INSERT INTO slugs (id,created,updated,account,slug) VALUES ('a','','','acct-a','x');");
    try std.testing.expectEqual(@as(u16, 400), (try api.call(update, "slugs", "{\"name\":\"slugs\",\"type\":\"auth\"," ++ slugs)).status);
    try api.exec("INSERT INTO slugs (id,created,updated,account,slug) VALUES ('b','','','acct-b','x');");
    try std.testing.expectError(error.ExecFailed, api.exec("INSERT INTO slugs (id,created,updated,account,slug) VALUES ('a2','','','acct-a','x');"));
}

test "an update keeps the collection's type and its engine-owned columns (sqlite)" {
    var env = try TestEnv.init();
    defer env.deinit();
    try updateKeepsType(env);
}

test "an update keeps the collection's type and its engine-owned columns (postgres)" {
    if (!@import("build_options").postgres) return error.SkipZigTest;
    var pg: PgEnv = undefined;
    try pg.init();
    defer pg.deinit();
    // Only `app` is used: it points at the PostgreSQL pool.
    var env = TestEnv{ .tmp = undefined, .pool = undefined, .app = .{ .allocator = std.testing.allocator, .io = std.testing.io, .pool = &pg.pool } };
    try updateKeepsType(&env);
}
