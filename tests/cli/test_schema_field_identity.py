"""Exercise field identity through the stock schema CLI on both backends."""

from contextlib import closing
import json
import os
import sqlite3
import subprocess
from urllib.parse import urlsplit, urlunsplit
from uuid import uuid4

import pytest

from conftest import run


def psql(url, sql):
    result = subprocess.run(
        ["psql", "-XAtq", "-v", "ON_ERROR_STOP=1", "--dbname", url, "-c", sql],
        capture_output=True, text=True, timeout=30,
    )
    if result.returncode != 0:
        raise RuntimeError(f"psql command failed for {sql}")
    return result.stdout.strip()


@pytest.fixture(params=["sqlite", "postgres"])
def database(request, tmp_path):
    if request.param == "sqlite":
        def query(sql):
            with closing(sqlite3.connect(tmp_path / "data.db")) as conn, conn:
                row = conn.execute(sql).fetchone()
                return "" if row is None else str(row[0])
        yield "", query
        return

    admin_url = os.environ.get("ZIGBASE_SCHEMA_TEST_PG_URL")
    if not admin_url:
        pytest.skip("requires psql, a PostgreSQL-enabled binary and ZIGBASE_SCHEMA_TEST_PG_URL")
    name = f"zb_schema_identity_{uuid4().hex}"
    url = urlunsplit(urlsplit(admin_url)._replace(path=f"/{name}"))
    psql(admin_url, f"CREATE DATABASE {name}")
    try:
        yield url, lambda sql: psql(url, sql)
    finally:
        psql(admin_url, f"DROP DATABASE {name}")


def field(name, **kwargs):
    return {"id": f"local_{name}", "name": name, "type": "text", **kwargs}


def schema_command(binary, tmp_path, url, *args):
    return run(binary, "schema", *args, "--data-dir", str(tmp_path),
               env={"ZIGBASE_DB_URL": url, "ZIGBASE_LOG_LEVEL": "error"})


def apply(binary, tmp_path, url, collections, *flags):
    path = tmp_path / "schema.json"
    path.write_text(json.dumps({"zigbaseSchema": 1, "collections": collections}))
    return schema_command(binary, tmp_path, url, "apply", str(path), *flags)


@pytest.mark.parametrize("incoming_id", ["", "foreign"], ids=["empty-id", "foreign-id"])
@pytest.mark.parametrize("change", ["unique", "options", "added-field"])
def test_apply_preserves_kept_fields(binary, tmp_path, database, incoming_id, change):
    url, query = database
    definitions = [
        {
            "name": name,
            "type": kind,
            "fields": [field("account"), field("label"), field("note")],
            "indexes": [{"name": f"{name}_note", "fields": ["note"]}],
            "options": {"tenant": {"field": "account"}},
            "viewRule": "@public",
        }
        for name, kind in [("entries", "base"), ("members", "auth")]
    ]
    initial = apply(binary, tmp_path, url, definitions)
    assert initial.returncode == 0, initial.stderr
    query("""
        INSERT INTO entries(id, created, updated, account, label, note)
        VALUES ('entry', 'created-on', 'updated-on', 'acct', 'label', 'base note')
    """)
    query("""
        INSERT INTO members(id, created, updated, account, label, note, email, username,
                            "passwordHash", "tokenKey", verified, token_epoch)
        VALUES ('member', 'created-on', 'updated-on', 'acct', 'label', 'auth note',
                'member@example.test', 'membername', 'stored-hash', 'stored-key', 1, 3)
    """)
    before = schema_command(binary, tmp_path, url, "dump", "--json")
    assert before.returncode == 0, before.stderr

    for definition in definitions:
        for f in definition["fields"]:
            f["id"] = f"foreign_{f['name']}" if incoming_id else ""
        label = definition["fields"][1]
        if change == "unique":
            label["unique"] = True
        elif change == "options":
            label["options"] = {"max": 50}
        else:
            definition["fields"].append(field("added", id=""))

    result = apply(binary, tmp_path, url, definitions)
    assert result.returncode == 0, result.stderr
    plan = json.loads(result.stdout)
    assert set(plan["applied"]) == {"entries", "members"}
    assert len(plan["changes"]) == 2
    assert {c["kind"] for c in plan["changes"]} == {
        "add_field" if change == "added-field" else "modify_field"
    }
    assert query("""
        SELECT count(*) FROM entries
        WHERE id='entry' AND created='created-on' AND updated='updated-on'
          AND account='acct' AND label='label' AND note='base note'
    """) == "1"
    assert query("""
        SELECT count(*) FROM members
        WHERE id='member' AND created='created-on' AND updated='updated-on'
          AND account='acct' AND label='label' AND note='auth note' AND email='member@example.test'
          AND username='membername' AND "passwordHash"='stored-hash' AND "tokenKey"='stored-key'
          AND verified=1 AND token_epoch=3
    """) == "1"

    after = schema_command(binary, tmp_path, url, "dump", "--json")
    assert after.returncode == 0, after.stderr
    for old, new in zip(json.loads(before.stdout)["collections"],
                        json.loads(after.stdout)["collections"], strict=True):
        assert {k: v for k, v in new.items() if k != "fields"} == {
            k: v for k, v in old.items() if k != "fields"
        }
        for old_field, new_field in zip(old["fields"], new["fields"][:3], strict=True):
            assert new_field["name"] == old_field["name"]
            assert new_field["id"] == old_field["id"]
        label = next(f for f in new["fields"] if f["name"] == "label")
        if change == "unique":
            assert label["unique"]
        elif change == "options":
            assert label["options"]["max"] == 50
        else:
            assert new["fields"][3]["id"]

    again = apply(binary, tmp_path, url, definitions)
    assert again.returncode == 0, again.stderr
    assert json.loads(again.stdout)["changes"] == []
    assert json.loads(again.stdout)["applied"] == []


@pytest.mark.parametrize("case", ["duplicate-claim", "reuse-old-name", "occupied-name", "swap"])
def test_apply_refuses_ambiguous_field_identity(binary, tmp_path, database, case):
    url, query = database
    collection = {"name": "entries", "fields": [field("leftcol"), field("rightcol")]}
    initial = apply(binary, tmp_path, url, [collection])
    assert initial.returncode == 0, initial.stderr
    query("INSERT INTO entries(id, leftcol, rightcol) VALUES ('r1', 'left', 'right')")

    if case == "duplicate-claim":
        collection["fields"] = [
            field("leftcol", id="foreign"),
            field("renamed", id="local_leftcol"),
            field("rightcol"),
        ]
    elif case == "reuse-old-name":
        collection["fields"] = [
            field("renamed", id="local_leftcol"),
            field("leftcol", id="new"),
            field("rightcol"),
        ]
    elif case == "occupied-name":
        collection["fields"] = [field("rightcol", id="local_leftcol")]
    else:
        collection["fields"] = [
            field("leftcol", id="local_rightcol"),
            field("rightcol", id="local_leftcol"),
        ]
    for flags in [("--dry-run",), ("--allow-destructive",)]:
        result = apply(binary, tmp_path, url, [collection], *flags)
        assert result.returncode == 1, result.stdout + result.stderr
        assert "collection 'entries' field" in result.stderr
        assert "same stored field" in result.stderr or "different stored fields" in result.stderr
        assert query("SELECT leftcol || ':' || rightcol FROM entries WHERE id='r1'") == "left:right"


@pytest.mark.parametrize("case", ["duplicate-collection", "collection-id-alias"])
def test_apply_refuses_ambiguous_collection_identity(binary, tmp_path, database, case):
    url, query = database
    entries = {"name": "entries", "fields": [field("label")]}
    notes = {"name": "notes", "fields": [field("note")]}
    initial = apply(binary, tmp_path, url, [entries, notes])
    assert initial.returncode == 0, initial.stderr
    query("INSERT INTO entries(id, label) VALUES ('r1', 'stored label')")
    query("INSERT INTO notes(id, note) VALUES ('r2', 'stored note')")

    if case == "duplicate-collection":
        desired = [
            {**entries, "fields": [field("renamed", id="local_label")]},
            {**entries, "fields": [field("label", id=""), field("added")]},
        ]
        message = "collection 'entries' appears more than once"
    else:
        # Imported metadata can have a collection ID that is also another collection's name.
        query("UPDATE _collections SET id='notes' WHERE name='entries'")
        query("UPDATE _storage_namespaces SET collection_id='notes' WHERE namespace='entries'")
        desired = [{**notes, "fields": [field("note"), field("added")]}]
        message = "collection name 'notes' is already the ID of collection 'entries'"

    for flags in [("--dry-run",), ()]:
        result = apply(binary, tmp_path, url, desired, *flags)
        assert result.returncode == 1, result.stdout + result.stderr
        assert message in result.stderr
        assert query("SELECT label FROM entries WHERE id='r1'") == "stored label"
        assert query("SELECT note FROM notes WHERE id='r2'") == "stored note"


def test_field_drop_then_add_is_destructive_and_converges(binary, tmp_path, database):
    url, query = database
    collection = {"name": "entries", "fields": [field("label"), field("note")]}
    initial = apply(binary, tmp_path, url, [collection])
    assert initial.returncode == 0, initial.stderr
    query("INSERT INTO entries(id, label, note) VALUES ('r1', 'old label', 'keep')")

    collection["fields"].pop(0)
    dry = apply(binary, tmp_path, url, [collection], "--dry-run")
    assert dry.returncode == 2, dry.stdout + dry.stderr
    assert [c["kind"] for c in json.loads(dry.stdout)["changes"]] == ["drop_field"]
    assert query("SELECT label FROM entries WHERE id='r1'") == "old label"

    result = apply(binary, tmp_path, url, [collection], "--allow-destructive")
    assert result.returncode == 0, result.stderr
    collection["fields"].append(field("label", id="new_label"))
    result = apply(binary, tmp_path, url, [collection])
    assert result.returncode == 0, result.stderr
    assert [c["kind"] for c in json.loads(result.stdout)["changes"]] == ["add_field"]
    assert query("SELECT note FROM entries WHERE id='r1' AND label IS NULL") == "keep"
    dump = schema_command(binary, tmp_path, url, "dump", "--json")
    assert dump.returncode == 0, dump.stderr
    fields = json.loads(dump.stdout)["collections"][0]["fields"]
    assert next(f for f in fields if f["name"] == "label")["id"] == "new_label"
    again = apply(binary, tmp_path, url, [collection])
    assert again.returncode == 0, again.stderr
    assert json.loads(again.stdout)["changes"] == []


@pytest.mark.parametrize("incoming_ids", ["distinct", "empty"])
@pytest.mark.parametrize("change", ["ids-only", "options", "unique", "layout"])
def test_apply_repairs_repeated_stored_ids(binary, tmp_path, database, incoming_ids, change):
    url, query = database
    collection = {"name": "entries", "fields": [
        field("leftcol"), field("rightcol"), field("dropcol"), field("keepcol"),
    ]}
    initial = apply(binary, tmp_path, url, [collection])
    assert initial.returncode == 0, initial.stderr
    query("""
        UPDATE _collections SET "schema" = replace(
            replace("schema", '"local_rightcol"', '"local_leftcol"'),
            '"local_dropcol"', '"local_leftcol"') WHERE name='entries'
    """)
    query("""
        INSERT INTO entries(id, leftcol, rightcol, dropcol, keepcol)
        VALUES ('r1', 'left', 'right', 'drop', 'keep')
    """)

    left, right, dropped, kept = collection["fields"]
    left["id"] = "local_leftcol" if incoming_ids == "distinct" else ""
    right["id"] = "right_repair" if incoming_ids == "distinct" else ""
    dropped["id"] = "drop_repair" if incoming_ids == "distinct" else ""
    expected = {("modify_field", f["name"]) for f in (left, right, dropped)}
    row_check = "keepcol='keep' AND dropcol='drop'"
    if change == "options":
        right["options"] = {"max": 50}
    elif change == "unique":
        right["unique"] = True
    elif change == "layout":
        kept["name"] = "renamed"
        collection["fields"] = [right, left, kept, field("added")]
        expected.remove(("modify_field", "dropcol"))
        expected.update({("drop_field", "dropcol"), ("rename_field", "renamed"), ("add_field", "added")})
        row_check = "renamed='keep' AND added IS NULL"
        if incoming_ids == "empty":
            # A new column can request the former ambiguous id. It must start empty.
            collection["fields"][-1]["id"] = "local_leftcol"

    dry = apply(binary, tmp_path, url, [collection], "--dry-run")
    assert dry.returncode == (2 if change == "layout" else 0), dry.stderr
    plan = json.loads(dry.stdout)
    assert {(c["kind"], c["field"]) for c in plan["changes"]} == expected
    assert plan["applied"] == []
    assert query("SELECT dropcol FROM entries WHERE id='r1'") == "drop"

    flags = ("--allow-destructive",) if change == "layout" else ()
    result = apply(binary, tmp_path, url, [collection], *flags)
    assert result.returncode == 0, result.stderr
    applied = json.loads(result.stdout)
    assert applied["changes"] == plan["changes"]
    assert applied["applied"] == ["entries"]
    assert query(f"""
        SELECT count(*) FROM entries
        WHERE id='r1' AND leftcol='left' AND rightcol='right' AND {row_check}
    """) == "1"

    dump = schema_command(binary, tmp_path, url, "dump", "--json")
    assert dump.returncode == 0, dump.stderr
    saved = {f["name"]: f for f in json.loads(dump.stdout)["collections"][0]["fields"]}
    assert set(saved) == {f["name"] for f in collection["fields"]}
    assert len({f["id"] for f in saved.values()} - {""}) == len(saved)
    assert saved[kept["name"]]["id"] == "local_keepcol"
    if change == "options":
        assert saved["rightcol"]["options"]["max"] == 50
    elif change == "unique":
        assert saved["rightcol"]["unique"]

    again = apply(binary, tmp_path, url, [collection])
    assert again.returncode == 0, again.stderr
    assert json.loads(again.stdout)["changes"] == []
    assert json.loads(again.stdout)["applied"] == []


def test_apply_repairs_empty_and_auth_reserved_stored_ids(binary, tmp_path, database):
    url, query = database
    collection = {"name": "members", "type": "auth", "fields": [field("bio"), field("note")]}
    initial = apply(binary, tmp_path, url, [collection])
    assert initial.returncode == 0, initial.stderr
    query("""
        UPDATE _collections SET "schema" = replace(
            replace("schema", '"local_bio"', '"_pwhash"'), '"local_note"', '""')
        WHERE name='members'
    """)
    query("""
        INSERT INTO members(id, bio, note, "passwordHash")
        VALUES ('r1', 'short bio', 'a note', 'stored-hash')
    """)

    collection["fields"] = [field("bio", id="_pwhash"), field("note", id="_pwhash")]
    repeated = apply(binary, tmp_path, url, [collection], "--dry-run")
    assert repeated.returncode == 1
    assert "Duplicate field id" in repeated.stderr
    collection["fields"] = [field("bio", id="_pwhash"), field("note", id="")]
    reserved = {"name": "other", "type": "auth", "fields": [field("bio", id="_pwhash")]}
    new = apply(binary, tmp_path, url, [reserved], "--dry-run")
    assert new.returncode == 1
    assert "Field id is reserved" in new.stderr

    dry = apply(binary, tmp_path, url, [collection], "--dry-run")
    assert dry.returncode == 0, dry.stderr
    plan = json.loads(dry.stdout)
    assert [(c["kind"], c["field"]) for c in plan["changes"]] == [
        ("modify_field", "bio"), ("modify_field", "note"),
    ]
    result = apply(binary, tmp_path, url, [collection])
    assert result.returncode == 0, result.stderr
    assert json.loads(result.stdout)["changes"] == plan["changes"]
    assert query("""
        SELECT bio || ':' || note || ':' || "passwordHash" FROM members WHERE id='r1'
    """) == "short bio:a note:stored-hash"

    dump = schema_command(binary, tmp_path, url, "dump", "--json")
    assert dump.returncode == 0, dump.stderr
    saved = json.loads(dump.stdout)["collections"][0]["fields"]
    assert len({f["id"] for f in saved} - {"", "_pwhash"}) == 2
    again = apply(binary, tmp_path, url, [collection])
    assert again.returncode == 0, again.stderr
    assert json.loads(again.stdout)["changes"] == []
    assert json.loads(again.stdout)["applied"] == []


@pytest.mark.parametrize("explicit_type", [True, False])
def test_apply_refuses_auth_field_rename_to_reserved_name(binary, tmp_path, database, explicit_type):
    url, query = database
    members = {"name": "members", "type": "auth", "fields": [field("contact")], "options": {}}
    initial = apply(binary, tmp_path, url, [members])
    assert initial.returncode == 0, initial.stderr
    query("""
        INSERT INTO members(id, created, updated, contact, email, username, "passwordHash", "tokenKey")
        VALUES ('member', '', '', 'keep me', 'member@example.test', '', 'hash', 'key')
    """)
    if not explicit_type:
        del members["type"]
    members["fields"][0]["name"] = "email"
    for flags in [("--dry-run",), ("--allow-destructive",)]:
        result = apply(binary, tmp_path, url, [members], *flags)
        assert result.returncode != 0
        assert "validation_reserved_name" in result.stderr
        assert query("SELECT contact FROM members WHERE id='member'") == "keep me"
        fields = json.loads(query("""SELECT "schema" FROM _collections WHERE name='members'"""))
        assert [(f["name"], f["id"]) for f in fields] == [("contact", "local_contact")]
