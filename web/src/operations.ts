import {activeScope, LOCAL, sameScope, scopeKey, isLocal, type Identity} from "./libraryScope";
export {LOCAL, isLocal, type Identity} from "./libraryScope";
import { api, ApiError, json, newID, type ItemPartKind } from "./data";
import {
  localContent, localItems, bindIndependent, sha256, type LocalPartInput,
  localItem,
  markStatus,
  saveLocalItem,
  type LocalRecord,
} from "./localstore";
export type Table = "captures" | "cards" | "thoughts";
export interface Ref {
  kind: Table;
  id: string;
}
export interface ItemRef {
  kind: "items";
  id: string;
}
export const routeFor = (r: Ref) =>
  ({ captures: "capture", cards: "card", thoughts: "thought" })[r.kind] +
  "/" +
  r.id;
export interface ItemPartDraft {
  id: string;
  kind: ItemPartKind;
  position: number;
  digest?: string;
  staged?: boolean;
}
interface Pending {
  scope: Identity;
  target: Ref | ItemRef;
  name?: string;
  body: {
    operationId: string;
    baseVersion: number;
    changes?: object;
    resolves?: string;
    item?: { source: string; captured_at: string; manifestHash?: string; parts: ItemPartDraft[] };
  };
  blocked?: string;
  attempts?: number;
  nextAt?: number;
}
const prefix = "jx-operation/";
const entry = (id: string) => prefix + id;
function pending(): Pending[] {
  const rows: Pending[]=[];
  for (const key of Object.keys(localStorage).filter(k=>k.startsWith(prefix))) {
    try {
      const row=JSON.parse(localStorage.getItem(key) || "null");
      if (row?.scope && row.body?.operationId && row.target?.id) rows.push(row);
    } catch { /* Keep foreign or unreadable legacy content byte-for-byte. */ }
  }
  return rows;
}
export const same = sameScope;
function scoped(scope: Identity) {
  return pending()
    .filter((p) => same(scope, p.scope))
    .sort((a, b) => a.body.baseVersion - b.body.baseVersion);
}
export async function resend(scope: Identity, force = true) {
  const blocked = new Set<string>();
  for (const item of scoped(scope)) {
    if (blocked.has(item.target.id)) continue;
    if (item.blocked || (!force && (item.nextAt ?? 0) > Date.now())) {
      blocked.add(item.target.id);
      continue;
    }
    try {
      await transmit(item);
    } catch (e) {
      blocked.add(item.target.id);
      if (e instanceof ApiError && e.status === 401) return false;
    }
  }
  return true;
}
export function watchOutbox(scope: Identity, refresh: () => void) {
  let active = true,
    waitingAuth = false,
    running = false;
  let timer: number | undefined;
  function schedule() {
    window.clearTimeout(timer);
    if (!active || waitingAuth || running || !navigator.onLine) return;
    const first = new Map<string, Pending>();
    for (const row of scoped(scope))
      if (!first.has(row.target.id)) first.set(row.target.id, row);
    const dates = [...first.values()]
      .filter((r) => !r.blocked)
      .map((r) => r.nextAt ?? 0);
    if (dates.length)
      timer = window.setTimeout(
        flush,
        Math.max(120, Math.min(...dates) - Date.now()),
      );
  }
  async function flush() {
    if (!active || running) return;
    running = true;
    try {
      waitingAuth = !(await resend(scope, false));
      if (active) refresh();
    } finally {
      running = false;
      schedule();
    }
  }
  const resume = () => {
    waitingAuth = false;
    schedule();
  };
  window.addEventListener("online", resume);
  window.addEventListener("jx-paired", resume);
  window.addEventListener("jx-outbox", schedule);
  window.addEventListener("storage", schedule);
  void recoverIndex(scope).then(schedule).catch(() => {});
  schedule();
  return () => {
    active = false;
    window.clearTimeout(timer);
    window.removeEventListener("online", resume);
    window.removeEventListener("jx-paired", resume);
    window.removeEventListener("jx-outbox", schedule);
    window.removeEventListener("storage", schedule);
  };
}
type MutationReceipt = { version: number; operationId: string };
const sending = new Map<string, Promise<MutationReceipt>>();
function transmit(item: Pending) {
  const key = item.body.operationId;
  const existing = sending.get(key);
  if (existing) return existing;
  async function sendCurrent() {
    const raw=localStorage.getItem(entry(key));
    if (!raw) return {operationId:key,version:item.body.baseVersion};
    const current: Pending=JSON.parse(raw);
    if (!same(current.scope,item.scope) || !same(current.scope,activeScope()))
      throw new ApiError(409,"Your device switched libraries. Pending items are still in the original library.");
    return sendOne(current);
  }
  const task=navigator.locks?.request ? navigator.locks.request("jx-send/"+key,sendCurrent) : sendCurrent();
  const send = task.finally(() => {
    sending.delete(key);
    window.dispatchEvent(new Event("jx-outbox"));
  });
  sending.set(key, send);
  return send;
}
function persist(item: Pending) {
  localStorage.setItem(
    entry(item.body.operationId),
    JSON.stringify(item),
  );
}
function defer(item: Pending, e: unknown) {
  if (navigator.onLine) item.attempts = (item.attempts ?? 0) + 1;
  const delays = [1000, 3000, 10000, 30000, 120000];
  const delay = delays[Math.min((item.attempts || 1) - 1, delays.length - 1)];
  item.nextAt = Math.max(
    Date.now() + delay,
    e instanceof ApiError ? Math.min(Date.now() + 300000, e.retryAt) : 0,
  );
  if ((item.attempts ?? 0) >= 5) {
    item.nextAt = Math.max(item.nextAt, Date.now() + 300000);
    item.attempts = 0;
  }
  persist(item);
}
// Queue entries saved while this origin's own library is unpaired stay under
// this identity. They never bind themselves to a different library; pairing
// only changes which scope resend() is asked to flush, and a user action
// (adopt) re-scopes an entry explicitly.
// Original bytes now live in IndexedDB and survive eviction of the old page-only draft.
export function evictItemDraft(_op: string) {}
export function scopeHeaders(scope: Identity) {
  return {
    "X-JX-Library": scope.libraryId,
    "X-JX-Instance": scope.serverInstanceId,
  };
}
type CommitReply = MutationReceipt & {
  id: string; item?: string; manifest_hash?: string; libraryId?: string; serverInstanceId?: string;
  conflict?: string; detail?: string; saved_clue?: string; saved_tags?:string[]; saved_favorite?:boolean;
};
function confirmed(item: Pending, reply: CommitReply, expected: string) {
  return reply.id === item.target.id && reply.operationId === item.body.operationId &&
    reply.libraryId === item.scope.libraryId && reply.serverInstanceId === item.scope.serverInstanceId &&
    Number.isInteger(reply.version) && reply.version > 0 && !!expected && reply.manifest_hash === expected;
}
function rejectReceipt(): never {
  throw new ApiError(422,"The receipt does not match the local manifest or library. Local content and pending operations have been kept.");
}
async function sendItem(item: Pending): Promise<MutationReceipt> {
  const op = item.body.operationId, key = item.target.id;
  const held = item.body.item!;
  if (isLocal(item.scope)) return {id:key, version:0, operationId:op, local:true} as ItemReceipt;
  if (!same(activeScope(),item.scope)) throw new ApiError(409,"The library changed. Pending items have been kept.");
  const headers = scopeHeaders(item.scope);
  try {
    const record = await localItem(key,item.scope) || await recoverLegacy(item);
    if (!record || !record.manifest_hash)
      throw new ApiError(422,"This older operation only includes part IDs. The originals are unverified. The queue is intact. Check the items on the original device or server.");
    const content = await localContent(record);
    const expected = record.manifest_hash;
    if (held.manifestHash && held.manifestHash !== expected) rejectReceipt();
    if (held.parts.length !== content.length || held.parts.some((p,i) =>
      p.id !== content[i].id || p.kind !== content[i].kind || p.position !== content[i].position)) rejectReceipt();
    let value: CommitReply | undefined;
    try {
      const done = await api<{id:string;kind:string;entity:string;libraryId:string;serverInstanceId:string;result:CommitReply}>(
        "/api/operations/"+op,{headers});
      if (done.id!==op || done.kind!=="items" || done.entity!==key ||
          done.libraryId!==item.scope.libraryId || done.serverInstanceId!==item.scope.serverInstanceId) rejectReceipt();
      if (done.result?.conflict) throw new ApiError(409,done.result.detail || "Submission conflict. Open Sync & recovery to resolve it.");
      value = done.result;
      if (!value || !confirmed(item,value,expected)) rejectReceipt();
    } catch (error) {
      if (!(error instanceof ApiError) || error.status !== 404) throw error;
    }
    if (!value) {
      for (const part of content) {
        if (!same(activeScope(),item.scope)) throw new ApiError(409,"The library changed.");
        const query = new URLSearchParams({kind:part.kind,position:String(part.position)});
        if (part.filename) query.set("filename",part.filename);
        if (part.url) query.set("url",part.url);
        const data = part.kind==="text" ? part.text : part.file;
        const type = part.kind==="text" ? "text/plain;charset=utf-8" : part.mime;
        const staged = await api<{item_id:string;part_id:string;kind:string;position:number;digest?:string;text?:string;url?:string;filename?:string}>(
          "/api/items/"+key+"/parts/"+part.id+"?"+query,
          {method:"PUT", headers:{...headers,...(type?{"Content-Type":type}:{})},body:data});
        if (staged.item_id!==key || staged.part_id!==part.id || staged.kind!==part.kind ||
            staged.position!==part.position || (staged.digest??null)!==(part.digest??null) ||
            (staged.text??null)!==(part.text??null) || (staged.url??null)!==(part.url??null) ||
            (staged.filename??null)!==(part.filename??null)) rejectReceipt();
      }
      const manifest=content.map(({id,kind,position,text,url,digest,filename})=>({id,kind,position,text,url,digest,filename}));
      value=await api<CommitReply>("/api/items/"+key+"/commits",{
        ...json("POST",{operationId:op,baseVersion:item.body.baseVersion,source:record.source,captured_at:record.captured_at,clue:record.clue,tags:record.tags,favorite:record.favorite || undefined,manifest}),
        headers:{...headers,"Content-Type":"application/json"}});
      if (!confirmed(item,value,expected)) rejectReceipt();
    }
    if (record.favorite && value.saved_favorite !== true) {
      const star = await api<{id:string; favorite:boolean}>("/api/favorites/items/"+key,{headers});
      if (star.id!==key || !star.favorite)
        throw new ApiError(422,"Original received. This older receipt did not confirm the star. Check the item in this library and try again.");
    }
    const metadata: {clue?:string;tags?:string[]}={};
    if (record.clue !== undefined && value.saved_clue !== record.clue) metadata.clue=record.clue;
    if (record.tags && JSON.stringify(value.saved_tags)!==JSON.stringify(record.tags)) metadata.tags=record.tags;
    if (record.clue_operation_id && Object.keys(metadata).length) {
      const annotation: Pending={scope:item.scope,target:item.target,body:{
        operationId:record.clue_operation_id,baseVersion:value.version,changes:metadata}};
      if (!localStorage.getItem(entry(annotation.body.operationId))) persist(annotation);
    }
    await markStatus(key,"synced",{synced_version:value.version,synced_scope:scopeKey(item.scope)},item.scope);
    localStorage.removeItem(entry(op));
    window.dispatchEvent(new Event("jx-local-change"));
    return value;
  } catch (error) {
    if (error instanceof ApiError && [400,403,404,409,410,413,415,422].includes(error.status)) {
      item.blocked=error.message;
      persist(item);
    } else if (!(error instanceof ApiError) || error.status!==401) defer(item,error);
    throw error;
  }
}
async function recoverLegacy(item: Pending): Promise<LocalRecord | undefined> {
  const draft=item.body.item;
  if (!draft || !same(item.scope,activeScope())) return;
  const parts: LocalPartInput[]=[];
  for (const raw of draft.parts) {
    const p=raw as ItemPartDraft & {text?:string;url?:string;data?:string;filename?:string;mime?:string};
    if (p.kind==="text" && typeof p.text==="string") parts.push({id:p.id,kind:p.kind,text:p.text});
    else if (p.kind==="link" && typeof p.url==="string") parts.push({id:p.id,kind:p.kind,url:p.url});
    else if (typeof p.data==="string" && p.data.length) {
      const encoded=p.data.includes(",") ? p.data.slice(p.data.indexOf(",")+1) : p.data;
      const bytes=Uint8Array.from(atob(encoded),c=>c.charCodeAt(0));
      const blob=new Blob([bytes],{type:p.mime});
      if (p.digest && (await sha256(blob))!==p.digest) throw new ApiError(422,"The checksum for an older queued file did not match. The original content has been kept.");
      parts.push({id:p.id,kind:p.kind,filename:p.filename,mime:p.mime,file:blob});
    } else return;
  }
  if (!parts.length) return;
  return saveLocalItem({id:item.target.id,operation_id:item.body.operationId,scope:item.scope,
    source:draft.source,captured_at:draft.captured_at,parts});
}

async function sendOne(item: Pending) {
  if (item.body.item) return sendItem(item);
  const options = json("POST", item.body);
  options.headers = {
    ...options.headers,
    "X-JX-Library": item.scope.libraryId,
    "X-JX-Instance": item.scope.serverInstanceId,
  };
  try {
    const value = await api<MutationReceipt>(
      item.target.kind === "items"
        ? "/api/items/" + item.target.id + "/operations"
        : "/api/items/" + item.target.kind + "/" + item.target.id + "/operations",
      options,
    );
    const receipt = value as MutationReceipt & {id:string;libraryId:string;serverInstanceId:string};
    if (value.operationId !== item.body.operationId || receipt.id !== item.target.id ||
        receipt.libraryId !== item.scope.libraryId || receipt.serverInstanceId !== item.scope.serverInstanceId ||
        !Number.isInteger(value.version) || value.version<item.body.baseVersion) {
      item.blocked = "The server receipt does not match the local record. Review it in Sync & recovery to confirm.";
      persist(item);
      throw new ApiError(422,item.blocked);
    }
    localStorage.removeItem(entry(item.body.operationId));
    if (item.body.resolves) window.dispatchEvent(new Event("jx-conflicts"));
    return value;
  } catch (e) {
    if (e instanceof ApiError && e.status === 409) {
      window.dispatchEvent(new Event("jx-conflicts"));
      if (e.message.toLowerCase().includes("both versions"))
        localStorage.removeItem(entry(item.body.operationId));
      else {
        item.blocked = e.message;
        persist(item);
      }
    } else if (
      e instanceof ApiError &&
      [400, 403, 404, 410, 413, 415, 422].includes(e.status)
    ) {
      item.blocked = e.message;
      persist(item);
    } else if (!(e instanceof ApiError) || e.status !== 401) {
      defer(item, e);
    }
    if (e instanceof TypeError)
      throw new Error("Changes saved locally. Sync will resume when the connection returns.");
    throw e;
  }
}
export async function mutate(
  target: Ref | ItemRef,
  baseVersion: number,
  changes: object,
  resolves?: string,
  options?: {name?: string; onQueued?: (operationId: string) => void},
) {
  const scope: Identity = isLocal(activeScope()) ? await api("/api/health") : activeScope();
  const old = pending().find(
    (p) =>
      same(scope, p.scope) &&
      p.target.kind === target.kind &&
      p.target.id === target.id &&
      p.body.baseVersion === baseVersion &&
      JSON.stringify(p.body.changes) === JSON.stringify(changes) &&
      p.body.resolves === resolves,
  );
  const item: Pending = old ?? {
    scope,
    target,
    name: options?.name?.slice(0, 160),
    body: { operationId: newID(), baseVersion, changes, resolves },
  };
  localStorage.setItem(entry(item.body.operationId), JSON.stringify(item));
  options?.onQueued?.(item.body.operationId);
  window.dispatchEvent(new Event("jx-local-change"));
  return transmit(item);
}
export interface NewItemPart {
  kind: ItemPartKind;
  text?: string;
  url?: string;
  filename?: string;
  file?: Blob;
  mime?: string;
}
export interface ItemReceipt extends MutationReceipt {
  id: string;
  local?: boolean;
}
function queuedRecord(record: LocalRecord, scope: Identity): Pending {
  return {scope,target:{kind:"items",id:record.id},body:{
    operationId:record.operation_id!,baseVersion:0,item:{source:record.source,captured_at:record.captured_at,
      manifestHash:record.manifest_hash,parts:record.parts.map(({id,kind,position,digest})=>({id,kind,position,digest}))}}};
}

// A browser can close after the IndexedDB write but before updating its lightweight queue index.
export async function recoverIndex(scope: Identity) {
  for (const record of await localItems(scope)) {
    if (record.status==="synced" || !record.operation_id) continue;
    const prior=localStorage.getItem(entry(record.operation_id));
    if (prior) {
      let existing: Pending;
      try { existing=JSON.parse(prior); } catch { continue; }
      if (same(scope,existing.scope) || !isLocal(existing.scope)) continue;
    }
    persist(queuedRecord(record,scope));
  }
}
export async function saveItem(input: {
  id?: string; source: string; captured_at: string; parts: NewItemPart[]; name?: string; clue?: string;
}): Promise<ItemReceipt> {
  const scope = activeScope();
  const record = await saveLocalItem({...input,scope});
  if (record.status==="synced" && record.operation_id)
    return {id:record.id,operationId:record.operation_id,version:record.synced_version || 1,local:true};
  const op = record.operation_id!;
  try {
    if (!localStorage.getItem(entry(op))) persist(queuedRecord(record,scope));
  } catch { /* The durable row includes its operation id. recoverIndex will retry. */ }
  window.dispatchEvent(new Event("jx-local-change"));
  window.dispatchEvent(new Event("jx-outbox"));
  return {id:record.id,version:0,operationId:op,local:true};
}
export async function adopt(op: string, scope: Identity): Promise<MutationReceipt | undefined> {
  if (isLocal(scope) || !same(scope,activeScope())) throw new Error("Connect to the destination library first.");
  const raw = localStorage.getItem(entry(op));
  if (!raw) return;
  const item: Pending=JSON.parse(raw);
  if (!isLocal(item.scope) || !item.body.item || item.target.kind!=="items")
    throw new Error("Only selected items from a separate local library can be imported.");
  const original=await localItem(item.target.id,LOCAL);
  if (!original) throw new Error("This device only has an operation record awaiting verification.");
  await localContent(original);
  await bindIndependent(item.target.id,scope);
  item.scope=scope;
  delete item.blocked;
  persist(item);
  window.dispatchEvent(new Event("jx-local-change"));
  return transmit(item);
}
export async function retryOperation(op:string, scope:Identity) {
  const row=scoped(scope).find(p=>p.body.operationId===op);
  if (!row || !same(scope,activeScope()) || isLocal(scope)) throw new Error("Connect to the library where this operation started.");
  delete row.blocked;
  delete row.nextAt;
  persist(row);
  return transmit(row);
}
export function pendingAll(): Pending[] {
  return pending().filter(row => same(activeScope(),row.scope) || isLocal(row.scope));
}

export const localQueue = (scope?: Identity) =>
  scope ? pending().filter((p) => same(p.scope, scope)) : [];
export async function downloadExport(items: Ref[], previewHash?: string) {
  const r = await fetch("/api/export", json("POST", { items, previewHash }));
  if (!r.ok) {
    const detail = (await r.json().catch(() => ({}))).detail;
    throw new Error(typeof detail === "string" ? detail : "Export failed. Check the original files and device authorization.");
  }
  return { url: URL.createObjectURL(await r.blob()), omittedDrafts: Number(r.headers.get("X-JX-Omitted-Drafts")) || 0 };
}
