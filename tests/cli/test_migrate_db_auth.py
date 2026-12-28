"""Exercise SQLite-to-PostgreSQL auth migration through the stock binary."""

import os

import pytest

from conftest import login, request, run, serve


def test_migrate_api_created_auth_collection(binary, tmp_path):
    # Must be an empty, disposable database dedicated to this test.
    target_url = os.environ.get("ZIGBASE_MIGRATE_TEST_TARGET")
    if not target_url:
        pytest.skip("requires a PostgreSQL-enabled binary and a fresh migration target")
    source = tmp_path / "source"
    source.mkdir()
    admin_email, admin_password = "admin@example.test", "test-admin-password"
    result = run(binary, "superuser", "create", "--data-dir", str(source),
                 "--email", admin_email, "--password", admin_password,
                 env={"ZIGBASE_DB_URL": ""})
    assert result.returncode == 0, result.stderr

    password = "test-old-password"
    members = "/collections/members/records"
    records = []
    with serve(binary, source) as api:
        token = login(api, "_superusers", admin_email, admin_password)["token"]
        status, created = request(api, "POST", "/collections", {
            "name": "members", "type": "auth",
            "fields": [{"id": "", "name": "slug", "type": "text", "unique": True}],
            "options": {"auth": {"identityFields": ["email", "username"]}},
        }, token)
        assert status == 201, created
        for slug in ("first", "second", "third"):
            status, record = request(api, "POST", members, {
                "email": f"{slug}@example.test", "username": slug,
                "slug": slug, "password": password,
            }, token)
            assert status == 201, record
            records.append(record)

    migrated = run(binary, "migrate-db", "--from", str(source / "data.db"), "--to", target_url)
    assert migrated.returncode == 0, "migrate-db failed"
    assert "members: 3 row(s)" in migrated.stderr

    with serve(binary, tmp_path / "target", target_url) as api:
        token = login(api, "_superusers", admin_email, admin_password)["token"]
        status, result = request(api, "GET", members, token=token)
        assert status == 200, result
        assert sorted((r["id"], r["slug"]) for r in result["items"]) == sorted(
            (r["id"], r["slug"]) for r in records
        )
        for record in records:
            for identity in (record["email"], record["username"]):
                assert login(api, "members", identity, password)["record"]["id"] == record["id"]

        # Each collision is independent: the other two keys are fresh.
        for key in ("email", "username", "slug"):
            candidate = {"email": "fresh@example.test", "username": "fresh",
                         "slug": "fresh", "password": password}
            candidate[key] = records[0][key]
            status, result = request(api, "POST", members, candidate, token)
            assert status == 409, (key, result)
