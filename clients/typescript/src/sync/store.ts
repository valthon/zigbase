// Web Locks serialize complete operations across tabs. Never keep an IndexedDB
// transaction alive over a network await. Each checkpoint is one atomic put.
export async function locked<T, R>(
  key: string,
  run: (value: T | undefined, save: (next?: T) => Promise<void>) => Promise<R>,
): Promise<R> {
  return navigator.locks.request("zigbase.sync:" + key, async () => {
    const db = await new Promise<IDBDatabase>((resolve, reject) => {
      const open = indexedDB.open("zigbase.sync.v1", 1);
      open.onupgradeneeded = () => open.result.createObjectStore("collections");
      open.onerror = () => reject(open.error);
      open.onsuccess = () => resolve(open.result);
    });
    try {
      const value = await new Promise<T | undefined>((resolve, reject) => {
        const read = db.transaction("collections").objectStore("collections").get(key);
        read.onsuccess = () => resolve(read.result);
        read.onerror = () => reject(read.error);
      });
      return await run(value, (next) => new Promise<void>((resolve, reject) => {
        const tx = db.transaction("collections", "readwrite", { durability: "strict" });
        tx.oncomplete = () => resolve();
        tx.onabort = () => reject(tx.error ?? new Error("Sync storage aborted"));
        const store = tx.objectStore("collections");
        if (next === undefined) store.delete(key);
        else store.put(next, key);
      }));
    } finally {
      db.close();
    }
  });
}
