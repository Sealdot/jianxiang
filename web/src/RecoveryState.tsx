import { createContext, useContext, useEffect, useState, type ReactNode } from "react";
import { api, ApiError, useResource } from "./data";
import { localQueue, recoverIndex, pendingAll, isLocal, LOCAL, type Identity, type Ref, type Table } from "./operations";

export type Conflict = {
  id: string;
  kind: Table;
  entity: string;
  base_version: number;
  current_version: number;
  deleted: boolean;
  current: Record<string, unknown>;
  local: Record<string, unknown>;
};
export type MergeDraft = {
  target: Ref;
  name?: string;
  fields: Record<string, string>;
  version?: number;
  pending?: {id: string; fields: Record<string, string>};
};
type Drafts = Record<string, MergeDraft>;
export const sameRecord = (a: {kind: string; id: string}, b: {kind: string; id: string}) => a.kind === b.kind && a.id === b.id;
export const conflictTarget = (c: Conflict): Ref => ({kind: c.kind, id: c.entity});
export const recoveryRoute = (target?: {kind: string; id: string}) => target ? "recovery/" + target.kind + "/" + target.id : "recovery";

export function readDrafts(key: string): Drafts {
  return key ? JSON.parse(localStorage.getItem(key) || "{}") : {};
}
export function storeDraft(key: string, id: string, draft?: MergeDraft) {
  if (!key) return;
  const entries = readDrafts(key);
  if (draft) entries[id] = draft;
  else delete entries[id];
  if (Object.keys(entries).length) localStorage.setItem(key, JSON.stringify(entries));
  else localStorage.removeItem(key);
  window.dispatchEvent(new Event("jx-local-change"));
}
export function hasUnsaved(draft: MergeDraft) {
  return Object.entries(draft.fields).some(([field, value]) => !draft.pending || draft.pending.fields[field] !== value);
}
export function acknowledgeDraft(key: string, id: string, op: string, version?: number) {
  const current = readDrafts(key)[id];
  if (!current || current.pending?.id !== op) return;
  const {pending, ...draft} = current;
  const fields = version === undefined ? draft.fields : Object.fromEntries(Object.entries(draft.fields)
    .filter(([field, value]) => pending.fields[field] !== value));
  storeDraft(key, id, Object.keys(fields).length ? {...draft, fields, version: version ?? draft.version} : undefined);
}

type RecoveryState = {
  identity?: Identity;
  conflicts?: Conflict[];
  error?: string;
  draftKey: string;
  drafts: Drafts;
  queue: ReturnType<typeof localQueue>;
  foreign: ReturnType<typeof pendingAll>;
  reload: () => void;
};
const Context = createContext<RecoveryState>({
  draftKey: "", drafts: {}, queue: [], foreign: [], reload: () => {},
});
export const useRecovery = () => useContext(Context);

export function RecoveryProvider({identity, children}: {
  identity?: Identity; revision: number; children: ReactNode;
}) {
  const [revision, setRevision] = useState(0);
  const [, updateLocal] = useState(0);
  const reload = () => setRevision(v => v + 1);
  const scope = identity && identity.libraryId + "/" + identity.serverInstanceId;
  const draftKey = scope ? "jx-conflict-drafts/" + scope : "";
  const conflicts = useResource<Conflict[]>(scope ? "/api/conflicts?library=" + encodeURIComponent(scope) : "", revision);
  useEffect(() => {
    const local = () => updateLocal(v => v + 1);
    const storage = (event: StorageEvent) => {
      if (!event.key || event.key === draftKey || event.key.startsWith("jx-operation/")) local();
      if (event.key?.startsWith("jx-operation/") && !event.newValue) reload();
    };
    const route = () => {
      if (/^#(?:recovery|settings|capture|thought|card)(?:\/|$)/.test(location.hash)) reload();
    };
    window.addEventListener("jx-local-change", local);
    window.addEventListener("jx-outbox", local);
    window.addEventListener("jx-conflicts", reload);
    window.addEventListener("storage", storage);
    window.addEventListener("hashchange", route);
    return () => {
      window.removeEventListener("jx-local-change", local);
      window.removeEventListener("jx-outbox", local);
      window.removeEventListener("jx-conflicts", reload);
      window.removeEventListener("storage", storage);
      window.removeEventListener("hashchange", route);
    };
  }, [draftKey]);
  useEffect(() => {
    let mounted=true;
    void recoverIndex(LOCAL).then(() => mounted && updateLocal(v=>v+1)).catch(()=>{});
    return ()=>{mounted=false;};
  },[scope]);
  const drafts = readDrafts(draftKey);
  const queue = localQueue(identity || LOCAL);
  // Saves queued under another identity (or while unpaired) stay foreign:
  // they appear here for an explicit merge, never silently re-bind.
  const foreign = pendingAll().filter(
    (row) => !!identity && !isLocal(identity) && isLocal(row.scope),
  );
  // A page can close while the server is acknowledging a saved operation.
  // Reconcile those receipts only when the durable queue no longer contains the request.
  const outstanding = JSON.stringify(Object.entries(drafts)
    .filter(([, d]) => d.pending && !queue.some(row => row.body.operationId === d.pending!.id))
    .map(([id, d]) => [id, d.pending!.id]));
  useEffect(() => {
    let active = true;
    const receipts: [string, string][] = JSON.parse(outstanding);
    for (const [id, op] of receipts) {
      api<{result: {version: number; conflict?: string}}>("/api/operations/" + op).then(reply => {
        if (active) acknowledgeDraft(draftKey, id, op, reply.result.conflict ? undefined : reply.result.version);
      }).catch(e => {
        if (active && e instanceof ApiError && e.status === 404) acknowledgeDraft(draftKey, id, op);
      });
    }
    return () => { active = false; };
  }, [outstanding, draftKey]);
  return <Context.Provider value={{
    identity, conflicts: conflicts.data, error: conflicts.error, draftKey,
    drafts, queue, foreign, reload,
  }}>{children}</Context.Provider>;
}
