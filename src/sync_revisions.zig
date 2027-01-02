//! Transactional, opaque row revisions for explicitly enrolled collections.
//! Internal tokens only. The eventual wire protocol must bind them to identity,
//! account, schema and restore epoch. Always enumerate authorized base rows.
const std = @import("std");
const db = @import("db.zig");
const schema = @import("schema.zig");
const ddl = @import("ddl.zig");
const Allocator = std.mem.Allocator;
const Error = db.DbError || Allocator.Error || error{Conflict};

// Names use only hex from the stable collection ID. The trigger, function and
// table may share a name in PostgreSQL because their namespaces are distinct.
fn objectName(a: Allocator, id: []const u8) Error![]const u8 {
    if (id.len == 0 or id.len > 24) return error.Conflict;
    return a.print("_zb_sync_{x}", .{id});
}

const pg_body =
    \\BEGIN
    \\  IF TG_OP = 'UPDATE' AND OLD.id IS DISTINCT FROM NEW.id THEN
    \\    RAISE EXCEPTION 'sync requires immutable record IDs';
    \\  END IF;
    \\  EXECUTE format('INSERT INTO %I.%I (id,revision) VALUES ($1,replace(gen_random_uuid()::text,''-'','''')) ON CONFLICT (id) DO UPDATE SET revision=excluded.revision', TG_TABLE_SCHEMA, TG_NAME) USING NEW.id;
    \\  RETURN NULL;
    \\END
;

const Objects = struct {
    a: Allocator,
    conn: *db.Db,
    name: []const u8,
    base: []const u8,
    base_name: []const u8,
    side: []const u8,
    prefix: []const u8,
    pg: bool,

    // All strings are scratch belonging to the operation's private arena.
    fn init(arena: *std.heap.ArenaAllocator, conn: *db.Db, col: schema.Collection) Error!Objects {
        const a = arena.allocator();
        const name = try objectName(a, col.id);
        const pg = db.dbDialect(conn).kind == .postgres;
        const prefix = if (pg) blk: {
            var st = try conn.prepare("SELECT pg_catalog.quote_ident(current_schema()) FROM pg_catalog.pg_class c WHERE c.oid=pg_catalog.to_regclass('_collections') AND c.relnamespace=current_schema()::regnamespace AND c.relpersistence='p';");
            defer st.finalize();
            if (!try st.step()) return error.Conflict;
            break :blk try a.dupe(u8, st.columnText(0));
        } else "main";
        return .{ .a = a, .conn = conn, .name = name, .base_name = col.name, .base = try ddl.quoteIdent(a, col.name), .side = try ddl.quoteIdent(a, name), .pg = pg, .prefix = prefix };
    }

    fn exec(o: Objects, comptime fmt: []const u8, args: anytype) Error!void {
        try o.conn.exec(try o.a.printSentinel(fmt, args, 0));
    }

    fn table(o: Objects) Error![]const u8 {
        const base = if (o.pg) try o.a.print("{s}.{s}", .{ o.prefix, o.base }) else o.base;
        return o.a.print("{s} (id TEXT PRIMARY KEY NOT NULL REFERENCES {s}(id) ON DELETE CASCADE, revision TEXT NOT NULL CHECK(length(revision)=32))", .{ o.side, base });
    }

    fn sqliteTrigger(o: Objects, comptime update: bool) Error![]const u8 {
        const name = try ddl.quoteComposite(o.a, "{s}_{s}", .{ o.name, if (update) "au" else "ai" });
        const guard = if (update) "SELECT RAISE(ABORT,'sync requires immutable record IDs') WHERE NEW.id IS NOT OLD.id; " else "";
        return o.a.print("{s} AFTER {s} ON {s} BEGIN SELECT RAISE(ABORT,'sync requires record IDs') WHERE NEW.id IS NULL; {s}DELETE FROM {s} WHERE id=NEW.id; INSERT INTO {s}(id,revision) VALUES(NEW.id,lower(hex(randomblob(16)))); END", .{ name, if (update) "UPDATE" else "INSERT", o.base, guard, o.side, o.side });
    }

    fn present(o: Objects) Error!bool {
        var s = try o.conn.prepare(if (o.pg)
            "SELECT 1 FROM pg_catalog.pg_class WHERE relnamespace=current_schema()::regnamespace AND relname=$1;"
        else
            "SELECT 1 FROM main.sqlite_schema WHERE name=?1 COLLATE NOCASE;");
        defer s.finalize();
        try s.bindText(1, o.name);
        return s.step();
    }

    fn lock(o: Objects) Error!void {
        if (!o.conn.inTransaction()) return error.Conflict;
        if (o.pg) {
            try o.exec("LOCK TABLE {s}.{s} IN SHARE ROW EXCLUSIVE MODE;", .{ o.prefix, o.base });
        }
    }

    fn verifySqlite(o: Objects) Error!void {
        var temporary = try o.conn.prepare("SELECT 1 FROM sqlite_temp_schema WHERE tbl_name=?1 COLLATE NOCASE LIMIT 1;");
        defer temporary.finalize();
        try temporary.bindText(1, o.name);
        if (try temporary.step()) return error.Conflict;
        // A DROP with foreign_keys enabled can cascade into an unrelated table.
        var inbound = try o.conn.prepare("SELECT 1 FROM main.sqlite_schema s JOIN pragma_foreign_key_list(s.name,'main') f WHERE s.type='table' AND f.\"table\"=?1 COLLATE NOCASE LIMIT 1;");
        defer inbound.finalize();
        try inbound.bindText(1, o.name);
        if (try inbound.step()) return error.Conflict;
        var s = try o.conn.prepare("SELECT sql FROM main.sqlite_schema WHERE name=?1 AND type=?2;");
        defer s.finalize();
        inline for (.{ "", "_ai", "_au" }, 0..) |suffix, i| {
            const kind = if (i == 0) "TABLE" else "TRIGGER";
            const expected = try o.a.print("CREATE {s} {s}", .{ kind, if (i == 0) try o.table() else try o.sqliteTrigger(i == 2) });
            try s.bindText(1, try o.a.print("{s}{s}", .{ o.name, suffix }));
            try s.bindText(2, if (i == 0) "table" else "trigger");
            if (!try s.step() or !std.mem.eql(u8, s.columnText(0), expected)) return error.Conflict;
            s.reset();
        }
        // Dropping the side table must not discard another migration's objects.
        var extra = try o.conn.prepare("SELECT 1 FROM main.sqlite_schema WHERE tbl_name=?1 AND type IN ('trigger','index') AND sql IS NOT NULL LIMIT 1;");
        defer extra.finalize();
        try extra.bindText(1, o.name);
        if (try extra.step()) return error.Conflict;
    }

    fn verifyPg(o: Objects) Error!void {
        try o.exec("LOCK TABLE {s}.{s} IN SHARE ROW EXCLUSIVE MODE;", .{ o.prefix, o.side });
        // Prove the physical target, FK, trigger event mask and exact function
        // body in this schema. Never infer ownership from a name alone.
        var s = try o.conn.prepare(
            \\SELECT 1 FROM pg_catalog.pg_class r
            \\JOIN pg_catalog.pg_constraint fk ON fk.conrelid=r.oid AND fk.contype='f'
            \\JOIN pg_catalog.pg_class b ON b.oid=fk.confrelid AND b.relnamespace=r.relnamespace
            \\JOIN pg_catalog.pg_trigger t ON t.tgrelid=b.oid AND t.tgname=r.relname
            \\JOIN pg_catalog.pg_proc p ON p.oid=t.tgfoid AND p.pronamespace=r.relnamespace AND p.proname=r.relname
            \\WHERE r.relnamespace=current_schema()::regnamespace AND r.relname=$1 AND b.relname=$2
            \\AND r.relkind='r' AND r.relpersistence='p' AND r.relnatts=2 AND NOT r.relrowsecurity
            \\AND fk.confdeltype='c' AND fk.conkey=ARRAY[1]::smallint[] AND fk.convalidated
            \\AND fk.confkey=ARRAY[(SELECT attnum FROM pg_catalog.pg_attribute WHERE attrelid=b.oid AND attname='id')]
            \\AND t.tgtype=21 AND t.tgenabled='O' AND t.tgqual IS NULL AND t.tgattr=''::int2vector
            \\AND p.prosrc=$3 AND NOT p.prosecdef AND p.proconfig=ARRAY['search_path=pg_catalog']
            \\AND (SELECT count(*) FROM pg_catalog.pg_index WHERE indrelid=r.oid)=1
            \\AND NOT EXISTS (SELECT 1 FROM pg_catalog.pg_trigger WHERE tgrelid=r.oid AND NOT tgisinternal)
            \\AND EXISTS (SELECT 1 FROM pg_catalog.pg_index WHERE indrelid=r.oid AND indisprimary AND indkey='1'::int2vector)
            \\AND (SELECT count(*) FROM pg_catalog.pg_attribute WHERE attrelid=r.oid AND attnotnull AND atttypid='text'::regtype AND ((attnum=1 AND attname='id') OR (attnum=2 AND attname='revision')))=2;
        );
        defer s.finalize();
        try s.bindText(1, o.name);
        try s.bindText(2, o.base_name);
        try s.bindText(3, pg_body);
        if (!try s.step()) return error.Conflict;
    }

    fn verify(o: Objects) Error!void {
        if (o.pg) try o.verifyPg() else try o.verifySqlite();
    }

    fn coverage(o: Objects) Error!void {
        const malformed = if (o.pg) "r.revision ~ '[^0-9a-f]'" else "typeof(r.revision)<>'text' OR length(CAST(r.revision AS BLOB))<>32 OR r.revision GLOB '*[^0-9a-f]*'";
        var s = try o.conn.prepare(try o.a.printSentinel("SELECT 1 FROM {s}.{s} b LEFT JOIN {s}.{s} r ON b.id=r.id " ++
            "WHERE r.id IS NULL OR length(r.revision)<>32 OR {s} " ++
            "UNION ALL SELECT 1 FROM {s}.{s} r LEFT JOIN {s}.{s} b ON b.id=r.id WHERE b.id IS NULL LIMIT 1;", .{ o.prefix, o.base, o.prefix, o.side, malformed, o.prefix, o.side, o.prefix, o.base }, 0));
        defer s.finalize();
        if (try s.step()) return error.Conflict;
    }

    fn install(o: Objects) Error!void {
        try o.exec("CREATE TABLE {s}.{s};", .{ o.prefix, try o.table() });
        if (o.pg) {
            try o.exec("CREATE FUNCTION {s}.{s}() RETURNS trigger LANGUAGE plpgsql SET search_path = pg_catalog AS $sync${s}$sync$;", .{ o.prefix, o.side, pg_body });
            try o.exec("CREATE TRIGGER {s} AFTER INSERT OR UPDATE ON {s}.{s} FOR EACH ROW EXECUTE FUNCTION {s}.{s}();", .{ o.side, o.prefix, o.base, o.prefix, o.side });
        } else {
            inline for (.{ false, true }) |update| try o.exec("CREATE TRIGGER main.{s};", .{try o.sqliteTrigger(update)});
        }
        const token = if (o.pg) "replace(pg_catalog.gen_random_uuid()::text,'-','')" else "lower(hex(randomblob(16)))";
        try o.exec("INSERT INTO {s}.{s}(id,revision) SELECT id,{s} FROM {s}.{s};", .{ o.prefix, o.side, token, o.prefix, o.base });
        try o.verify();
        try o.coverage();
    }

    fn drop(o: Objects) Error!void {
        if (o.pg) {
            try o.exec("DROP TRIGGER {s} ON {s}.{s};", .{ o.side, o.prefix, o.base });
            try o.exec("DROP FUNCTION {s}.{s}();", .{ o.prefix, o.side });
        } else {
            inline for (.{ "ai", "au" }) |suffix| try o.exec("DROP TRIGGER main.{s};", .{try ddl.quoteComposite(o.a, "{s}_{s}", .{ o.name, suffix })});
        }
        try o.exec("DROP TABLE {s}.{s};", .{ o.prefix, o.side });
    }
};

/// Caller holds the schema lock. Restore with install after a successful rebuild.
pub fn detach(a: Allocator, w: *db.Db, col: schema.Collection) Error!bool {
    // Unenrollable legacy/system IDs have no revision objects.
    if (col.id.len == 0 or col.id.len > 24) return false;
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const o = try Objects.init(&arena, w, col);
    if (!try o.present()) return false;
    try o.lock();
    try o.verify();
    try o.drop();
    return true;
}

pub fn install(a: Allocator, w: *db.Db, col: schema.Collection) Error!void {
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const o = try Objects.init(&arena, w, col);
    try o.lock();
    try o.install();
}

pub fn ensure(a: Allocator, w: *db.Db, col: schema.Collection) Error!void {
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const o = try Objects.init(&arena, w, col);
    try o.lock();
    if (try o.present()) {
        try o.verify();
        try o.coverage();
    } else try o.install();
}

/// Internal lookup for a row already authorized by the caller in this transaction.
/// A missing revision for a live record is a coverage error, never a wildcard.
pub fn read(a: Allocator, w: *db.Db, col: schema.Collection, record_id: []const u8) Error!?[32]u8 {
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const o = try Objects.init(&arena, w, col);
    var s = try w.prepare(try o.a.printSentinel("SELECT revision FROM {s}.{s} WHERE id={s};", .{ o.prefix, o.side, if (o.pg) "$1" else "?1" }, 0));
    defer s.finalize();
    try s.bindText(1, record_id);
    if (!try s.step()) return null;
    return try parseRevision(s.columnText(0));
}

/// A correlated projection keeps a missing revision visible as NULL. An
/// inner join would silently drop a live, authorized row from the snapshot.
pub fn projection(a: Allocator, w: *db.Db, col: schema.Collection) Error![]u8 {
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const o = try Objects.init(&arena, w, col);
    return a.print("(SELECT revision FROM {s}.{s} WHERE {s}.id={s}.id)", .{ o.prefix, o.side, o.side, o.base });
}

pub fn parseRevision(text: []const u8) Error![32]u8 {
    if (text.len != 32) return error.Conflict;
    for (text) |digit| if (!std.ascii.isHex(digit) or std.ascii.isUpper(digit)) return error.Conflict;
    return text[0..32].*;
}

fn checkBulk(w: *db.Db, o: Objects, col: schema.Collection) !void {
    // A single set-based UPDATE must change every matching revision independently.
    try w.exec("WITH RECURSIVE n(i) AS (SELECT 1 UNION ALL SELECT i+1 FROM n WHERE i<500) INSERT INTO tasks(id,title) SELECT 'bulk'||i, 'batch' FROM n;");
    try o.exec("CREATE TEMP TABLE saved_revisions AS SELECT id,revision FROM {s};", .{o.side});
    try w.exec("UPDATE tasks SET title=title WHERE title='batch';");
    {
        var s = try w.prepare(try o.a.printSentinel("SELECT count(*),count(DISTINCT r.revision) FROM {s} r JOIN saved_revisions old ON old.id=r.id WHERE old.revision<>r.revision;", .{o.side}, 0));
        defer s.finalize();
        try std.testing.expect(try s.step());
        try std.testing.expectEqual(500, s.columnInt(0));
        try std.testing.expectEqual(500, s.columnInt(1));
    }
    try w.exec("DROP TABLE saved_revisions; DELETE FROM tasks WHERE title='batch';");
    try o.coverage();
    try std.testing.expect(try read(std.testing.allocator, w, col, "bulk1") == null);
}

const test_config = @import("sync.zig").Config{
    .collections = &.{.{ .name = "tasks", .writable = &.{"title"} }},
    .max_entries = 10,
    .retention_seconds = 60,
};

fn checkDrift(w: *db.Db, o: Objects, col: schema.Collection) !void {
    const sync = @import("sync.zig");
    const a = std.testing.allocator;
    try o.exec("UPDATE {s} SET revision='xxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxx' WHERE id='t';", .{o.side});
    try std.testing.expectError(error.Conflict, sync.initialize(a, std.testing.io, w, test_config, false));
    try std.testing.expectError(error.Conflict, read(a, w, col, "t"));
    // A hole must never become a fresh implicit enrollment, even on restart.
    try o.exec("DELETE FROM {s} WHERE id='t';", .{o.side});
    try std.testing.expectError(error.Conflict, sync.initialize(a, std.testing.io, w, test_config, false));
    try std.testing.expect(!w.inTransaction());
    try std.testing.expect(try read(a, w, col, "t") == null);
    try w.exec("UPDATE tasks SET title=title;");
    const first = (try read(a, w, col, "t")).?;
    try std.testing.expectError(error.ExecFailed, w.exec("UPDATE tasks SET id='other' WHERE id='t';"));
    try std.testing.expectEqual(first, (try read(a, w, col, "t")).?);

    // Malformed state or a migration-owned object is never dropped on a rebuild.
    try o.exec("CREATE INDEX extra_sync_test ON {s}(revision);", .{o.side});
    try std.testing.expectError(error.Conflict, @import("collections.zig").updateByName(a, std.testing.io, w, "tasks", col));
    try w.exec("DROP INDEX extra_sync_test;");
    try std.testing.expectEqual(first, (try read(a, w, col, "t")).?);
    if (o.pg) {
        try o.exec("ALTER TABLE tasks DISABLE TRIGGER {s};", .{o.side});
    } else {
        try o.exec("DROP TRIGGER {s};", .{try ddl.quoteComposite(o.a, "{s}_au", .{o.name})});
        try o.exec("CREATE TRIGGER {s} AFTER UPDATE ON tasks BEGIN SELECT 1; END;", .{try ddl.quoteComposite(o.a, "{s}_au", .{o.name})});
    }
    try std.testing.expectError(error.Conflict, sync.initialize(a, std.testing.io, w, test_config, false));
    try std.testing.expectError(error.Conflict, @import("collections.zig").deleteByName(a, w, "tasks"));
    try std.testing.expectEqual(first, (try read(a, w, col, "t")).?);
    if (o.pg) {
        try o.exec("ALTER TABLE tasks ENABLE TRIGGER {s};", .{o.side});
    } else {
        try o.exec("DROP TRIGGER {s};", .{try ddl.quoteComposite(o.a, "{s}_au", .{o.name})});
        try o.exec("CREATE TRIGGER {s};", .{try o.sqliteTrigger(true)});
    }
    try sync.initialize(a, std.testing.io, w, test_config, false);
}

fn checkMigration(w: *db.Db, o: Objects, col: schema.Collection) !void {
    const a = std.testing.allocator;
    const provision = @import("provision.zig");
    const M = @import("migrator.zig").Migrator;
    const Step = struct {
        fn fail(m: *M) !void {
            try m.detachSyncRevisions("tasks");
            return error.AbortSyncMigration;
        }
        fn remove(m: *M) !void {
            try m.detachSyncRevisions("tasks");
        }
    };
    const before = (try read(a, w, col, "t")).?;
    try std.testing.expectError(error.AbortSyncMigration, provision.runMigrations(a, std.testing.io, w, &.{.{ .id = "sync-detach", .up = Step.fail }}));
    try std.testing.expectEqual(before, (try read(a, w, col, "t")).?);
    try provision.runMigrations(a, std.testing.io, w, &.{.{ .id = "sync-detach", .up = Step.remove }});
    try std.testing.expect(!try o.present());
    try @import("sync.zig").initialize(a, std.testing.io, w, test_config, false);
    try std.testing.expect(!std.mem.eql(u8, &before, &(try read(a, w, col, "t")).?));
}

fn checkCascade(w: *db.Db) !void {
    const a = std.testing.allocator;
    const io = std.testing.io;
    const cols = @import("collections.zig");
    const parent = try cols.create(a, io, w, .{ .name = "owners", .id = "", .fields = &.{} });
    defer parent.deinit(a);
    const child = try cols.create(a, io, w, .{ .name = "items", .id = "", .fields = &.{
        .{ .name = "title", .id = "", .unique = true, .options = .{ .text = .{} } },
        .{ .name = "owner", .id = "", .options = .{ .relation = .{ .targetCollectionId = parent.id, .cascadeDelete = true } } },
        .{ .name = "other", .id = "", .options = .{ .relation = .{ .targetCollectionId = parent.id } } },
    }, .listRule = "@public", .viewRule = "@public", .updateRule = "@public" });
    defer child.deinit(a);
    var items_config = test_config;
    items_config.collections = &.{.{ .name = "items", .writable = &.{"title"} }};
    try @import("sync.zig").initialize(a, std.testing.io, w, items_config, false);
    try w.exec("INSERT INTO owners(id) VALUES('a'),('b'); INSERT INTO items(id,title,owner,other) VALUES('t','A','a','b');");
    const first = (try read(a, w, child, "t")).?;
    try w.exec("DELETE FROM owners WHERE id='b';");
    try std.testing.expect(!std.mem.eql(u8, &first, &(try read(a, w, child, "t")).?));
    try w.exec("DELETE FROM owners WHERE id='a';");
    try std.testing.expect(try read(a, w, child, "t") == null);
    if (db.dbDialect(w).kind == .sqlite) {
        try w.exec("INSERT INTO items(id,title) VALUES('t','same'); INSERT OR REPLACE INTO items(id,title) VALUES('z','same');");
        try std.testing.expect(try read(a, w, child, "t") == null);
    }
    try @import("sync.zig").initialize(a, std.testing.io, w, items_config, false);
}

fn exercise(w: *db.Db, peer: *db.Db) !void {
    const a = std.testing.allocator;
    const io = std.testing.io;
    const sync = @import("sync.zig");
    const cols = @import("collections.zig");
    try @import("migrations.zig").run(w);
    const col = try cols.create(a, io, w, .{ .name = "tasks", .id = "", .fields = &.{.{ .id = "", .name = "title", .options = .{ .text = .{} } }}, .listRule = "@public", .viewRule = "@public", .updateRule = "@public" });
    defer col.deinit(a);
    const insert = "INSERT INTO tasks(id,title) VALUES('t','A');";
    try w.exec(insert);
    const bad = sync.Config{ .collections = &.{ test_config.collections[0], .{ .name = "missing", .writable = &.{"title"} } }, .max_entries = 10, .retention_seconds = 60 };
    try std.testing.expectError(error.SyncUnknownCollection, sync.initialize(a, std.testing.io, w, bad, false));
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const o = try Objects.init(&arena, w, col);
    try std.testing.expect(!try o.present());
    // Hold the install transaction across a contending real writer. A write
    // issued before commit must either precede the snapshot or see the trigger.
    try w.beginImmediate();
    try @import("schema_gen.zig").lock(w);
    try ensure(a, w, col);
    try std.testing.expectError(error.ExecFailed, peer.exec("UPDATE tasks SET title='blocked';"));
    try w.commit();
    const backfilled = (try read(a, w, col, "t")).?;
    try peer.exec("UPDATE tasks SET title='A';");
    try std.testing.expect(!std.mem.eql(u8, &backfilled, &(try read(a, w, col, "t")).?));
    try sync.initialize(a, std.testing.io, peer, test_config, false);
    const original = (try read(a, w, col, "t")).?;
    try sync.initialize(a, std.testing.io, w, test_config, false);
    try std.testing.expectEqual(original, (try read(a, w, col, "t")).?);
    try w.begin();
    try w.exec("UPDATE tasks SET title=title;");
    try std.testing.expect(!std.mem.eql(u8, &original, &(try read(a, w, col, "t")).?));
    try w.exec("DELETE FROM tasks;");
    try std.testing.expect(try read(a, w, col, "t") == null);
    try w.rollback();
    try std.testing.expectEqual(original, (try read(a, w, col, "t")).?);
    try w.exec("UPDATE tasks SET title='B'; UPDATE tasks SET title='A';");
    const aba = (try read(a, w, col, "t")).?;
    try std.testing.expect(!std.mem.eql(u8, &original, &aba));
    try w.exec("DELETE FROM tasks;");
    try w.exec(insert);
    const recreated = (try read(a, w, col, "t")).?;
    try std.testing.expect(!std.mem.eql(u8, &aba, &recreated));
    try w.exec("INSERT INTO tasks(id,title) VALUES('t','A') ON CONFLICT(id) DO UPDATE SET title='A';");
    const upsert = (try read(a, w, col, "t")).?;
    try std.testing.expect(!std.mem.eql(u8, &recreated, &upsert));
    try checkBulk(w, o, col);
    try checkDrift(w, o, col);
    try checkMigration(w, o, col);
    const migrated = (try read(a, w, col, "t")).?;
    var changed = col;
    changed.fields = &.{ col.fields[0], .{ .id = "", .name = "label", .options = .{ .text = .{} } } };
    try w.begin();
    (try cols.updateByName(a, io, w, "tasks", changed)).deinit(a);
    try w.rollback();
    try std.testing.expectEqual(migrated, (try read(a, w, col, "t")).?);
    (try cols.updateByName(a, io, w, "tasks", changed)).deinit(a);
    const rebuilt = (try read(a, w, col, "t")).?;
    try std.testing.expect(!std.mem.eql(u8, &migrated, &rebuilt));
    try w.exec("UPDATE tasks SET label='edited';");
    const edited = (try read(a, w, col, "t")).?;
    try std.testing.expect(!std.mem.eql(u8, &rebuilt, &edited));
    try @import("collection_rename.zig").rename(a, io, w, "tasks", "chores");
    try std.testing.expect(!std.mem.eql(u8, &edited, &(try read(a, w, col, "t")).?));
    try cols.deleteByName(a, w, "chores");
    try std.testing.expect(!try o.present());
    try checkCascade(w);
}

fn reopen(w: *db.Db, fresh: *db.Db) !void {
    const a = std.testing.allocator;
    const col = (try @import("collections.zig").getByName(a, w, "items")).?;
    defer col.deinit(a);
    try w.exec("INSERT INTO items(id,title) VALUES('t','last');");
    const before = (try read(a, w, col, "t")).?;
    var config = test_config;
    config.collections = &.{.{ .name = "items", .writable = &.{"title"} }};
    try @import("sync.zig").initialize(a, std.testing.io, fresh, config, false);
    try std.testing.expectEqual(before, (try read(a, fresh, col, "t")).?);
}

test "SQLite revision lifecycle" {
    const a = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try tmp.dir.realPathFileAlloc(std.testing.io, ".", a);
    defer a.free(dir);
    const path = try a.printSentinel("{s}/sync.db", .{dir}, 0);
    defer a.free(path);
    var w = try db.Db.open(path);
    defer w.close();
    var peer = try db.Db.open(path);
    defer peer.close();
    try w.exec("PRAGMA journal_mode=WAL;");
    try peer.exec("PRAGMA busy_timeout=0;");
    try w.exec("PRAGMA foreign_keys=OFF;");
    try std.testing.expectError(error.SyncForeignKeysRequired, @import("sync.zig").initialize(a, std.testing.io, &w, test_config, false));
    try w.exec("PRAGMA foreign_keys=ON;");
    try exercise(&w, &peer);
    var fresh = try db.Db.open(path);
    defer fresh.close();
    try reopen(&w, &fresh);
}

test "pg revision lifecycle" {
    if (comptime !@import("build_options").postgres) return error.SkipZigTest;
    const url = std.testing.environ.getPosix("ZIGBASE_PG_TEST_URL") orelse return error.SkipZigTest;
    const a = std.testing.allocator;
    var w = try db.Db.openPostgres(a, std.testing.io, url);
    defer w.close();
    const suffix = try @import("crypto.zig").genToken(std.testing.io, a, 12);
    defer a.free(suffix);
    const create = try a.printSentinel("CREATE SCHEMA rev_{s}; SET search_path TO rev_{s};", .{ suffix, suffix }, 0);
    defer a.free(create);
    const drop = try a.printSentinel("DROP SCHEMA rev_{s} CASCADE;", .{suffix}, 0);
    defer a.free(drop);
    try w.exec(create);
    defer w.exec(drop) catch |err| std.log.err("revision cleanup failed ({s})", .{@errorName(err)});
    const use = try a.printSentinel("SET search_path TO rev_{s}; SET lock_timeout='200ms';", .{suffix}, 0);
    defer a.free(use);
    var peer = try db.Db.openPostgres(a, std.testing.io, url);
    defer peer.close();
    try peer.exec(use);
    try exercise(&w, &peer);
    var fresh = try db.Db.openPostgres(a, std.testing.io, url);
    defer fresh.close();
    try fresh.exec(use);
    try reopen(&w, &fresh);
}
