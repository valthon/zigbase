//! SQLite database backend (issue #159, PR-1b). This is the verbatim, historical `src/db.zig`
//! body — the vendored-SQLite-backed `Db`/`Stmt`/`Pool` — relocated under `src/backend/sqlite/`
//! so `src/db.zig` can become the runtime-selectable tagged-union seam over this and the
//! Postgres backend. With `-Dpostgres=false` the seam aliases `db.Db = sqlite.Db` (etc.)
//! directly, so this code is reached exactly as before and the shipped binary is byte-identical.

const std = @import("std");
const c = @import("../../c.zig").c;
const clock_sql = @import("../../clock_sql.zig");
const clock_vfs = @import("../../clock_vfs.zig");
const build_options = @import("build_options");
const workbench = @import("../../query_workbench.zig");

/// sqlite-vec's static entry point (#157). Declared unconditionally but only REFERENCED inside the
/// `build_options.vector` comptime branch in `Db.openConnection`, so the default build neither links
/// the symbol nor compiles the amalgamation. With `-DSQLITE_CORE` the init fn calls SQLite directly
/// (no api routines pointer needed), so pApi is null. pzErrMsg must be a real out-pointer: on a
/// failed function/module registration sqlite-vec writes `*pzErrMsg = sqlite3_mprintf(...)` without
/// a null check, and the caller owns that string (sqlite3_free).
extern fn sqlite3_vec_init(db: ?*c.sqlite3, pzErrMsg: ?*?[*:0]u8, pApi: ?*const anyopaque) callconv(.c) c_int;

/// Returns the linked SQLite library version string, e.g. "3.53.2".
pub fn libVersion() []const u8 {
    return std.mem.span(c.sqlite3_libversion());
}

test "sqlite library links and reports a 3.x version" {
    const v = libVersion();
    try std.testing.expect(std.mem.startsWith(u8, v, "3."));
}

test "read-only open inspects an existing database and cannot create or write" {
    const a = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", a);
    defer a.free(root);
    const path = try a.printSentinel("{s}/data.db", .{root}, 0);
    defer a.free(path);
    var writer = try Db.open(path);
    try writer.exec("CREATE TABLE sample (value TEXT); INSERT INTO sample VALUES ('ok');");
    writer.close();

    var reader = try Db.openReadOnly(path);
    defer reader.close();
    var stmt = try reader.prepare("SELECT value FROM sample;");
    defer stmt.finalize();
    try std.testing.expect(try stmt.step());
    try std.testing.expectEqualStrings("ok", stmt.columnText(0));
    try std.testing.expectError(error.ExecFailed, reader.exec("INSERT INTO sample VALUES ('no');"));

    const missing = try a.printSentinel("{s}/missing.db", .{root}, 0);
    defer a.free(missing);
    try std.testing.expectError(error.OpenFailed, Db.openReadOnly(missing));
    try std.testing.expectError(error.FileNotFound, std.Io.Dir.cwd().statFile(io, missing, .{}));
}

pub const DbError = error{ OpenFailed, ExecFailed, PrepareFailed, BindFailed, StepFailed, Constraint, WalNotEnabled, WriterUnavailable };

test "SQLite health errors are explicit and independent of upload durability" {
    const expected = error{ OpenFailed, ExecFailed, PrepareFailed, BindFailed, StepFailed, Constraint, WalNotEnabled, WriterUnavailable };
    comptime if (DbError != expected)
        @compileError("SQLite error surface must stay explicit");
}

pub const Db = struct {
    handle: *c.sqlite3,
    /// Failed rollback: preserve this connection for shutdown, but refuse further SQL.
    quarantined: bool = false,
    /// Type-erased pointer to the resolved `field_policy.Cipher` (or null when no
    /// ZIGBASE_FIELD_KEY is configured). Stamped onto pooled connections at acquire
    /// time and copied into every Stmt by `prepare`, so the records value layer can
    /// transparently encrypt/decrypt without threading a cipher through every call.
    /// Opaque to keep db.zig free of an application import cycle; values.zig casts it.
    field_cipher: ?*const anyopaque = null,

    pub fn openMemory() DbError!Db {
        return open(":memory:");
    }

    pub fn open(path: [:0]const u8) DbError!Db {
        return openConnection(path, c.SQLITE_OPEN_READWRITE | c.SQLITE_OPEN_CREATE | c.SQLITE_OPEN_FULLMUTEX);
    }

    /// Open an existing database without write/create capability. Inspection commands use
    /// this constructor so reading schema metadata cannot create a missing database, change
    /// journal mode, or write application rows.
    pub fn openReadOnly(path: [:0]const u8) DbError!Db {
        return openConnection(path, c.SQLITE_OPEN_READONLY | c.SQLITE_OPEN_FULLMUTEX);
    }

    /// The ONE place a query-serving connection is opened: `open` (writer, openMemory),
    /// `openReadOnly` (inspection commands) and `Pool.openReader` (every pooled/overflow
    /// reader) all go through here, so the per-connection SQL functions cannot drift
    /// between them again (#488: the reader path skipped sqlite-vec, so every `?vector=`
    /// list answered 500 "no such function: vec_distance_cosine").
    fn openConnection(path: [:0]const u8, flags: c_int) DbError!Db {
        var handle: ?*c.sqlite3 = null;
        // Dev-only: open against the freezing VFS so CURRENT_TIMESTAMP / column DEFAULTs honor
        // ZIGBASE_FAKE_NOW (#97). comptime-null on a prod build -> the OS default VFS, unchanged.
        if (c.sqlite3_open_v2(path.ptr, &handle, flags, clock_vfs.vfsName()) != c.SQLITE_OK) {
            if (handle) |h| _ = c.sqlite3_close(h);
            return DbError.OpenFailed;
        }
        var conn = Db{ .handle = handle.? };
        errdefer conn.close();
        // Dev-only: shadow SQLite's date/time builtins so a consumer's raw `datetime('now')`
        // honors the frozen test clock (#84). comptime no-op on a prod build.
        clock_sql.register(conn.handle);
        // Opt-in vector search (#157): register sqlite-vec so vec_distance_* is available on
        // this connection. comptime-folded away in the default build. A failed registration
        // fails the open rather than handing out a connection whose vector queries all fail.
        if (build_options.vector) {
            var err_msg: ?[*:0]u8 = null;
            const rc = sqlite3_vec_init(conn.handle, &err_msg, null);
            if (err_msg) |m| {
                std.log.err("sqlite-vec registration failed: {s}", .{std.mem.span(m)});
                c.sqlite3_free(m);
            }
            if (rc != c.SQLITE_OK) return DbError.OpenFailed;
        }
        return conn;
    }

    pub fn close(self: *Db) void {
        _ = c.sqlite3_close(self.handle);
    }

    pub fn errMsg(self: *Db) []const u8 {
        return std.mem.span(c.sqlite3_errmsg(self.handle));
    }

    /// Inspect a failed statement before issuing any more SQLite calls on this handle.
    pub fn uniqueConstraintError(self: *Db) ?[]const u8 {
        if (c.sqlite3_extended_errcode(self.handle) != c.SQLITE_CONSTRAINT_UNIQUE) return null;
        return self.errMsg();
    }

    /// Execute one or more SQL statements with no bound parameters.
    pub fn exec(self: *Db, sql: [:0]const u8) DbError!void {
        if (self.quarantined) return error.WriterUnavailable;
        if (c.sqlite3_exec(self.handle, sql.ptr, null, null, null) != c.SQLITE_OK) {
            return DbError.ExecFailed;
        }
    }

    pub fn prepare(self: *Db, sql: [:0]const u8) DbError!Stmt {
        if (self.quarantined) return error.WriterUnavailable;
        var lifetime = if (comptime build_options.query_workbench) workbench.Lifetime.begin() else {};
        var handle: ?*c.sqlite3_stmt = null;
        if (c.sqlite3_prepare_v2(self.handle, sql.ptr, -1, &handle, null) != c.SQLITE_OK or handle == null)
            return DbError.PrepareFailed;
        if (comptime build_options.query_workbench) {
            lifetime.afterCall(lifetime.started);
            // SQLite compiles only the first statement: never fingerprint an
            // unexecuted caller-supplied tail differently from the step metrics.
            if (lifetime.scope_id != 0) lifetime.prepared(sqlForMeasurement(handle.?));
        }
        return .{ .handle = handle.?, .field_cipher = self.field_cipher, .lifetime = lifetime };
    }

    pub fn begin(self: *Db) DbError!void {
        try self.exec("BEGIN;");
    }
    pub fn commit(self: *Db) DbError!void {
        try self.exec("COMMIT;");
    }
    pub fn rollback(self: *Db) DbError!void {
        try self.exec("ROLLBACK;");
    }
    pub fn beginImmediate(self: *Db) DbError!void {
        return self.exec("BEGIN IMMEDIATE;");
    }

    /// True while a transaction is open on THIS connection. Asked by the callers that must
    /// join an outer transaction with a `SAVEPOINT` rather than a nested `BEGIN` (which
    /// SQLite refuses), and by `collections.update`, whose `PRAGMA foreign_keys` is a silent
    /// no-op inside a transaction. Read from `sqlite3_get_autocommit` rather than from a
    /// counter we maintain, so an error that auto-rolled the transaction back cannot leave
    /// our idea of the state disagreeing with SQLite's.
    pub fn inTransaction(self: *Db) bool {
        return c.sqlite3_get_autocommit(self.handle) == 0;
    }

    pub fn isHealthy(self: *const Db) bool {
        return !self.quarantined;
    }

    /// One recovery attempt. Never reopen: that could lose an in-memory database
    /// or connection-local settings. Failure requires operator pool replacement.
    pub fn recoverTransaction(self: *Db) DbError!void {
        if (self.quarantined) return error.WriterUnavailable;
        if (self.inTransaction()) self.rollback() catch {
            self.quarantined = true;
            return error.WriterUnavailable;
        };
        if (self.inTransaction()) {
            self.quarantined = true;
            return error.WriterUnavailable;
        }
    }

    /// Number of rows changed/inserted/deleted by the most recent DML statement on this
    /// connection. Wraps `sqlite3_changes64`. Safe to call immediately after a Stmt.step()
    /// that ran a DML statement (UPDATE/INSERT/DELETE) on this connection.
    pub fn changesCount(self: *Db) i64 {
        return c.sqlite3_changes64(self.handle);
    }
};

/// SQLITE_TRANSIENT tells SQLite to copy bound text/blobs immediately. It is the value
/// `(void(*)(void*))-1`. A function-pointer-typed -1 fails Zig's comptime alignment check
/// on targets with aligned code pointers (e.g. aarch64, where fn pointers are 4-byte
/// aligned), so we type it — and bind the destructor argument (below) — as an opaque
/// pointer. The C ABI is identical (a pointer is a pointer), with no fn-ptr alignment
/// constraint, which lets the binary cross-compile to aarch64.
const SQLITE_TRANSIENT: ?*const anyopaque = @ptrFromInt(@as(usize, @bitCast(@as(isize, -1))));

/// `sqlite3_bind_text` re-declared with an opaque-pointer destructor (vs translate-c's
/// function-pointer type) so `SQLITE_TRANSIENT` passes without a fn-ptr alignment cast.
/// Links to the same C symbol; ABI-identical.
extern fn sqlite3_bind_text(stmt: ?*c.sqlite3_stmt, idx: c_int, text: [*c]const u8, n: c_int, destructor: ?*const anyopaque) callconv(.c) c_int;

fn sqlForMeasurement(handle: *c.sqlite3_stmt) []const u8 {
    const ptr = c.sqlite3_sql(handle);
    if (ptr == null) return "";
    var len: usize = 0;
    while (len <= 16384 and ptr[len] != 0) len += 1;
    return ptr[0..len];
}

pub const Stmt = struct {
    handle: *c.sqlite3_stmt,
    measurement: if (build_options.query_workbench) workbench.Measurement else void = if (build_options.query_workbench) .{} else {},
    lifetime: if (build_options.query_workbench) workbench.Lifetime else void = if (build_options.query_workbench) .{} else {},
    /// Copied from the originating `Db` (see Db.field_cipher). The records value
    /// layer reads this to decide whether to encrypt/decrypt a field value.
    field_cipher: ?*const anyopaque = null,

    pub fn bindText(self: *Stmt, idx: c_int, val: []const u8) DbError!void {
        if (sqlite3_bind_text(self.handle, idx, val.ptr, @intCast(val.len), SQLITE_TRANSIENT) != c.SQLITE_OK)
            return DbError.BindFailed;
    }

    pub fn bindInt(self: *Stmt, idx: c_int, val: i64) DbError!void {
        if (c.sqlite3_bind_int64(self.handle, idx, val) != c.SQLITE_OK)
            return DbError.BindFailed;
    }

    pub fn bindDouble(self: *Stmt, idx: c_int, val: f64) DbError!void {
        if (c.sqlite3_bind_double(self.handle, idx, val) != c.SQLITE_OK)
            return DbError.BindFailed;
    }

    pub fn bindNull(self: *Stmt, idx: c_int) DbError!void {
        if (c.sqlite3_bind_null(self.handle, idx) != c.SQLITE_OK)
            return DbError.BindFailed;
    }

    /// Advances to the next row. Returns true if a row is available, false when done.
    pub fn step(self: *Stmt) DbError!bool {
        const measured_start = if (comptime build_options.query_workbench) blk: {
            const key = if (self.measurement.needsKey())
                // A prepared statement's SQL is immutable; reuse its fingerprint
                // across execution/reset cycles while lifetime attribution exists.
                if (self.lifetime.scope_id != 0) self.lifetime.key else workbench.fingerprint(sqlForMeasurement(self.handle))
            else
                null;
            break :blk self.measurement.beforeKeyed(key);
        } else {};
        const result = c.sqlite3_step(self.handle);
        if (comptime build_options.query_workbench) {
            const end = self.measurement.after(measured_start, result == c.SQLITE_ROW, result != c.SQLITE_ROW and result != c.SQLITE_DONE);
            // Reuse the step timer: lifecycle accounting adds no per-row clock reads.
            self.lifetime.observeCall(measured_start, end);
        }
        return switch (result) {
            c.SQLITE_ROW => true,
            c.SQLITE_DONE => false,
            // A constraint violation (UNIQUE / PRIMARY KEY / NOT NULL / CHECK / FK) is a
            // caller-recoverable class the HTTP layer maps to 409 — it must not collapse into
            // the catch-all StepFailed (which becomes a 500). sqlite3_step returns the primary
            // result code SQLITE_CONSTRAINT (19) for every constraint kind; the extended codes
            // are `19 | (subcode << 8)`, so masking to the low byte catches both forms whether
            // or not extended result codes are enabled. BUSY/FULL/CORRUPT/IOERR stay StepFailed.
            else => |rc| if (rc & 0xff == c.SQLITE_CONSTRAINT) DbError.Constraint else DbError.StepFailed,
        };
    }

    pub fn columnText(self: *Stmt, idx: c_int) []const u8 {
        const ptr = c.sqlite3_column_text(self.handle, idx);
        if (ptr == null) return "";
        const len: usize = @intCast(c.sqlite3_column_bytes(self.handle, idx));
        return ptr[0..len];
    }

    /// Number of result columns in the prepared statement. Valid any time after
    /// `prepare` (does not require a `step`); used by name-mapped decoders (`data.queryAs`).
    pub fn columnCount(self: *Stmt) c_int {
        return c.sqlite3_column_count(self.handle);
    }

    /// The result column's name (respecting any `AS` alias) at 0-based `idx`, or "" if out
    /// of range. Valid any time after `prepare`. The returned slice borrows SQLite-owned
    /// memory that stays valid until the statement is finalized (or re-prepared).
    pub fn columnName(self: *Stmt, idx: c_int) []const u8 {
        const ptr = c.sqlite3_column_name(self.handle, idx);
        if (ptr == null) return "";
        return std.mem.span(ptr);
    }

    pub fn columnInt(self: *Stmt, idx: c_int) i64 {
        return c.sqlite3_column_int64(self.handle, idx);
    }

    pub fn columnDouble(self: *Stmt, idx: c_int) f64 {
        return c.sqlite3_column_double(self.handle, idx);
    }

    pub const ColumnType = enum { Null, Integer, Float, Text, Blob };

    pub fn columnType(self: *Stmt, idx: c_int) ColumnType {
        return switch (c.sqlite3_column_type(self.handle, idx)) {
            c.SQLITE_INTEGER => .Integer,
            c.SQLITE_FLOAT => .Float,
            c.SQLITE_TEXT => .Text,
            c.SQLITE_BLOB => .Blob,
            else => .Null,
        };
    }

    pub fn isNull(self: *Stmt, idx: c_int) bool {
        return c.sqlite3_column_type(self.handle, idx) == c.SQLITE_NULL;
    }

    pub fn reset(self: *Stmt) void {
        if (comptime build_options.query_workbench) self.measurement.finish();
        const start = if (comptime build_options.query_workbench) self.lifetime.now() else {};
        _ = c.sqlite3_reset(self.handle);
        if (comptime build_options.query_workbench) self.lifetime.afterCall(start);
    }

    /// Clear parameter values separately from reset, which preserves bindings.
    pub fn clearBindings(self: *Stmt) DbError!void {
        if (c.sqlite3_clear_bindings(self.handle) != c.SQLITE_OK) return DbError.BindFailed;
    }

    pub fn finalize(self: *Stmt) void {
        if (comptime build_options.query_workbench) self.measurement.finish();
        const start = if (comptime build_options.query_workbench) self.lifetime.now() else {};
        _ = c.sqlite3_finalize(self.handle);
        if (comptime build_options.query_workbench) self.lifetime.finish(start);
    }
};

test "disabled workbench adds no statement storage" {
    if (comptime !build_options.query_workbench)
        try std.testing.expectEqual(@sizeOf(*c.sqlite3_stmt) + @sizeOf(?*const anyopaque), @sizeOf(Stmt));
}

test "workbench lifecycle finalizes once across reset reuse and unstepped statements" {
    if (comptime !build_options.query_workbench) return error.SkipZigTest;
    const store = try workbench.Store.create(std.testing.allocator, std.testing.io, .{});
    defer store.destroy();
    var database = try Db.openMemory();
    defer database.close();
    var scope = workbench.Scope.init(store, "GET", "/reuse");
    scope.enter();
    defer scope.leave();
    {
        var stmt = try database.prepare("SELECT 1; SELECT 'unexecuted tail';");
        defer stmt.finalize();
        try std.testing.expect(try stmt.step());
        stmt.reset();
        try std.testing.expect(try stmt.step());
        try std.testing.expect(!try stmt.step());
        try std.testing.expectEqual(@as(u64, 2), store.entries[0].executions);
        try std.testing.expectEqual(@as(u64, 0), store.entries[0].statements);
    }
    try std.testing.expectEqual(@as(u64, 1), store.entries[0].statements);
    try std.testing.expectEqual(@as(u64, 1), store.entries[0].repeated);
    try std.testing.expectEqual(store.entries[0].lifetime_ns, store.entries[0].calls_ns + store.entries[0].held_ns);
    {
        var stmt = try database.prepare("SELECT 1, 2;");
        defer stmt.finalize();
    }
    try std.testing.expectEqual(@as(usize, 2), store.count);
    try std.testing.expectEqual(@as(u64, 0), store.entries[1].executions);
    try std.testing.expectEqual(@as(u64, 1), store.entries[1].statements);
    try std.testing.expectError(error.PrepareFailed, database.prepare("NOT SQL"));
    try std.testing.expectEqual(@as(usize, 2), store.count);
    try std.testing.expectEqual(@as(u64, 0), store.dropped_statements);
}

test "workbench prepared outside scope still measures reset executions" {
    if (comptime !build_options.query_workbench) return error.SkipZigTest;
    const store = try workbench.Store.create(std.testing.allocator, std.testing.io, .{});
    defer store.destroy();
    var database = try Db.openMemory();
    defer database.close();
    var stmt = try database.prepare("SELECT 1");
    var scope = workbench.Scope.init(store, "GET", "/outside");
    scope.enter();
    defer scope.leave();
    defer stmt.finalize();
    for (0..2) |_| {
        try std.testing.expect(try stmt.step());
        try std.testing.expect(!try stmt.step());
        stmt.reset();
    }
    try std.testing.expectEqual(@as(usize, 1), store.count);
    try std.testing.expectEqual(@as(u64, 2), store.entries[0].executions);
    try std.testing.expectEqual(@as(u64, 0), store.entries[0].statements);
    try std.testing.expectEqual(@as(u64, 0), store.dropped);
    try std.testing.expectEqual(@as(u64, 0), stmt.lifetime.scope_id);
}

test "workbench reuses rejected prepare fingerprint across resets" {
    if (comptime !build_options.query_workbench) return error.SkipZigTest;
    const store = try workbench.Store.create(std.testing.allocator, std.testing.io, .{});
    defer store.destroy();
    var database = try Db.openMemory();
    defer database.close();
    var scope = workbench.Scope.init(store, "GET", "/oversize");
    scope.enter();
    defer scope.leave();
    const sql = "SELECT 1 /*" ++ ((&@as([16384]u8, @splat('x')))) ++ "*/";
    {
        var stmt = try database.prepare(sql);
        defer stmt.finalize();
        try std.testing.expectEqual(null, stmt.lifetime.key);
        for (0..2) |_| {
            try std.testing.expect(try stmt.step());
            try std.testing.expect(!try stmt.step());
            stmt.reset();
        }
    }
    try std.testing.expectEqual(@as(usize, 0), store.count);
    try std.testing.expectEqual(@as(u64, 2), store.dropped);
    try std.testing.expectEqual(@as(u64, 1), store.dropped_statements);
}

test "open in-memory db, create a table, exec succeeds" {
    var db = try Db.openMemory();
    defer db.close();
    try db.exec("CREATE TABLE t (id INTEGER PRIMARY KEY, name TEXT);");
}

test "exec returns ExecFailed on invalid SQL" {
    var db = try Db.openMemory();
    defer db.close();
    try std.testing.expectError(DbError.ExecFailed, db.exec("NOT VALID SQL;"));
}

test "step maps a UNIQUE violation to Constraint (not StepFailed)" {
    var db = try Db.openMemory();
    defer db.close();
    try db.exec("CREATE TABLE t (id INTEGER PRIMARY KEY, email TEXT UNIQUE);");
    {
        var ins = try db.prepare("INSERT INTO t (id, email) VALUES (?1, ?2);");
        defer ins.finalize();
        try ins.bindInt(1, 1);
        try ins.bindText(2, "a@x.io");
        try std.testing.expect(!try ins.step());
    }
    // A second row with the same email trips the UNIQUE index at step() → error.Constraint,
    // the distinct class the API layer maps to 409 (not the catch-all StepFailed → 500).
    var dup = try db.prepare("INSERT INTO t (id, email) VALUES (?1, ?2);");
    defer dup.finalize();
    try dup.bindInt(1, 2);
    try dup.bindText(2, "a@x.io");
    try std.testing.expectError(DbError.Constraint, dup.step());
}

test "step maps a NOT NULL / CHECK violation to Constraint" {
    var db = try Db.openMemory();
    defer db.close();
    try db.exec("CREATE TABLE t (id INTEGER PRIMARY KEY, n INTEGER NOT NULL CHECK (n > 0));");
    // NOT NULL violation.
    {
        var ins = try db.prepare("INSERT INTO t (id, n) VALUES (?1, ?2);");
        defer ins.finalize();
        try ins.bindInt(1, 1);
        try ins.bindNull(2);
        try std.testing.expectError(DbError.Constraint, ins.step());
    }
    // CHECK violation.
    var chk = try db.prepare("INSERT INTO t (id, n) VALUES (?1, ?2);");
    defer chk.finalize();
    try chk.bindInt(1, 2);
    try chk.bindInt(2, 0);
    try std.testing.expectError(DbError.Constraint, chk.step());
}

test "prepared insert with bound params, then read back" {
    var db = try Db.openMemory();
    defer db.close();
    try db.exec("CREATE TABLE t (id INTEGER PRIMARY KEY, name TEXT);");

    {
        var ins = try db.prepare("INSERT INTO t (id, name) VALUES (?1, ?2);");
        defer ins.finalize();
        try ins.bindInt(1, 42);
        try ins.bindText(2, "ada");
        try std.testing.expect((try ins.step()) == false); // INSERT yields no row
    }

    var sel = try db.prepare("SELECT id, name FROM t WHERE id = ?1;");
    defer sel.finalize();
    try sel.bindInt(1, 42);
    try std.testing.expect((try sel.step()) == true);
    try std.testing.expectEqual(@as(i64, 42), sel.columnInt(0));
    try std.testing.expectEqualStrings("ada", sel.columnText(1));
    try std.testing.expect((try sel.step()) == false);
}

test "rollback discards uncommitted writes" {
    var db = try Db.openMemory();
    defer db.close();
    try db.exec("CREATE TABLE t (id INTEGER PRIMARY KEY);");

    try db.begin();
    try db.exec("INSERT INTO t (id) VALUES (1);");
    try db.rollback();

    var sel = try db.prepare("SELECT COUNT(*) FROM t;");
    defer sel.finalize();
    try std.testing.expect((try sel.step()) == true);
    try std.testing.expectEqual(@as(i64, 0), sel.columnInt(0));
}

test "commit persists writes" {
    var db = try Db.openMemory();
    defer db.close();
    try db.exec("CREATE TABLE t (id INTEGER PRIMARY KEY);");

    try db.begin();
    try db.exec("INSERT INTO t (id) VALUES (1);");
    try db.commit();

    var sel = try db.prepare("SELECT COUNT(*) FROM t;");
    defer sel.finalize();
    try std.testing.expect((try sel.step()) == true);
    try std.testing.expectEqual(@as(i64, 1), sel.columnInt(0));
}

test "beginImmediate starts a write transaction that can be committed" {
    var conn = try Db.openMemory();
    defer conn.close();
    try conn.exec("CREATE TABLE t(x INTEGER);");
    try conn.beginImmediate();
    try conn.exec("INSERT INTO t(x) VALUES (1);");
    try conn.commit();
    // A second begin/commit proves the first fully closed.
    try conn.beginImmediate();
    try conn.commit();
}

/// Number of read-only connections kept warm for reuse. SQLite connection open
/// (`sqlite3_open_v2` + busy_timeout PRAGMA) costs ~47us; a reused connection
/// serves a query in ~1.3us, so caching connections avoids the per-request open.
/// Sized to comfortably cover the zap worker threads (4) plus the scheduler/job
/// threads with headroom; concurrency beyond this falls back to a fresh open.
/// This is the COMPILE-TIME upper bound on warm readers (the backing array size).
/// The actual warm-pool cap is a runtime `reader_cap` field (<= this), set from the
/// comptime `.pools.readers` lever via `Pool.init`, defaulting to this value so the
/// historical behavior (16 warm readers) is preserved.
const resources = @import("../../resource_profile.zig");
const reader_pool_size = resources.reader_pool_size;

/// Per-connection SQLite page-cache size, in KiB, applied via `PRAGMA cache_size=-N`
/// to the writer AND every reader (warm or fallback). SQLite's built-in default is
/// 2000 KiB (~2 MiB) PER connection, so with the writer + up to `reader_cap` (16) warm
/// readers the combined soft cache target is ~34 MiB. 1024 KiB halves it to ~17 MiB
/// while keeping a healthy cache for the small-row record workloads ZigBase serves
/// (rows are looked up by indexed id; hot pages stay resident). Tunable per-deploy via
/// the `.pools.cache_kib` comptime lever -> `Pool.initOpts.cache_kib`. A larger value
/// trades RAM for fewer page faults on big working sets; a smaller one shrinks a
/// memory-constrained deploy. Overflow readers add their own caches; this is not
/// a total memory bound. The negative form expresses a soft target in KiB rather
/// than a positive page count.
pub const default_cache_kib: u32 = 1024;

pub const PoolOptions = struct {
    /// Warm-reader-pool cap (<= reader_pool_size); see `initCapped`.
    reader_cap: usize = reader_pool_size,
    /// Per-connection page-cache budget in KiB; see `default_cache_kib`.
    cache_kib: u32 = default_cache_kib,
};

pub const Pool = struct {
    allocator: std.mem.Allocator,
    path: [:0]const u8, // owned copy
    writer: Db,
    io: std.Io,
    // Blocking writer lock. The single writer connection serializes all writes; a
    // contended waiter sleeps on a futex (std.Io.Mutex) instead of busy-spinning,
    // which keeps throughput from collapsing and the tail latency bounded under high
    // write concurrency. On Linux std.Io.Threaded backs futexWait/Wake with the raw
    // OS futex syscall, so this is correct from any OS thread (zap workers, scheduler
    // threads) regardless of the event loop.
    writer_mutex: std.Io.Mutex = .init,

    // Warm pool of read-only connections. `readers[0..reader_count]` are the live
    // checked-in connections available for reuse, guarded by `reader_mutex`.
    reader_mutex: std.atomic.Mutex = .unlocked,
    readers: [reader_pool_size]Db = undefined,
    reader_count: usize = 0,
    // Runtime cap on warm pooled readers (<= reader_pool_size). Comptime lever
    // `.pools.readers` sets this; defaults to reader_pool_size (16) for legacy behavior.
    reader_cap: usize = reader_pool_size,
    // Per-connection SQLite page-cache budget (KiB), applied to the writer and every
    // reader. Comptime lever `.pools.cache_kib`; defaults to default_cache_kib.
    cache_kib: u32 = default_cache_kib,
    // Type-erased pointer to the resolved field-encryption cipher (or null). Set once
    // at startup (serveImpl) and stamped onto every acquired connection so the records
    // value layer can transparently encrypt/decrypt encrypted fields. See db.Db.field_cipher.
    field_cipher: ?*const anyopaque = null,
    /// Observability/test counter: total successful writer acquisitions. Lets tests pin
    /// zero-writer fast paths (e.g. the hook-free epoch login) without deadlock-style probes.
    writer_acquires: usize = 0,

    /// Open a pool with the default warm-reader cap (16) and page-cache budget. Thin
    /// wrapper over `initOpts` kept for the many call sites (tests/CLI) that don't tune.
    pub fn init(allocator: std.mem.Allocator, io: std.Io, path: [:0]const u8) (DbError || std.mem.Allocator.Error)!Pool {
        return initOpts(allocator, io, path, .{});
    }

    /// Open a pool, capping the warm reader pool at `reader_cap` (clamped to the
    /// compile-time backing-array size). Excess concurrent readers still fall back
    /// to a fresh open and are closed on release, so a small cap shrinks the warm
    /// footprint without changing read-only/thread-safe/WAL semantics. Uses the
    /// default page-cache budget; `initOpts` to tune both.
    pub fn initCapped(allocator: std.mem.Allocator, io: std.Io, path: [:0]const u8, reader_cap: usize) (DbError || std.mem.Allocator.Error)!Pool {
        return initOpts(allocator, io, path, .{ .reader_cap = reader_cap });
    }

    /// Open a pool with explicit `PoolOptions` (warm-reader cap + per-connection page-cache
    /// budget). The cache budget is applied as `PRAGMA cache_size=-cache_kib` on the writer
    /// here and on every reader in `openReader`, so it bounds the page cache across all
    /// connections; it changes only memory/perf trade-off, not read/write/WAL semantics.
    pub fn initOpts(allocator: std.mem.Allocator, io: std.Io, path: [:0]const u8, options: PoolOptions) (DbError || std.mem.Allocator.Error)!Pool {
        const reader_cap = options.reader_cap;
        const owned = try allocator.dupeSentinel(u8, path, 0);
        errdefer allocator.free(owned);
        var writer = try Db.open(owned);
        errdefer writer.close();
        // Negotiating WAL needs an exclusive lock on a legacy DELETE-journal
        // database. Install the bounded wait before that first locking query,
        // not afterwards, so a short-lived reader cannot randomly fail boot.
        try writer.exec("PRAGMA busy_timeout=5000;");
        // WAL + sane durability defaults. sqlite3_exec reports OK even when WAL
        // was not actually applied, so read back the journal_mode and verify.
        {
            var stmt = try writer.prepare("PRAGMA journal_mode=WAL;");
            defer stmt.finalize();
            if ((try stmt.step()) == false) return DbError.WalNotEnabled;
            const mode = stmt.columnText(0);
            if (!std.ascii.eqlIgnoreCase(mode, "wal")) return DbError.WalNotEnabled;
        }
        try writer.exec("PRAGMA synchronous=NORMAL;");
        try writer.exec("PRAGMA foreign_keys=ON;");
        // Checkpoint less often than the 1000-page default. Each checkpoint briefly
        // blocks the (single) writer; doubling the threshold cut checkpoint-induced
        // stalls and raised sustained single-writer INSERT throughput by ~50% in
        // measurement, while keeping the WAL bounded (~2000 pages ≈ 8 MiB peak).
        // synchronous=NORMAL still governs fsync, so durability is unchanged.
        try writer.exec("PRAGMA wal_autocheckpoint=2000;");
        // Bound the writer's page cache to cache_kib (negative = KiB budget). PRAGMA
        // values can't be bound, so format the (trusted, in-range) integer into the SQL.
        try setCacheSize(&writer, options.cache_kib);
        return .{
            .allocator = allocator,
            .path = owned,
            .writer = writer,
            .io = io,
            .reader_cap = resources.retainedReaderCap(reader_cap),
            .cache_kib = options.cache_kib,
        };
    }

    /// Apply `PRAGMA cache_size=-kib` to `db` (negative requests a KiB soft target rather
    /// than a page count). cache_kib is clamped to i32 range; 0 leaves SQLite's default.
    fn setCacheSize(db: *Db, cache_kib: u32) DbError!void {
        const kib: i64 = resources.cacheTargetKib(cache_kib) orelse return;
        var buf: [64]u8 = undefined;
        const sql = std.mem.printSentinel(&buf, "PRAGMA cache_size=-{d};", .{kib}, 0) catch return DbError.ExecFailed;
        try db.exec(sql);
    }

    pub fn deinit(self: *Pool) void {
        // Close any warm readers still parked in the pool. deinit runs at
        // shutdown with no other threads touching the pool, but take the lock
        // anyway to keep the access discipline uniform.
        while (!self.reader_mutex.tryLock()) std.atomic.spinLoopHint();
        var i: usize = 0;
        while (i < self.reader_count) : (i += 1) self.readers[i].close();
        self.reader_count = 0;
        self.reader_mutex.unlock();
        self.writer.close();
        self.allocator.free(self.path);
    }

    /// Blocks on the writer mutex (futex-backed; waiters sleep, not spin) and returns
    /// the writer connection. Caller MUST call releaseWriter() when done.
    pub fn acquireWriter(self: *Pool) *Db {
        const measurement = if (comptime build_options.query_workbench) workbench.PoolMeasurement.begin() else {};
        self.writer_mutex.lockUncancelable(self.io);
        if (comptime build_options.query_workbench) measurement.finish(.sqlite, .writer);
        self.writer_acquires += 1;
        self.writer.field_cipher = self.field_cipher;
        return &self.writer;
    }

    /// Caller holds the writer lock; all statements must already be finalized.
    pub fn recoverWriter(self: *Pool) DbError!void {
        try self.writer.recoverTransaction();
    }

    pub fn releaseWriter(self: *Pool) void {
        self.writer_mutex.unlock(self.io);
    }

    /// Opens a fresh read-only connection. Caller owns it and must call close().
    pub fn openReader(self: *Pool) DbError!Db {
        // Same constructor as the writer, so the reader gets the same per-connection SQL
        // functions (clock shadowing #84, sqlite-vec #157/#488).
        var db = try Db.openConnection(self.path, c.SQLITE_OPEN_READONLY | c.SQLITE_OPEN_FULLMUTEX);
        errdefer db.close();
        try db.exec("PRAGMA busy_timeout=5000;");
        // Match the writer's soft cache target on every reader, including overflow
        // connections. reader_cap bounds idle retention, not total live caches.
        try setCacheSize(&db, self.cache_kib);
        return db;
    }

    /// Checks out a read-only connection, reusing a warm pooled one when available
    /// to avoid the ~47us per-request `sqlite3_open_v2`+PRAGMA cost. Falls back to
    /// opening a fresh connection if the warm pool is empty. Each connection uses
    /// SQLITE_OPEN_FULLMUTEX and callers run a fresh prepared statement per query,
    /// so pooled reuse keeps the same read-only + thread-safe + WAL semantics as a
    /// freshly opened reader. Returns a `Db` by value (same shape as openReader());
    /// caller MUST hand it back via releaseReader() instead of close().
    pub fn acquireReader(self: *Pool) DbError!Db {
        const measurement = if (comptime build_options.query_workbench) workbench.PoolMeasurement.begin() else {};
        while (!self.reader_mutex.tryLock()) std.atomic.spinLoopHint();
        if (comptime build_options.query_workbench) measurement.finish(.sqlite, .reader);
        if (self.reader_count > 0) {
            self.reader_count -= 1;
            var db = self.readers[self.reader_count];
            self.reader_mutex.unlock();
            db.field_cipher = self.field_cipher;
            return db;
        }
        self.reader_mutex.unlock();
        // Pool empty (cold start or more concurrent readers than slots): open one.
        var db = try self.openReader();
        db.field_cipher = self.field_cipher;
        return db;
    }

    /// Returns a connection obtained from acquireReader() to the warm pool for
    /// reuse when a slot is free; otherwise closes it. SQLite finalizes any
    /// per-query statements when the caller finalizes them, and a read-only
    /// connection never holds an open transaction, so there is no stale state to
    /// reset between uses. Pass the same `*Db` you received from acquireReader().
    pub fn releaseReader(self: *Pool, reader: *Db) void {
        while (!self.reader_mutex.tryLock()) std.atomic.spinLoopHint();
        if (self.reader_count < self.reader_cap) {
            self.readers[self.reader_count] = reader.*;
            self.reader_count += 1;
            self.reader_mutex.unlock();
            return;
        }
        self.reader_mutex.unlock();
        reader.close();
    }
};

test "bindDouble round-trips a REAL" {
    var db = try Db.openMemory();
    defer db.close();
    try db.exec("CREATE TABLE t (x REAL);");
    var ins = try db.prepare("INSERT INTO t (x) VALUES (?1);");
    try ins.bindDouble(1, 2.5);
    try std.testing.expect((try ins.step()) == false);
    ins.finalize();
    var sel = try db.prepare("SELECT x FROM t;");
    defer sel.finalize();
    try std.testing.expect((try sel.step()));
    try std.testing.expectApproxEqAbs(@as(f64, 2.5), sel.columnDouble(0), 0.0001);
}

test "column type, double, and null detection" {
    var db = try Db.openMemory();
    defer db.close();
    try db.exec("CREATE TABLE t (a REAL, b TEXT);");
    try db.exec("INSERT INTO t (a, b) VALUES (3.5, NULL);");
    var sel = try db.prepare("SELECT a, b FROM t;");
    defer sel.finalize();
    try std.testing.expect((try sel.step()) == true);
    try std.testing.expectEqual(Stmt.ColumnType.Float, sel.columnType(0));
    try std.testing.expectApproxEqAbs(@as(f64, 3.5), sel.columnDouble(0), 0.0001);
    try std.testing.expect(sel.isNull(1));
}

test "pool: a reader sees writes committed by the writer (WAL)" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    // realPathFileAlloc returns [:0]u8 (null-terminated) in Zig 0.16.
    const dir_path = try tmp.dir.realPathFileAlloc(std.testing.io, ".", std.testing.allocator);
    defer std.testing.allocator.free(dir_path);
    const db_path = try std.testing.allocator.printSentinel("{s}/test.db", .{dir_path}, 0);
    defer std.testing.allocator.free(db_path);

    var pool = try Pool.init(std.testing.allocator, std.testing.io, db_path);
    defer pool.deinit();

    {
        const w = pool.acquireWriter();
        defer pool.releaseWriter();
        try w.exec("CREATE TABLE t (id INTEGER PRIMARY KEY);");
        try w.exec("INSERT INTO t (id) VALUES (7);");
    }

    var reader = try pool.openReader();
    defer reader.close();
    var sel = try reader.prepare("SELECT id FROM t;");
    defer sel.finalize();
    try std.testing.expect((try sel.step()) == true);
    try std.testing.expectEqual(@as(i64, 7), sel.columnInt(0));
}

/// Runs a nearest-neighbour ORDER BY through `conn` and asserts the closest row comes first.
/// Fails with PrepareFailed ("no such function: vec_distance_cosine") when sqlite-vec was not
/// registered on that connection (#488).
fn expectVectorOrdering(conn: *Db) !void {
    var sel = try conn.prepare("SELECT id FROM emb ORDER BY vec_distance_cosine(v, '[1,0]'), id;");
    defer sel.finalize();
    try std.testing.expect(try sel.step());
    try std.testing.expectEqualStrings("near", sel.columnText(0));
    try std.testing.expect(try sel.step());
    try std.testing.expectEqualStrings("mid", sel.columnText(0));
    try std.testing.expect(try sel.step());
    try std.testing.expectEqualStrings("far", sel.columnText(0));
}

test "pool: every query-serving connection registers sqlite-vec (#488)" {
    if (comptime !build_options.vector) return error.SkipZigTest;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir_path = try tmp.dir.realPathFileAlloc(std.testing.io, ".", std.testing.allocator);
    defer std.testing.allocator.free(dir_path);
    const db_path = try std.testing.allocator.printSentinel("{s}/test.db", .{dir_path}, 0);
    defer std.testing.allocator.free(db_path);

    var pool = try Pool.init(std.testing.allocator, std.testing.io, db_path);
    defer pool.deinit();

    {
        const w = pool.acquireWriter();
        defer pool.releaseWriter();
        try w.exec("CREATE TABLE emb (id TEXT, v TEXT);");
        try w.exec("INSERT INTO emb VALUES ('far','[0,1]'),('near','[1,0]'),('mid','[1,1]');");
        try expectVectorOrdering(w);
    }

    // A fresh reader (the cold-pool / overflow path that served `?vector=` lists with a 500).
    {
        var reader = try pool.openReader();
        defer reader.close();
        try expectVectorOrdering(&reader);
    }
    // The pooled path the HTTP list handler uses: a cold open on the empty pool, then (after
    // release parks it) a warm reuse of that same connection.
    try std.testing.expectEqual(@as(usize, 0), pool.reader_count);
    const cold_handle = blk: {
        var reader = try pool.acquireReader();
        defer pool.releaseReader(&reader);
        try expectVectorOrdering(&reader);
        break :blk reader.handle;
    };
    try std.testing.expectEqual(@as(usize, 1), pool.reader_count);
    {
        var reader = try pool.acquireReader();
        defer pool.releaseReader(&reader);
        try std.testing.expectEqual(cold_handle, reader.handle);
        try expectVectorOrdering(&reader);
        // A query embedding of the wrong dimension fails at step time with sqlite-vec's
        // dimension error on the connection — the backend message the list handler reads
        // (`conn.errMsg()`) when it maps a `?vector=` StepFailed to its 400.
        var bad = try reader.prepare("SELECT id FROM emb ORDER BY vec_distance_cosine(v, '[1,0,0]');");
        defer bad.finalize();
        try std.testing.expectError(DbError.StepFailed, bad.step());
        try std.testing.expect(std.mem.indexOf(u8, reader.errMsg(), "dimension mistmatch") != null);
    }
    // The inspection-command constructor.
    {
        var ro = try Db.openReadOnly(db_path);
        defer ro.close();
        try expectVectorOrdering(&ro);
    }
}

test "pool: acquireReader reuses a warm connection and sees committed writes" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir_path = try tmp.dir.realPathFileAlloc(std.testing.io, ".", std.testing.allocator);
    defer std.testing.allocator.free(dir_path);
    const db_path = try std.testing.allocator.printSentinel("{s}/test.db", .{dir_path}, 0);
    defer std.testing.allocator.free(db_path);

    var pool = try Pool.init(std.testing.allocator, std.testing.io, db_path);
    defer pool.deinit();

    {
        const w = pool.acquireWriter();
        defer pool.releaseWriter();
        try w.exec("CREATE TABLE t (id INTEGER PRIMARY KEY);");
        try w.exec("INSERT INTO t (id) VALUES (7);");
    }

    // First checkout: pool is cold, so this opens a fresh connection.
    try std.testing.expectEqual(@as(usize, 0), pool.reader_count);
    var r1 = try pool.acquireReader();
    {
        var sel = try r1.prepare("SELECT id FROM t;");
        defer sel.finalize();
        try std.testing.expect((try sel.step()) == true);
        try std.testing.expectEqual(@as(i64, 7), sel.columnInt(0));
    }
    const h1 = r1.handle;
    pool.releaseReader(&r1); // parks it in the warm pool
    try std.testing.expectEqual(@as(usize, 1), pool.reader_count);

    // Second checkout: must hand back the SAME warm connection and still read fine,
    // proving there is no stale state left behind from the prior use.
    var r2 = try pool.acquireReader();
    try std.testing.expectEqual(h1, r2.handle);
    try std.testing.expectEqual(@as(usize, 0), pool.reader_count);
    {
        const w = pool.acquireWriter();
        defer pool.releaseWriter();
        try w.exec("INSERT INTO t (id) VALUES (8);");
    }
    var sel2 = try r2.prepare("SELECT COUNT(*) FROM t;");
    defer sel2.finalize();
    try std.testing.expect((try sel2.step()) == true);
    try std.testing.expectEqual(@as(i64, 2), sel2.columnInt(0));
    pool.releaseReader(&r2);
}

test "pool: releaseReader closes overflow beyond the warm pool capacity" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir_path = try tmp.dir.realPathFileAlloc(std.testing.io, ".", std.testing.allocator);
    defer std.testing.allocator.free(dir_path);
    const db_path = try std.testing.allocator.printSentinel("{s}/test.db", .{dir_path}, 0);
    defer std.testing.allocator.free(db_path);

    var pool = try Pool.init(std.testing.allocator, std.testing.io, db_path);
    defer pool.deinit();
    {
        const w = pool.acquireWriter();
        defer pool.releaseWriter();
        try w.exec("CREATE TABLE t (id INTEGER PRIMARY KEY);");
    }

    // Check out more readers than the pool can hold, then return them all. The
    // pool must fill to capacity and close the rest without leaking handles.
    var readers: [reader_pool_size + 4]Db = undefined;
    for (&readers) |*rd| rd.* = try pool.acquireReader();
    for (&readers) |*rd| pool.releaseReader(rd);
    try std.testing.expectEqual(reader_pool_size, pool.reader_count);
}

fn readCacheSize(db: *Db) !i64 {
    var stmt = try db.prepare("PRAGMA cache_size;");
    defer stmt.finalize();
    try std.testing.expect((try stmt.step()) == true);
    return stmt.columnInt(0);
}

test "pool: cache_kib lever bounds the page cache on writer AND readers" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir_path = try tmp.dir.realPathFileAlloc(std.testing.io, ".", std.testing.allocator);
    defer std.testing.allocator.free(dir_path);
    const db_path = try std.testing.allocator.printSentinel("{s}/test.db", .{dir_path}, 0);
    defer std.testing.allocator.free(db_path);

    // 512 KiB budget -> PRAGMA cache_size reports -512 (negative = KiB) on every connection.
    var pool = try Pool.initOpts(std.testing.allocator, std.testing.io, db_path, .{ .cache_kib = 512 });
    defer pool.deinit();
    {
        const w = pool.acquireWriter();
        defer pool.releaseWriter();
        try std.testing.expectEqual(@as(i64, -512), try readCacheSize(w));
    }
    var reader = try pool.openReader();
    defer reader.close();
    try std.testing.expectEqual(@as(i64, -512), try readCacheSize(&reader));
}

test "pool: default cache_kib applies the memory-conscious default to connections" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir_path = try tmp.dir.realPathFileAlloc(std.testing.io, ".", std.testing.allocator);
    defer std.testing.allocator.free(dir_path);
    const db_path = try std.testing.allocator.printSentinel("{s}/test.db", .{dir_path}, 0);
    defer std.testing.allocator.free(db_path);

    var pool = try Pool.init(std.testing.allocator, std.testing.io, db_path);
    defer pool.deinit();
    const expected: i64 = -@as(i64, default_cache_kib);
    {
        const w = pool.acquireWriter();
        defer pool.releaseWriter();
        try std.testing.expectEqual(expected, try readCacheSize(w));
    }
    var reader = try pool.openReader();
    defer reader.close();
    try std.testing.expectEqual(expected, try readCacheSize(&reader));
}

test "prepare rejects empty whitespace and comment-only SQL" {
    var database = try Db.openMemory();
    defer database.close();
    for ([_][:0]const u8{ "", " \t\n", "-- comment", "/* comment */;" }) |sql|
        try std.testing.expectError(error.PrepareFailed, database.prepare(sql));
}
