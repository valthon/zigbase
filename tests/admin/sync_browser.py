"""Real browser storage, same-origin SDK modules and the running sync fixture."""
import os
from pathlib import Path

from test_idempotency import call


def check_browser(base, tmp_path, token, admin, rid, imported_rows):
    from playwright.sync_api import Error, sync_playwright

    dist = Path(os.environ["ZIGBASE_TEST_SYNC_SDK"])
    profile = tmp_path / "profile"
    crud = "/api/collections/tasks/records/" + rid

    def start(browser):
        ctx = browser.launch_persistent_context(str(profile), headless=True)
        ctx.route(base + "/sdk/*", lambda route: route.fulfill(
            path=dist / Path(route.request.url).name, content_type="text/javascript"))
        ctx.route(base + "/app", lambda route: route.fulfill(content_type="text/html", body="<title>Sync</title>"))
        return ctx

    def page(ctx):
        tab = ctx.new_page()
        tab.goto(base + "/app")
        tab.evaluate("""async ({token, rid}) => {
          const {createClient} = await import('/sdk/index.js');
          const {syncCollection} = await import('/sdk/sync.js');
          window.rid = rid;
          window.sent = [];
          window.zb = createClient(location.origin, { fetch: async (url, init) => {
            if (window.expired && init.method === 'PATCH') return new Response('{}', {status:410});
            if (window.incomplete && init.method === "GET") return new Response('{"scope":"truncated"}');
            if (window.offline) throw new TypeError("offline");
            if (init.method === 'PATCH') {
              sent.push([init.headers.get("Idempotency-Key"), init.headers.get("X-Sync-Window"),
                         init.headers.get("X-Sync-Version"), init.headers.get("X-Sync-Record-Id"), init.body]);
              if (window.pause === "before") {
                window.waiting = true;
                return new Promise(() => {});
              }
              if (window.verifyTarget) {
                const headers = new Headers(init.headers);
                headers.set("X-Sync-Record-Id", window.verifyTarget);
                const wrong = await fetch(url, {...init, headers});
                if (wrong.status !== 410) throw new Error("Version accepted for another ID");
              }
              const res = await fetch(url, init);
              if (window.verifyTarget) {
                const replay = await (await fetch(url, init)).json();
                if (!replay.replayed || replay.outcome !== "committed") throw new Error("Missing replay");
              }
              if (window.dropBody) {
                await res.body.cancel();
                return new Response(new ReadableStream({
                  start(controller) { controller.error(new TypeError("body interrupted")); }
                }), {status: res.status});
              }
              if (window.pause === "after") {
                await res.json();
                window.waiting = true;
                return new Promise(() => {});
              }
              if (window.lose) {
                window.offline = true;
                throw new TypeError("reply lost");
              }
              return res;
            }
            return fetch(url, init);
          }});
          zb.authStore.save(token, null);
          window.tasks = syncCollection(zb, 'tasks');
          window.unused = syncCollection(zb, 'tasks');
          window.other = syncCollection(zb.withAccount('elsewhere'), 'tasks');
          window.denied = async p => { try { await p; return false; } catch { return true; } };
        }""", {"token": token, "rid": rid})
        return tab

    with sync_playwright() as pw:
        ctx = start(pw.chromium)
        try:
            a = page(ctx)
            assert a.evaluate("(async () => (await tasks.sync()).records[0].title)()") == "later"
            assert a.evaluate("denied(other.read())")
            # Abort the durable send checkpoint after saving the draft.
            # The queued edit survives, but no request may have left the tab.
            assert a.evaluate("""async () => {
              const put = IDBObjectStore.prototype.put;
              let writes = 0;
              IDBObjectStore.prototype.put = function(...args) {
                const result = put.apply(this, args);
                if (++writes === 2) this.transaction.abort();
                return result;
              };
              try {
                return await denied(tasks.update(rid, {title:'queued'})) &&
                  sent.length === 0 && (await tasks.read()).pending.length === 1;
              } finally { IDBObjectStore.prototype.put = put; }
            }""")
            assert a.evaluate("async () => (await tasks.sync()).records[0].title") == "queued"
            a.evaluate("window.sent = []")
            assert a.evaluate("""async () => {
              window.offline = true;
              const v = await tasks.update(rid, {title:'offline'});
              return !v.online && v.pending.length === 1 && v.records[0].title === 'offline';
            }""")
            ctx.close()
            ctx = start(pw.chromium)
            a = page(ctx)
            assert a.evaluate("async () => (await tasks.read()).records[0].title") == "offline"
            assert a.evaluate("async () => { window.lose = true; return (await tasks.sync()).pending.length; }") == 1
            first = a.evaluate("sent[0]")
            assert call(base, "GET", crud, token=admin)[1]["title"] == "offline"
            assert call(base, "PATCH", crud, {"title": "newer"}, admin)[0] == 200
            ctx.close()
            ctx = start(pw.chromium)
            a = page(ctx)
            # A sees its draft over a newer snapshot. B can finish replay,
            # but that does not mean A has seen the record underneath.
            assert a.evaluate("""async () => {
              window.lose = true;
              const v = await tasks.sync();
              return v.pending[0] === rid && v.records[0].title === "offline";
            }""")
            assert a.evaluate("sent[0]") == first
            b = page(ctx)
            assert b.evaluate("async () => (await tasks.sync()).records[0].title") == "newer"
            a.evaluate("window.offline = window.lose = false")
            assert a.evaluate("denied(tasks.update(rid, {title:'unseen'}))")
            assert a.evaluate("async () => (await tasks.read()).records[0].title") == "newer"
            b.evaluate("tasks.read()")
            assert call(base, "PATCH", crud, {"title": "remote"}, admin)[0] == 200
            assert a.evaluate("""async () => {
              const v = await tasks.update(rid, {title:'draft'});
              window.review = v.conflicts[0];
              return [review.reason, review.base.title, review.draft.title, review.remote.title];
            }""") == ["stale", "newer", "draft", "remote"]
            assert b.evaluate("denied(tasks.update(rid, {title:'obsolete'}))")
            assert a.evaluate("async () => (await tasks.resolve(review,'reapply')).records[0].title") == "draft"
            assert a.evaluate("denied(tasks.resolve(review,'discard'))")
            assert b.evaluate("async () => (await tasks.read()).records[0].title") == "draft"
            assert b.evaluate("""async () => {
              window.expired = true;
              const {conflicts:[c]} = await tasks.update(rid, {title:"uncertain"});
              window.expired = false;
              return c.reason === "expired" && await denied(tasks.resolve(c, "reapply"))
                && (await tasks.resolve(c, "discard")).conflicts.length === 0;
            }""")
            assert call(base, "PATCH", crud, {"title": "hidden"}, admin)[0] == 200
            assert a.evaluate("async () => (await tasks.sync()).records.length") == 0
            assert b.evaluate("async () => (await tasks.read()).records.length") == 0
            assert call(base, "PATCH", crud, {"title": "later"}, admin)[0] == 200
            a.evaluate("tasks.sync()")
            assert a.evaluate("async () => { window.incomplete = true; return denied(tasks.sync()); }")
            assert b.evaluate("denied(tasks.read())")
            a.evaluate("async () => { window.incomplete = false; await tasks.sync(); }")
            assert a.evaluate("""async () => {
              const [a, b] = await Promise.allSettled([
                tasks.update(rid, {title:'first'}), tasks.update(rid, {title:'second'})]);
              return [a.status, b.status];
            }""") == ["fulfilled", "rejected"]
            # Kill a renderer after its sending checkpoint, then after a real
            # HTTP commit but before the SDK can persist the acknowledgement.
            for boundary in ("before", "after"):
                a.evaluate("""point => {
                  window.pause = point;
                  void tasks.update(rid, {title: point});
                }""", boundary)
                a.wait_for_function("window.waiting === true", timeout=10000)
                envelope = a.evaluate("sent.at(-1)")
                with a.expect_event("crash", timeout=5000):
                    try:
                        a.goto("chrome://crash", timeout=5000)
                    except Error:
                        # Navigation can fail before the asynchronous crash event.
                        pass
                a.close()
                if boundary == "after":
                    assert call(base, "GET", crud, token=admin)[1]["title"] == boundary
                    assert call(base, "PATCH", crud, {"title": "post-crash"}, admin)[0] == 200
                else:
                    assert call(base, "GET", crud, token=admin)[1]["title"] == "first"
                recovered = b.evaluate("tasks.sync()")
                assert b.evaluate("sent.at(-1)") == envelope
                assert not recovered["pending"] and not recovered["conflicts"]
                assert recovered["records"][0]["title"] == ("post-crash" if boundary == "after" else boundary)
                a = page(ctx)
                a.evaluate("tasks.read()")
            # A response can fail after headers. The sent envelope survives
            # all retries, and neither a stale nor a signed-out handle owns it.
            checks = a.evaluate("""async () => {
              window.sent = [];
              window.dropBody = true;
              const v = await tasks.update(rid, {title:"lost-body"}).catch(() => null);
              const offline = v && !v.online && v.pending[0] === rid &&
                !(await tasks.read()).online && sent.length === 3 &&
                sent.every(s => JSON.stringify(s) === JSON.stringify(sent[0]));
              window.dropBody = false;
              const untouched = await denied(unused.clear());
              return [!!offline, untouched];
            }""")
            assert checks == [True, True]
            assert b.evaluate("async () => { zb.authStore.clear(); return denied(tasks.clear()); }")
            assert a.evaluate("async () => (await tasks.sync()).records[0].title") == "lost-body"
            b = page(ctx)
            b.evaluate("tasks.read()")
            a.evaluate("tasks.clear()")
            assert a.evaluate("denied(tasks.clear())")
            assert b.evaluate("denied(tasks.read())")
            assert b.evaluate("denied(tasks.sync())")
            assert a.evaluate("async () => { zb.authStore.clear(); return denied(tasks.sync()); }")
            with imported_rows as ids:
                c = page(ctx)
                assert c.evaluate("""async ids => {
                  await tasks.sync();
                  for (const [i, id] of ids.entries()) {
                    window.verifyTarget = ids[(i + 1) % ids.length];
                    const v = await tasks.update(id, {title: "edit" + i});
                    if (v.pending.length || v.conflicts.length ||
                        !ids.every((key, j) => v.records.find(r => r.id === key)?.title ===
                          (j <= i ? "edit" + j : "import"))) return false;
                  }
                  return true;
                }""", ids)
        finally:
            ctx.close()
