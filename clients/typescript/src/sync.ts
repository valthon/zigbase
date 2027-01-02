import type { Client } from "./client.js";
import type { ZbRecord } from "./records.js";
import { decodeJwtPayload } from "./jwt.js";
import { locked } from "./sync/store.js";
import {
  encodePatch, merge, parseSnapshot, queue, view,
  type Conflict, type Edit, type Patch, type State, type SyncView,
} from "./sync/model.js";

export type { Conflict, Patch, SyncView };

export interface SyncCollection<T> {
  /** Load the current snapshot and reconcile outstanding edits. Call again on reconnect. */
  sync(): Promise<SyncView<T>>;
  /** Read the last authorized local snapshot without making a request. */
  read(): Promise<SyncView<T>>;
  /** Save locally before attempting delivery. */
  update(id: string, patch: Patch): Promise<SyncView<T>>;
  resolve(conflict: Conflict<T>, choice: "discard" | "reapply"): Promise<SyncView<T>>;
  /** Erase this partition, including unsent work. */
  clear(): Promise<void>;
}

/** Browser only. Open after login, once per account and collection. */
export function syncCollection<T extends ZbRecord = ZbRecord>(client: Client, name: string): SyncCollection<T> {
  if (!/^[A-Za-z_][A-Za-z0-9_]*$/.test(name)) throw new Error("Invalid sync collection");
  const auth = client.authStore;
  const token = auth.token;
  const claims = token && decodeJwtPayload(token);
  if (!token || !auth.isValid || !claims || !claims.collection || !claims.id || claims.type !== "auth") {
    throw new Error("Sign in before opening sync");
  }
  const path = "/api/sync/v1/collections/" + name;
  const key = JSON.stringify([new URL(client.baseUrl || "/", location.href).href,
    claims.collection, claims.id, client.accountId ?? "", name]);
  // A replacement credential must prove the same scope online before local access.
  const fingerprint = crypto.subtle.digest("SHA-256", new TextEncoder().encode(token))
    .then(buffer => Array.from(new Uint8Array(buffer)).join("."));
  let seen = new Map<string, string>();
  let epoch: string | undefined;
  let closed = false;
  type Partition = { epoch: string; state?: State<T> };

  function check() {
    if (closed) throw new Error("Sync handle is closed");
    if (auth.token !== token || !auth.isValid) throw new Error("Reopen sync after signing in");
  }

  async function request(edit?: Edit<T>): Promise<{ status: number; text: string } | undefined> {
    for (let attempt = 0; attempt < 3; attempt++) {
      check();
      try {
        const response = await client.fetch(edit ? "PATCH" : "GET",
          edit ? path + "/records/" + encodeURIComponent(edit.base.id) : path, {
            signal: AbortSignal.timeout(15000), credentials: "omit", redirect: "error",
            headers: edit && {
              "Idempotency-Key": edit.key, "X-Sync-Scope": edit.scope,
              "X-Sync-Version": edit.base.version, "X-Sync-Window": edit.window,
            },
            body: edit && JSON.parse(edit.body),
          });
        // Fetch resolves at headers. Read the body inside the transport
        // retry boundary, but parse complete responses outside it.
        const status = response.status;
        if (status === 200) return { status, text: await response.text() };
        if ((status !== 429 && status < 500) || (!edit && attempt === 2)) {
          return { status, text: "" };
        }
        await response.body?.cancel();
      } catch (err) {
        if (!(err instanceof TypeError || err instanceof DOMException)) throw err;
      }
      if (attempt === 2) return;
      await new Promise(r => setTimeout(r, (100 + Math.random() * 100) * 2 ** attempt));
    }
  }

  type Change = (state: State<T>) => void;
  function run(change?: Change, local = false): Promise<SyncView<T>> {
    return locked<Partition, SyncView<T>>(key, async (partition, save) => {
      const session = await fingerprint;
      check();
      if (epoch && epoch !== partition?.epoch) throw new Error("Sync partition changed. Reopen sync");
      let generation = partition?.epoch ?? crypto.randomUUID();
      let state = partition?.state;
      if (partition) epoch = generation;
      const accessible = () => state && !state.suspended && state.session === session;
      async function checkpoint() {
        check();
        await save({ epoch: generation, state });
        epoch = generation;
        check();
      }
      function result() {
        check();
        if (!state || !accessible()) throw new Error("Sync requires a fresh snapshot");
        const displayed = view(state);
        seen = new Map(state.snapshot.rows.map(row => [row.id, row.version]));
        // A different tab can settle the draft before this tab reads again.
        for (const id of displayed.pending) seen.delete(id);
        return displayed;
      }
      async function pull(): Promise<boolean> {
        const response = await request();
        check();
        if (!response) {
          if (state && accessible()) {
            state.online = false;
            await checkpoint();
          }
          return false;
        }
        try {
          if (response.status !== 200) throw new Error("Sync pull failed: " + response.status);
          const snapshot = parseSnapshot<T>(response.text);
          check();
          state ??= { session, snapshot, online: true, suspended: false, edits: [] };
          if (state.session !== session || state.snapshot.scope !== snapshot.scope) {
            generation = crypto.randomUUID();
          }
          state.session = session;
          merge(state, snapshot);
        } catch (error) {
          if (state) {
            state.suspended = true;
            await checkpoint();
          }
          throw error;
        }
        await checkpoint();
        return true;
      }

      if (local) return result();
      if (change) {
        if (!state || !accessible()) throw new Error("Call sync() before editing");
        change(state);
        await checkpoint();
      } else if (!await pull()) return result();

      if (!state) throw new Error("No sync snapshot");
      let refresh = false;
      for (const edit of state.edits) {
        if (edit.status !== "queued" && edit.status !== "sending") continue;
        edit.status = "sending";
        await checkpoint();
        const response = await request(edit);
        check();
        if (!response) {
          state.online = false;
          await checkpoint();
          break;
        }
        if (response.status === 200) {
          const ack = JSON.parse(response.text);
          if (ack?.outcome !== "committed" && ack?.outcome !== "stale") {
            throw new Error("Invalid sync acknowledgement");
          }
          edit.status = ack.outcome;
        } else if (response.status === 401 || response.status === 403) {
          state.suspended = true;
          await checkpoint();
          throw new Error("Sign in again to resume sync");
        } else {
          edit.status = response.status === 410 ? "expired" : "rejected";
        }
        // An acknowledgement says nothing about the current visible row.
        // Hide cached data until a complete pull reconciles the outcome.
        state.suspended = true;
        await checkpoint();
        refresh = true;
        if (response.status !== 200) break;
      }
      if (refresh) await pull();
      return result();
    });
  }

  return {
    sync: () => run(),
    read: () => run(undefined, true),
    async update(id, patch) {
      const body = encodePatch(patch);
      const version = seen.get(id);
      return run(state => {
        if (!version || state.snapshot.rows.find(row => row.id === id)?.version !== version) {
          throw new Error("Read the latest record before editing");
        }
        queue(state, id, body);
      });
    },
    resolve(conflict, choice) {
      return run(state => {
        const current = view(state).conflicts.find(c => c.review === conflict.review);
        if (!current || current.id !== conflict.id) throw new Error("Review the latest conflict");
        const index = state.edits.findIndex(e => e.base.id === current.id);
        const [edit] = state.edits.splice(index, 1);
        if (choice === "reapply") {
          if (current.reason !== "stale") throw new Error("Review uncertain work before creating a new edit");
          queue(state, current.id, edit!.body);
        } else if (choice !== "discard") throw new Error("Invalid conflict resolution");
      });
    },
    clear: () => locked<Partition, void>(key, async (partition, save) => {
      const session = await fingerprint;
      check();
      if (partition?.state && (!epoch || partition.state.session !== session)) {
        throw new Error("Read or sync this session before clearing its edits");
      }
      if (epoch && epoch !== partition?.epoch) throw new Error("Sync partition changed. Reopen sync");
      await save({ epoch: crypto.randomUUID() });
      closed = true;
      seen.clear();
    }),
  };
}
