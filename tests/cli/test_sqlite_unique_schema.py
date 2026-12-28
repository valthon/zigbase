"""Check SQLite unique-field conflicts at both schema entry points."""

from contextlib import closing
import json
import sqlite3

import pytest

from conftest import login, request, run, serve


def snapshot(db_file):
    with closing(sqlite3.connect(db_file)) as conn:
        return (
            conn.execute("SELECT * FROM _collections WHERE name = 'entries'").fetchall(),
            conn.execute(
                "SELECT * FROM sqlite_schema WHERE tbl_name IN ('entries', 'entries__new') ORDER BY name"
            ).fetchall(),
            conn.execute("SELECT rowid, * FROM entries ORDER BY id").fetchall(),
        )


@pytest.mark.parametrize(("kind", "tenant", "second_account"), [
    ("base", False, "other"),
    ("base", True, "same"),
    ("auth", True, "other"),
], ids=["base", "tenant", "auth"])
@pytest.mark.parametrize("entry_point", ["http", "schema-apply"])
def test_sqlite_unique_field_conflict_is_atomic(binary, tmp_path, kind, tenant,
                                               second_account, entry_point):
    email, password = "admin@example.test", "test-admin-password"
    result = run(binary, "superuser", "create", "--data-dir", str(tmp_path),
                 "--email", email, "--password", password, env={"ZIGBASE_DB_URL": ""})
    assert result.returncode == 0, result.stderr

    definition = {
        "name": "entries",
        "type": kind,
        "fields": [
            {"id": "account_id", "name": "account", "type": "text"},
            {"id": "slug_id", "name": "slug", "type": "text", "unique": False},
        ],
        "options": {"tenant": {"field": "account"}} if tenant else {},
    }
    db_file = tmp_path / "data.db"
    message = ("Collection 'entries': field 'slug' is unique, but stored records repeat a value; "
               "make the values distinct, then retry.")

    with serve(binary, tmp_path) as api:
        token = login(api, "_superusers", email, password)["token"]
        status, result = request(api, "POST", "/collections", definition, token)
        assert status == 201, result
        with closing(sqlite3.connect(db_file)) as conn, conn:
            conn.executemany("INSERT INTO entries(id, account, slug) VALUES (?, ?, 'repeat')",
                             [("first", "same"), ("second", second_account)])
        before = snapshot(db_file)
        definition["fields"][1]["unique"] = True
        if entry_point == "http":
            status, result = request(api, "PATCH", "/collections/entries", definition, token)
            assert snapshot(db_file) == before
            assert status == 409, result
            assert result["message"] == message
            return

    path = tmp_path / "schema.json"
    path.write_text(json.dumps({"zigbaseSchema": 1, "collections": [definition]}))
    result = run(binary, "schema", "apply", str(path), "--data-dir", str(tmp_path),
                 env={"ZIGBASE_DB_URL": "", "ZIGBASE_LOG_LEVEL": "error"})
    assert snapshot(db_file) == before
    assert result.returncode == 1, result.stdout + result.stderr
    assert json.loads(result.stdout)["applied"] == []
    assert message in result.stderr
