import { activeScope, isLocal, LOCAL, sameScope, scopeKey, type Identity } from "./libraryScope";
import { newestFirst, newID, type ItemPartKind } from "./data";

// The Web library keeps its own durable store in this origin's IndexedDB:
// manifests and original bytes commit in one transaction and are read back
// (with digest verification) before a save is reported. Nothing here is
// sent anywhere; pairing decides later which records sync to a service.

export interface LocalPart {
  id: string;
  kind: ItemPartKind;
  position: number;
  text?: string;
  url?: string;
  filename?: string;
  mime?: string;
  digest?: string;
  size?: number;
}
export interface LocalRecord {
  decisions?: import("./timeline").Decisions;
  id: string;
  source: string;
  captured_at: string;
  saved_at: string;
  parts: LocalPart[];
  manifest_hash: string;
  status: "local" | "queued" | "synced";
  operation_id?: string;
  scope_key?: string;
  clue_operation_id?: string;
  favorite?: boolean;
  clue?: string;
  tags?: string[];
  synced_version?: number;
  synced_scope?: string;
  updated_at: string;
}
export interface LocalPartInput {
  id?: string;
  kind: ItemPartKind;
  text?: string;
  url?: string;
  filename?: string;
  mime?: string;
  file?: Blob;
}

const DB_NAME = "jianxiang-web-library";

export class StoreError extends Error {}

function unavailable(): StoreError {
  return new StoreError("Could not open browser storage. Your item was not saved.");
}

let opening: Promise<IDBDatabase> | undefined;
export function openLocal(): Promise<IDBDatabase> {
  if (opening) return opening;
  if (typeof indexedDB === "undefined") return Promise.reject(unavailable());
  opening = new Promise((resolve, reject) => {
    const req = indexedDB.open(DB_NAME, 1);
    req.onupgradeneeded = () => {
      const db = req.result;
      if (!db.objectStoreNames.contains("items"))
        db.createObjectStore("items", { keyPath: "id" });
      if (!db.objectStoreNames.contains("blobs"))
        db.createObjectStore("blobs", { keyPath: "part" });
      if (!db.objectStoreNames.contains("meta"))
        db.createObjectStore("meta", { keyPath: "key" });
    };
    req.onsuccess = () => resolve(req.result);
    req.onerror = () => reject(unavailable());
    req.onblocked = () => reject(unavailable());
  });
  opening = opening.catch(() => {
    opening = undefined;
    throw unavailable();
  });
  return opening;
}

function req<T>(r: IDBRequest<T>): Promise<T> {
  return new Promise((resolve, reject) => {
    r.onsuccess = () => resolve(r.result);
    r.onerror = () =>
      reject(r.error instanceof StoreError ? r.error : unavailable());
  });
}
function done(tx: IDBTransaction): Promise<void> {
  return new Promise((resolve, reject) => {
    tx.oncomplete = () => resolve();
    tx.onerror = () => reject(unavailable());
    tx.onabort = () => reject(unavailable());
  });
}

export async function sha256(data: Blob | string): Promise<string> {
  const bytes =
    typeof data === "string"
      ? new TextEncoder().encode(data)
      : new Uint8Array(await data.arrayBuffer());
  const digest = await crypto.subtle.digest("SHA-256", bytes.slice().buffer);
  return [...new Uint8Array(digest)]
    .map((b) => b.toString(16).padStart(2, "0"))
    .join("");
}

export async function manifestHash(parts: LocalPart[]): Promise<string> {
  const rows = parts
    .map((p) => ({
      digest: p.digest ?? null,
      filename: p.filename ?? null,
      id: p.id,
      kind: p.kind,
      position: p.position,
      text: p.text ?? null,
      url: p.url ?? null,
    }))
    .sort((a, b) => a.position - b.position || a.id.localeCompare(b.id));
  return sha256(JSON.stringify(rows));
}

export async function saveLocalItem(input: {
  id?: string;
  source: string;
  captured_at: string;
  parts: LocalPartInput[];
  scope?: Identity;
  operation_id?: string;
  clue?: string;
}): Promise<LocalRecord> {
  if (!input.parts.length)
    throw new StoreError("This item is empty and was not saved.");
  const db = await openLocal();
  const id = input.id || newID();
  const scope = input.scope || activeScope();
  const previous = await rawItem(id);
  if (previous && !belongs(previous, scope)) throw new StoreError("This submission belongs to another library. Check your connection and try again.");
  const parts: LocalPart[] = [];
  for (const [position, src] of input.parts.entries()) {
    const part: LocalPart = {
      id: previous?.parts[position]?.id || src.id || newID(),
      kind: src.kind,
      position,
      text: src.text,
      url: src.url,
      filename: src.filename,
      mime: src.mime || src.file?.type || undefined,
    };
    if (src.file) {
      part.digest = await sha256(src.file);
      part.size = src.file.size;
    }
    parts.push(part);
  }
  const record: LocalRecord = {
    id,
    source: input.source,
    scope_key: scopeKey(scope), operation_id: previous?.operation_id || input.operation_id || newID(), clue: input.clue,
    clue_operation_id: previous?.clue_operation_id || (input.clue ? newID() : undefined),
    captured_at: input.captured_at,
    saved_at: new Date().toISOString(),
    parts,
    manifest_hash: await manifestHash(parts),
    status: "local",
    updated_at: new Date().toISOString(),
  };
  if (previous) {
    if (previous.manifest_hash !== record.manifest_hash || previous.source !== record.source ||
        previous.captured_at !== record.captured_at || previous.clue !== record.clue)
      throw new StoreError("An item with this ID already has different content. Check the saved item first.");
    await verify(previous);
    return previous;
  }
  // One transaction commits the manifest and every original together.
  const tx = db.transaction(["items", "blobs"], "readwrite");
  const committed = done(tx);
  try {
    tx.objectStore("items").add(record);
    for (const [position, src] of input.parts.entries()) {
      if (src.file) tx.objectStore("blobs").add({
        part:parts[position].id, item:id, digest:parts[position].digest, blob:src.file,
      });
    }
  } catch (error) {
    tx.abort();
    await committed.catch(()=>{});
    throw new StoreError("Could not write to browser storage. Your item was not saved.",{cause:error});
  }
  try {
    await committed;
  } catch (error) {
    if (tx.error?.name === "ConstraintError" && await rawItem(id)) return saveLocalItem({...input,id});
    throw new StoreError("Could not write to browser storage. Your item was not saved.", {cause:error});
  }
  await verify(record);
  return record;
}

interface StoredOriginal {
  part: string;
  item: string;
  digest: string;
  blob: Blob;
}

async function verify(record: LocalRecord): Promise<Map<string, Blob>> {
  const db = await openLocal();
  const tx = db.transaction(["items", "blobs"]);
  // IndexedDB may close the transaction as soon as pending requests finish.
  // Schedule every read before yielding to Web Crypto or a Blob read.
  const persisted = req<LocalRecord | undefined>(tx.objectStore("items").get(record.id));
  const files = record.parts.filter(part => part.digest);
  const originals = Promise.all(files.map(part =>
    req<StoredOriginal | undefined>(tx.objectStore("blobs").get(part.id))));
  const [stored, rows] = await Promise.all([persisted, originals]);
  if (!stored || stored.id !== record.id || stored.source !== record.source ||
      stored.captured_at !== record.captured_at || stored.manifest_hash !== record.manifest_hash ||
      (await manifestHash(stored.parts)) !== record.manifest_hash)
    throw new StoreError("Could not verify the local manifest. Keep a copy of your input and try again.");
  const verified = new Map<string, Blob>();
  for (const [index, part] of files.entries()) {
    const row = rows[index];
    if (!row || row.item !== record.id || row.part !== part.id ||
        row.digest !== part.digest || row.blob.size !== part.size ||
        (await sha256(row.blob)) !== part.digest)
      throw new StoreError("Could not verify the original. Keep a copy of your input and try again.");
    verified.set(part.id, row.blob);
  }
  return verified;
}

export async function localItems(scope=activeScope()): Promise<LocalRecord[]> {
  try {
    const db = await openLocal();
    const all = await req<LocalRecord[]>(
      db.transaction("items").objectStore("items").getAll(),
    );
    return all.filter(r => belongs(r,scope)).sort((a, b) => newestFirst(a.captured_at, b.captured_at) || b.id.localeCompare(a.id));
  } catch {
    return [];
  }
}

function belongs(record: LocalRecord, scope: Identity): boolean {
  if (record.scope_key) return record.scope_key === scopeKey(scope);
  // An older browser record may have only a library id. Require its original
  // scoped operation before making that private record visible in any library.
  for (const key of Object.keys(localStorage).filter(k=>k.startsWith("jx-operation/"))) {
    try {
      const row = JSON.parse(localStorage.getItem(key) || "null");
      if (row?.target?.id === record.id && row.scope) return sameScope(row.scope,scope);
    } catch { /* Keep unreadable legacy entries intact. */ }
  }
  return isLocal(scope) && record.status === "local" && !record.synced_scope;
}

async function rawItem(id: string): Promise<LocalRecord | undefined> {
  const db = await openLocal();
  return req<LocalRecord | undefined>(
    db.transaction("items").objectStore("items").get(id),
  );
}

export async function localItem(id: string, scope=activeScope()): Promise<LocalRecord | undefined> {
  const row = await rawItem(id);
  return row && belongs(row,scope) ? row : undefined;
}

export async function localBlob(
  part: string,
): Promise<{ blob: Blob; digest: string } | undefined> {
  const db = await openLocal();
  const row = await req<StoredOriginal | undefined>(db.transaction("blobs").objectStore("blobs").get(part));
  if (!row) return;
  const item = await localItem(row.item);
  const spec = item?.parts.find(p => p.id === part);
  if (!spec?.digest || spec.digest !== row.digest || spec.size !== row.blob.size ||
      (await sha256(row.blob)) !== spec.digest) return;
  return row;
}

// Content for a pending send: text/url ride on the manifest, files come back
// as Blobs with their digest re-verified.
export async function localContent(
  record: LocalRecord,
): Promise<(LocalPart & { file?: Blob })[]> {
  const originals = await verify(record);
  return record.parts.map(part => ({...part, file: originals.get(part.id)}));
}

async function updateRecord(id: string, scope: Identity, change: (record: LocalRecord) => void | false) {
  const db = await openLocal();
  const tx = db.transaction("items", "readwrite");
  const complete = done(tx);
  const store = tx.objectStore("items");
  const get = store.get(id);
  let authorized = false;
  get.onsuccess = () => {
    const record = get.result as LocalRecord | undefined;
    if (!record || !belongs(record,scope)) return;
    authorized = true;
    if (change(record) === false) return;
    record.updated_at = new Date().toISOString();
    store.put(record);
  };
  await complete;
  if (!authorized) throw new StoreError("This library cannot edit this local item.");
}

export async function setLocalMetadata(id:string, values:{clue:string;tags:string[]}) {
  if (!isLocal(activeScope())) throw new StoreError("Wait for this item to sync before organizing it.");
  const tags=[...new Set(values.tags.map(t=>t.trim()).filter(Boolean))];
  if (values.clue.length>2000 || tags.length>60 || tags.some(t=>t.length>80))
    throw new StoreError("Shorten the hint or tags and try again.");
  await updateRecord(id,activeScope(),record=>{
    record.clue=values.clue;
    record.tags=tags;
    record.clue_operation_id ||= newID();
  });
  window.dispatchEvent(new Event("jx-local-change"));
}

export async function setLocalFavorite(id: string, favorite: boolean) {
  await updateRecord(id, activeScope(), record => { record.favorite = favorite; });
  window.dispatchEvent(new Event("jx-local-change"));
}

export async function bindIndependent(id: string, scope: Identity) {
  if (isLocal(scope) || !sameScope(scope,activeScope())) throw new StoreError("Connect to the destination library first.");
  await updateRecord(id, LOCAL, record => {record.scope_key=scopeKey(scope);});
}

export async function markStatus(
  id: string, status: LocalRecord["status"],
  extra?: { synced_version?: number; synced_scope?: string }, scope=activeScope()
) {
  await updateRecord(id, scope, record => { record.status=status; Object.assign(record,extra); });
}

// Write decisions atomically alongside the local item without changing its
// manifest, attachment bytes, sync status, or outbound operation.
export async function saveDecision(id: string, revision: number, patch: import("./timeline").Change) {
  const scope = activeScope();
  if (!isLocal(scope)) throw new StoreError("Wait for this item to sync before organizing it.");
  if (patch.target && (patch.target.kind !== "items" || patch.target.id === id || !await localItem(patch.target.id, scope))) {
    throw new StoreError("Related item not found.");
  }
  let stale = false;
  await updateRecord(id, scope, row => {
    const old = row.decisions;
    if ((old?.revision || 0) !== revision || !sameScope(scope,activeScope())) {
      stale = true;
      return false;
    }
    const next = { ...old, revision:revision + 1 };
    if (patch.category !== undefined) next.category = patch.category || undefined;
    if (patch.target) {
      const targets = {...old?.targets};
      if (patch.target.action === "reset") delete targets[patch.target.id];
      else targets[patch.target.id] = patch.target.action;
      next.targets = targets;
    }
    row.decisions = next;
  });
  if (stale) throw new StoreError("This item changed. Check the latest version and try again.");
  window.dispatchEvent(new Event("jx-local-change"));
}
