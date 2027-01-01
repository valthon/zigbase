import type { ZbRecord } from "../records.js";

export type Patch = Record<string, string | number | boolean | null>;
export type Reason = "stale" | "expired" | "rejected" | "scope";
export interface Conflict<T> {
  id: string;
  reason: Reason;
  base: T;
  draft: T;
  remote: T;
  /** Identifies the exact review the caller saw, even across tabs. */
  review: string;
}
export interface SyncView<T> {
  records: T[];
  pending: string[];
  conflicts: Conflict<T>[];
  /** False when the last attempt couldn't reach the server. */
  online: boolean;
}

interface Row<T> { id: string; version: string; record: T }
export interface Snapshot<T> {
  scope: string;
  generation: number;
  window: string;
  rows: Row<T>[];
}
export interface Edit<T> {
  key: string;
  base: Row<T>;
  body: string;
  window: string;
  scope: string;
  status: "queued" | "sending" | "committed" | Reason;
}
export interface State<T> {
  session: string;
  snapshot: Snapshot<T>;
  edits: Edit<T>[];
  suspended: boolean;
  online: boolean;
}

const bytes = (text: string) => new TextEncoder().encode(text).length;

export function encodePatch(patch: Patch): string {
  if (!patch || Object.getPrototypeOf(patch) !== Object.prototype || !Object.keys(patch).length) {
    throw new Error("Expected a nonempty scalar patch");
  }
  for (const [key, value] of Object.entries(patch)) {
    if (!/^[A-Za-z_][A-Za-z0-9_]*$/.test(key) || ["id", "created", "updated", "__proto__"].includes(key) ||
        !(value === null || typeof value === "string" || typeof value === "boolean" || Number.isFinite(value))) {
      throw new Error("Only absolute scalar assignments are supported");
    }
  }
  const body = JSON.stringify({ ...patch });
  if (bytes(body) > 65536) throw new Error("Sync patch exceeds 64 KiB");
  return body;
}

// A malformed or truncated response must never act as an empty snapshot.
export function parseSnapshot<T extends ZbRecord>(text: string): Snapshot<T> {
  if (bytes(text) > 1048576) throw new Error("Sync snapshot exceeds 1 MiB");
  const s = JSON.parse(text);
  const valid = (v: unknown) => typeof v === "string" && v.length > 0 && v.length <= 256;
  const ids = new Set<string>();
  if (!valid(s?.scope) || !valid(s.window) || !Number.isSafeInteger(s.generation) ||
      !Array.isArray(s.rows) || s.rows.length > 500) throw new Error("Invalid sync snapshot");
  for (const row of s.rows) {
    if (!valid(row?.id) || ids.has(row.id) || !valid(row.version) || row.record?.id !== row.id) {
      throw new Error("Invalid sync row");
    }
    ids.add(row.id);
  }
  return s;
}

export function merge<T>(state: State<T>, snapshot: Snapshot<T>): void {
  state.edits = state.edits.filter(edit => {
    const row = snapshot.rows.find(r => r.id === edit.base.id);
    if (!row || edit.status === "committed") return false;
    if (edit.scope !== snapshot.scope) edit.status = "scope";
    else if (edit.status === "queued") {
      // Never replace any part of an envelope that may have left the device.
      if (edit.base.version !== row.version) edit.status = "stale";
      else edit.window = snapshot.window;
    }
    return true;
  });
  state.snapshot = snapshot;
  state.suspended = false;
  state.online = true;
}

export function queue<T>(state: State<T>, id: string, body: string): void {
  const base = state.snapshot.rows.find(row => row.id === id);
  if (!base) throw new Error("Record unavailable");
  if (state.edits.some(e => e.base.id === id)) throw new Error("Resolve the pending edit first");
  const { window, scope } = state.snapshot;
  const edit: Edit<T> = { key: crypto.randomUUID(), base, body, window, scope, status: "queued" };
  if (bytes(JSON.stringify([...state.edits, edit])) > 1048576) throw new Error("Sync queue exceeds 1 MiB");
  state.edits.push(edit);
}

export function view<T>(state: State<T>): SyncView<T> {
  if (state.suspended) throw new Error("Sync requires a fresh snapshot");
  const pending: string[] = [];
  const conflicts: Conflict<T>[] = [];
  const records = state.snapshot.rows.map(row => {
    const edit = state.edits.find(e => e.base.id === row.id);
    if (!edit) return row.record;
    const draft = { ...edit.base.record, ...JSON.parse(edit.body) };
    if (edit.status === "queued" || edit.status === "sending" || edit.status === "committed") {
      pending.push(row.id);
      return draft;
    }
    conflicts.push({ id: row.id, reason: edit.status, base: edit.base.record, draft,
      remote: row.record, review: JSON.stringify([edit.key, edit.status, row.version]) });
    return row.record;
  });
  return { records, pending, conflicts, online: state.online };
}
