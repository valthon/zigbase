"""Disposable databases only. Set ZIGBASE_SYNC_MEASURE to emit a JSON report."""
import contextlib
import http.client
import json
import os
from pathlib import Path
import sqlite3
import statistics
import time
import urllib.error
import urllib.request
from concurrent.futures import ThreadPoolExecutor

import pytest
from test_idempotency import call
from test_rest_idempotency import setup
from test_sync_http import provision, running


PATH = "/api/sync/v1/collections/tasks"


def patch(base, token, snapshot, key, title):
    row = snapshot["rows"][0]
    headers = {"Authorization": f"Bearer {token}", "Content-Type": "application/json",
               "Idempotency-Key": key, "X-Sync-Scope": snapshot["scope"],
               "X-Sync-Record-Id": row["id"], "X-Sync-Window": snapshot["window"], "X-Sync-Version": row["version"]}
    req = urllib.request.Request(base + PATH,
                                 data=json.dumps({"title": title}).encode(), headers=headers, method="PATCH")
    try:
        response = urllib.request.urlopen(req, timeout=15)
    except urllib.error.HTTPError as error:
        response = error
    with response:
        return response.status, json.load(response)


def pull(base, token):
    status, data, _ = call(base, "GET", PATH, token=token)
    assert status == 200
    return data


def counts(db, durable):
    receipts = db.execute("SELECT count(*) FROM _idempotency_receipts").fetchone()[0]
    events = db.execute("SELECT count(*) FROM _replay_events").fetchone()[0] if durable else 0
    return receipts, events


@pytest.mark.parametrize("backend", ["sqlite", "postgres"])
def test_sync_recovery(tmp_path, backend):
    url = os.environ.get("ZIGBASE_SYNC_RECOVERY_PG_TEST_URL") if backend == "postgres" else None
    binary, env = provision(tmp_path, backend, url)
    if url:
        import psycopg
        db = psycopg.connect(url, autocommit=True)
    else:
        db = sqlite3.connect(tmp_path / "data.db", isolation_level=None)
    with contextlib.closing(db):
        with running(binary, env, tmp_path) as (base, _):
            durable = call(base, "GET", "/api/meta")[1]["capabilities"]["durableRealtime"]
            admin, token, _, _ = setup(base)
            assert call(base, "POST", "/api/collections/tasks/records", {"title": "initial"}, admin)[0] == 201
            snapshot = pull(base, token)
            original = snapshot
        for outcome, point in (("committed", "before"), ("committed", "after"),
                               ("stale", "before"), ("stale", "after")):
            receipts, events = counts(db, durable)
            old = snapshot["rows"][0]
            envelope = original if outcome == "stale" else snapshot
            key = outcome + point
            with running(binary, {**env, "SYNC_FIXTURE_CRASH": point}, tmp_path) as (base, proc):
                with pytest.raises((http.client.RemoteDisconnected, ConnectionResetError)):
                    patch(base, token, envelope, key, key)
                assert proc.wait(timeout=10) == 86

            recorded = point == "after"
            changed = recorded and outcome == "committed"
            with running(binary, env, tmp_path) as (base, _):
                current = pull(base, token)["rows"][0]
                assert counts(db, durable) == (receipts + recorded, events + (changed and durable))
                assert current["record"]["title"] == (key if changed else old["record"]["title"])
                assert (current["version"] != old["version"]) == changed
                assert patch(base, token, envelope, key, key) == (
                    200, {"outcome": outcome, "replayed": recorded})
                assert patch(base, token, envelope, key, key) == (
                    200, {"outcome": outcome, "replayed": True})
                assert counts(db, durable) == (receipts + 1, events + (outcome == "committed" and durable))
                snapshot = pull(base, token)
                if outcome == "committed":
                    assert snapshot["rows"][0]["record"]["title"] == key
                if recorded or outcome == "stale":
                    assert snapshot["rows"][0] == current

        # Deliberately break coverage in this disposable fixture. A complete
        # snapshot cannot silently omit the visible record with no revision.
        with running(binary, env, tmp_path) as (base, _):
            collection = db.execute("SELECT id FROM _collections WHERE name='tasks'").fetchone()[0]
            side = "_zb_sync_" + collection.encode().hex()
            db.execute(f"DELETE FROM {side}")
            status, failure, _ = call(base, "GET", PATH, token=token)
            assert status == 503 and "rows" not in failure
            db.execute("UPDATE tasks SET title=title")
            assert len(pull(base, token)["rows"]) == 1

            # The row can exhaust hydration scratch before JSON sizing.
            arg = "%s" if url else "?"
            db.execute(f"UPDATE tasks SET title={arg}", ("x" * (1024 * 1024 + 1),))
            assert call(base, "GET", PATH, token=token)[0] == 413
            db.execute("UPDATE tasks SET title='initial'")

        report = os.environ.get("ZIGBASE_SYNC_MEASURE")
        if report:
            start = time.perf_counter()
            with running(binary, env, tmp_path) as (base, proc):
                ready = round((time.perf_counter() - start) * 1000, 1)
                metrics = measure(db, bool(url), base, token, proc.pid, durable)
                metrics["restart_ms"] = ready
                (Path(report) / f"{backend}.json").write_text(json.dumps(metrics, indent=2))


def memory(pid):
    lines = Path(f"/proc/{pid}/status").read_text().splitlines()
    return {line.split(":")[0]: int(line.split()[1]) for line in lines if line.startswith(("VmRSS:", "VmHWM:"))}


def measure(db, pg, base, token, pid, durable):
    def size():
        if pg:
            return db.execute("SELECT pg_database_size(current_database())").fetchone()[0]
        return db.execute("SELECT page_count*page_size FROM pragma_page_count(),pragma_page_size()").fetchone()[0]

    def get():
        req = urllib.request.Request(base + PATH, headers={"Authorization": f"Bearer {token}"})
        start = time.perf_counter()
        try:
            resp = urllib.request.urlopen(req, timeout=20)
        except urllib.error.HTTPError as error:
            resp = error
        with resp:
            body = resp.read()
            ms = (time.perf_counter() - start) * 1000
            parsed = json.loads(body)
            if resp.status != 200:
                assert "rows" not in parsed
            else:
                ids = [row["id"] for row in parsed["rows"]]
                assert len(set(ids)) == len(ids)
                assert all(row["record"]["id"] == row["id"] for row in parsed["rows"])
            return resp.status, len(body), len(parsed.get("rows", [])), ms

    stats = {"baseline_kib": memory(pid), "snapshot": {}}
    baseline = size()
    snap = pull(base, token)
    initial = counts(db, durable)
    for i in range(128 - initial[0]):
        status, result = patch(base, token, snap, f"capacity{i}", "once")
        assert status == 200 and result["outcome"] == ("committed" if i == 0 else "stale")
    assert counts(db, durable) == (128, initial[1] + durable)
    assert patch(base, token, snap, "excess", "overflow")[0] == 503
    assert patch(base, token, snap, "capacity0", "once") == (200, {"outcome": "committed", "replayed": True})
    assert counts(db, durable) == (128, initial[1] + durable)
    stats["capacity_growth_bytes"] = size() - baseline
    loaded = size()
    arg = "%s" if pg else "?"
    for previous, n in ((1, 1), (1, 100), (100, 500)):
        if n > 1:
            with contextlib.closing(db.cursor()) as cur:
                cur.executemany(f"INSERT INTO tasks(id,title,created,updated) VALUES({arg},{arg},'t','t')",
                                [(f"task{i:04}", "x" * 128) for i in range(previous, n)])
        assert get()[0] == 200
        samples = [get() for _ in range(20)]
        assert all(status == 200 and rows == n for status, _, rows, _ in samples)
        times = sorted(x[3] for x in samples)
        stats["snapshot"][n] = {"bytes": samples[0][1], "median_ms": round(statistics.median(times), 2),
                                "p95_ms": round(times[18], 2), "kib": memory(pid)}
    stats["rows_growth_bytes"] = size() - loaded
    with ThreadPoolExecutor(max_workers=8) as pool:
        burst = list(pool.map(lambda _: get(), range(8)))
    assert all(s == 503 or (s == 200 and rows == 500) for s, _, rows, _ in burst)
    assert any(s == 200 for s, _, _, _ in burst)
    stats["burst_status"] = [x[0] for x in burst]
    stats["burst_kib"] = memory(pid)
    assert get()[0] == 200
    db.execute(f"UPDATE tasks SET title={arg}", ("x" * 1800,))
    status, length, rows, _ = get()
    assert (status, rows) == (200, 500) and 950000 < length <= 1048576
    stats["near_limit"] = {"bytes": length, "kib": memory(pid)}
    db.execute(f"UPDATE tasks SET title={arg}", ("x" * 2200,))
    assert get()[0] == 413
    db.execute("UPDATE tasks SET title='hidden'")
    db.execute(f"UPDATE tasks SET title={arg} WHERE id='task0001'", ("x" * 65536,))
    assert get()[0] == 413
    db.execute("UPDATE tasks SET title='hidden' WHERE id='task0001'")
    with contextlib.closing(db.cursor()) as cur:
        cur.executemany(f"INSERT INTO tasks(id,title,created,updated) VALUES({arg},'hidden','t','t')",
                        [(f"hidden{i}",) for i in range(1501)])
    assert get()[0] == 413
    db.execute("DELETE FROM tasks WHERE id='hidden0'")
    status, _, visible, _ = get()
    assert (status, visible) == (200, 0)
    stats["final_kib"] = memory(pid)
    return stats
