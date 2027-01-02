"""Exercise the opt-in sync routes over HTTP against disposable databases."""
from contextlib import closing, contextmanager
import json
import os
import subprocess
import urllib.error
import urllib.request
from concurrent.futures import ThreadPoolExecutor

import pytest
from conftest import _reserve_port, _stop_server, _wait_reachable_or_fail
from test_idempotency import call
from test_rest_idempotency import setup


def provision(tmp_path, backend, url):
    binary = os.environ.get("ZIGBASE_TEST_SYNC_BINARY")
    if not binary or (backend == "postgres" and not url):
        pytest.skip("requires sync fixture and dedicated database")
    env = {**os.environ, "ZIGBASE_DATA_DIR": str(tmp_path), "ZIGBASE_SERVE_BACKGROUND": "0"}
    env.pop("ZIGBASE_DB_URL", None)
    env.pop("SYNC_FIXTURE_CRASH", None)
    if url:
        env["ZIGBASE_DB_URL"] = url
    subprocess.run([binary, "superuser", "create", "--email", "admin@x.io", "--password", "adminpassword"], env=env, check=True, capture_output=True, timeout=30)
    return binary, env


@contextmanager
def running(binary, env, tmp_path):
    with _reserve_port() as port:
        log_path = tmp_path / "sync.log"
        with log_path.open("wb") as log:
            proc = subprocess.Popen([binary, "serve", "--insecure-cookies"], env={**env, "ZIGBASE_HTTP_PORT": str(port)}, stdout=log, stderr=subprocess.STDOUT)
        try:
            _wait_reachable_or_fail(proc, port, str(log_path), serve_file=tmp_path / "serve.json")
            yield f"http://127.0.0.1:{port}", proc
        finally:
            _stop_server(proc)


@pytest.mark.parametrize("backend", ["sqlite", "postgres"])
def test_sync_http(tmp_path, backend):
    url = os.environ.get("ZIGBASE_SYNC_PG_TEST_URL") if backend == "postgres" else None
    binary, env = provision(tmp_path, backend, url)
    with running(binary, env, tmp_path) as (base, _):
        exercise(base, url, tmp_path)


def exercise(base, url, tmp_path):
    admin, token, user, _ = setup(base)
    path = "/api/sync/v1/collections/tasks"
    crud = "/api/collections/tasks/records"
    assert call(base, "GET", "/api/meta")[1]["capabilities"]["sync"]
    assert call(base, "GET", path)[0] == 401
    assert call(base, "GET", path, token=admin)[0] == 401
    assert call(base, "GET", path + "?filter=x", token=token)[0] == 400
    assert call(base, "GET", path, token=token)[1]["rows"] == []
    status, task, _ = call(base, "POST", crud, {"title": "base"}, admin)
    assert status == 201
    rid = task["id"]
    for title in ("unlisted", "hidden"):
        assert call(base, "POST", crud, {"title": title}, admin)[0] == 201
    status, snapshot, headers = call(base, "GET", path, token=token)
    assert status == 200
    assert "no-store" in headers["Cache-Control"]
    row, = snapshot["rows"]
    assert row["id"] == rid and row["record"]["title"] == "base"

    assert call(base, "GET", path, token=token)[1]["rows"][0]["version"] == row["version"]

    def send(key="first", body=b'{"title":"edit"}', target=rid, **changes):
        headers = {"Authorization": f"Bearer {token}", "Content-Type": "application/json",
                   "Idempotency-Key": key, "X-Sync-Window": snapshot["window"],
                   "X-Sync-Scope": snapshot["scope"], "X-Sync-Version": row["version"], "X-Sync-Record-Id": target}
        headers.update(changes)
        request = urllib.request.Request(base + path, data=body, headers=headers, method="PATCH")
        try:
            response = urllib.request.urlopen(request, timeout=15)
        except urllib.error.HTTPError as error:
            response = error
        with response:
            return response.status, json.load(response)

    for body in (b'{}', b'{"title":"a","title":"b"}', b'{"title+":1}', b'{"id":"other"}', b'{"title":{}}'):
        assert send(body=body)[0] == 400
    assert send(**{"X-Sync-Scope": "other"})[0] == 410
    assert send(**{"X-Sync-Version": "other"})[0] == 410
    for invalid in ("", "a b", "x" * 256):
        assert send(target=invalid)[0] == 400
    assert send(body=b'{"title":"hidden"}')[0] == 404
    assert call(base, "GET", path, token=token)[1]["rows"] == [row]
    # This fits the input limit, but the encoded row also includes metadata.
    oversized = json.dumps({"title": "x" * 65500}).encode()
    assert len(oversized) <= 65536
    assert send(body=oversized)[0] == 413
    assert call(base, "GET", path, token=token)[1]["rows"] == [row]
    # Every row fits separately, but this edit would overflow the full snapshot.
    fillers = []
    for _ in range(17):
        status, filler, _ = call(base, "POST", crud, {"title": "x" * 60000}, admin)
        assert status == 201
        fillers.append(filler["id"])
    before = call(base, "GET", path, token=token)[1]["rows"]
    assert len(before) == 18
    assert send(body=json.dumps({"title": "y" * 32000}).encode())[0] == 413
    assert call(base, "GET", path, token=token)[1]["rows"] == before
    for fid in fillers:
        assert call(base, "DELETE", crud + "/" + fid, token=admin)[0] == 204
    if url:
        import psycopg
        with psycopg.connect(url) as blocker, ThreadPoolExecutor() as pool:
            blocker.execute("LOCK TABLE _collections IN ACCESS EXCLUSIVE MODE")
            pending = pool.submit(send)
            try:
                assert_blocked(url, blocker)
                assert pending.result(timeout=8)[0] == 503
            finally:
                blocker.rollback()
            blocker.execute("SELECT id FROM tasks WHERE id=%s FOR UPDATE", (rid,))
            pending = pool.submit(send)
            try:
                assert_blocked(url, blocker)
                assert pending.result(timeout=8)[0] == 503
                # The same application writer must serve unrelated writes
                # while the original lock is still held.
                status, probe, _ = call(base, "POST", crud, {"title": "probe"}, admin)
                assert status == 201
                assert call(base, "DELETE", crud + "/" + probe["id"], token=admin)[0] == 204
            finally:
                blocker.rollback()
        assert call(base, "GET", path, token=token)[1]["rows"] == [row]
    # Rejections and lock timeouts must leave the key and revision reusable.
    assert send() == (200, {"outcome": "committed", "replayed": False})
    assert call(base, "PATCH", crud + "/" + rid, {"title": "later"}, admin)[0] == 200
    assert send() == (200, {"outcome": "committed", "replayed": True})
    assert send(body=b'{"title": "edit"}')[0] == 409
    assert send("second") == (200, {"outcome": "stale", "replayed": False})
    assert send("second") == (200, {"outcome": "stale", "replayed": True})
    assert call(base, "GET", path, token=token)[1]["rows"][0]["record"]["title"] == "later"
    if os.environ.get("ZIGBASE_TEST_SYNC_SDK"):
        from sync_browser import check_browser
        check_browser(base, tmp_path, token, admin, rid, imported_rows(url, tmp_path))
    check_accounts(base, url, tmp_path, token, user["id"])
    if url:
        import psycopg
        with psycopg.connect(url) as writer, ThreadPoolExecutor() as pool:
            writer.execute('UPDATE users SET token_epoch=coalesce(token_epoch,0)+1 WHERE id=%s', (user["id"],))
            pending = pool.submit(send)
            try:
                assert_blocked(url, writer)
            finally:
                writer.commit()
            assert pending.result(timeout=10)[0] == 401
    else:
        assert call(base, "DELETE", crud + "/" + rid, token=admin)[0] == 204
        assert send()[0] == 404


@contextmanager
def database(url, tmp_path):
    import sqlite3
    if url:
        import psycopg
        conn = psycopg.connect(url, autocommit=True)
    else:
        conn = sqlite3.connect(tmp_path / "data.db", isolation_level=None)
    with closing(conn):
        yield conn


@contextmanager
def imported_rows(url, tmp_path):
    ids = ["task:1", "task%3A1", "a/b", "+", ".", "..", "x" * 255]
    arg = "%s" if url else "?"
    with database(url, tmp_path) as conn:
        for ident in ids:
            conn.execute(f"INSERT INTO tasks(id,title,created,updated) VALUES({arg},'import','t','t')", (ident,))
        try:
            yield ids
        finally:
            for ident in ids:
                conn.execute(f"DELETE FROM tasks WHERE id={arg}", (ident,))


def check_accounts(base, url, tmp_path, token, user_id):
    if url:
        import psycopg
    with database(url, tmp_path) as conn:
        for account in ("a", "b"):
            conn.execute(f"INSERT INTO _accounts(id,created,updated,slug) VALUES('{account}','t','t','{account}')")
            conn.execute(f"INSERT INTO notes(id,created,updated,title,account) VALUES('{account}','t','t','note','{account}')")
        arg = "%s" if url else "?"
        conn.execute(f"""INSERT INTO _memberships(id,created,updated,account,user_collection,"user",role,status)
                    VALUES('m','t','t','a','users',{arg},'editor','active')""", (user_id,))
        path = "/api/sync/v1/collections/notes"

        def request(account, snapshot=None):
            headers = {"Authorization": f"Bearer {token}", "X-Account-Id": account}
            target = base + path
            body = None
            if snapshot:
                headers.update({"Idempotency-Key": "note", "Content-Type": "application/json",
                                "X-Sync-Scope": snapshot["scope"], "X-Sync-Window": snapshot["window"],
                                "X-Sync-Version": snapshot["rows"][0]["version"]})
                headers["X-Sync-Record-Id"] = "a"
                body = b'{"title":"changed"}'
            try:
                response = urllib.request.urlopen(urllib.request.Request(target, data=body, headers=headers, method="PATCH" if body else "GET"), timeout=15)
            except urllib.error.HTTPError as error:
                response = error
            with response:
                return response.status, json.load(response)

        assert request("b")[0] == 401
        status, snap = request("a")
        assert status == 200
        assert [x["id"] for x in snap["rows"]] == ["a"]
        assert request("a", snap)[0] == 200
        if url:
            # Hold the target until the replay is waiting on it. A later
            # revocation must then wait for the replay's membership lock.
            with psycopg.connect(url) as target, psycopg.connect(url) as revoke, ThreadPoolExecutor() as pool:
                target.execute("SELECT id FROM notes WHERE id='a' FOR UPDATE")
                pending = pool.submit(request, "a", snap)
                try:
                    assert_blocked(url, target)
                    revoke.execute("SET LOCAL lock_timeout='300ms'")
                    with pytest.raises(psycopg.errors.LockNotAvailable):
                        revoke.execute("UPDATE _memberships SET role='reader' WHERE id='m'")
                    revoke.rollback()
                finally:
                    target.commit()
                assert pending.result(timeout=10) == (200, {"outcome": "committed", "replayed": True})
        conn.execute("UPDATE _memberships SET role='reader' WHERE id='m'")
        assert request("a", snap)[0] == 404
        conn.execute("UPDATE _memberships SET status='suspended' WHERE id='m'")
        assert request("a", snap)[0] == 401
        # Oversize snapshots are errors, never partial successes.
        with closing(conn.cursor()) as cursor:
            cursor.executemany(f"INSERT INTO tasks(id,title,created,updated) VALUES({arg},'visible','t','t')", [(str(i),) for i in range(501)])
        status, failure, _ = call(base, "GET", "/api/sync/v1/collections/tasks", token=token)
        assert status == 413 and "rows" not in failure


def assert_blocked(url, writer):
    import psycopg
    import time
    with psycopg.connect(url, autocommit=True) as observer:
        deadline = time.monotonic() + 5
        while time.monotonic() < deadline:
            if observer.execute("SELECT EXISTS(SELECT FROM pg_stat_activity WHERE datname=current_database() AND %s=ANY(pg_blocking_pids(pid)))", (writer.info.backend_pid,)).fetchone()[0]:
                return
            time.sleep(0.02)
        pytest.fail("no database lock wait observed")
