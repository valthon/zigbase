import { describe, expect, it } from "vitest";
import { encodePatch, merge, parseSnapshot, queue, view, type State } from "../src/sync/model.js";

type Task = { id: string; title: string };
function snapshot(title = "base", version = "one") {
  return { scope: "alice", generation: 1, window: "w",
    rows: [{ id: "a", version, record: { id: "a", title } }] };
}
function start(): State<Task> {
  const state: State<Task> = {
    session: "s", snapshot: snapshot(), edits: [], suspended: false, online: true,
  };
  queue(state, "a", encodePatch({ title: "local" }));
  return state;
}

describe("sync reconciliation", () => {
  it("retains a possibly sent envelope byte for byte across pulls", () => {
    const s = start();
    s.edits[0]!.status = "sending";
    const original = structuredClone(s.edits);
    merge(s, { ...snapshot("other", "two"), window: "new" });
    expect(s.edits).toEqual(original);
    expect(() => queue(s, "a", "{}")).toThrow();
    s.edits[0]!.status = "committed";
    merge(s, snapshot("later", "three"));
    expect(view(s).records[0]?.title).toBe("later");
    expect(s.edits).toHaveLength(0);
  });

  it("refreshes an unsent window but does not rebase onto a changed version", () => {
    const s = start();
    merge(s, { ...snapshot(), window: "fresh" });
    expect(s.edits[0]?.window).toBe("fresh");
    merge(s, snapshot("base", "reverted"));
    expect(view(s).conflicts[0]?.reason).toBe("stale");
  });

  it("never infers a commit from equal fields or transfers a write to a new scope", () => {
    const s = start();
    s.edits[0]!.status = "expired";
    merge(s, snapshot("local", "two"));
    expect(view(s).conflicts[0]?.reason).toBe("expired");
    merge(s, { ...snapshot(), scope: "rotated" });
    expect(view(s).conflicts[0]?.reason).toBe("scope");
    s.suspended = true;
    expect(() => view(s)).toThrow();
    merge(s, { ...snapshot(), rows: [] });
    expect(s.edits).toHaveLength(0);
    expect(view(s).records).toEqual([]);
  });

  it("rejects partial, duplicate, and oversized snapshots", () => {
    const data = snapshot();
    expect(parseSnapshot(JSON.stringify(data))).toEqual(data);
    for (const rows of [null, [null], [...data.rows, ...data.rows], [{ id: "x" }]]) {
      expect(() => parseSnapshot(JSON.stringify({ ...data, rows }))).toThrow();
    }
    expect(() => parseSnapshot(" ".repeat(1048577))).toThrow();
  });

  it("accepts only bounded absolute scalar edits", () => {
    for (const patch of [{}, { "title+": "a" }, { id: "x" }, { count: Infinity },
      { title: "é".repeat(32768) }, { title: ["no"] }]) {
      expect(() => encodePatch(patch as never)).toThrow();
    }
    expect(encodePatch({ done: false, count: 0, title: null })).toBe('{"done":false,"count":0,"title":null}');
  });
});
