import {localItem, localContent} from "./localstore";
import { useEffect, useRef, useState } from "react";
import { CheckCircle2, ChevronRight, CloudUpload, PencilLine, Split } from "lucide-react";
import { api, readings, purchases, recordTags, useResource } from "./data";
import { ErrorLine, useSubmit } from "./Forms";
import { adopt, isLocal, LOCAL, mutate, retryOperation, resend, routeFor, type ItemRef, type Ref } from "./operations";
import {
  acknowledgeDraft, conflictTarget, hasUnsaved, readDrafts, recoveryRoute, sameRecord, storeDraft,
  useRecovery, type Conflict, type MergeDraft,
} from "./RecoveryState";
import "./Recovery.css";
export { RecoveryProvider } from "./RecoveryState";

const fields: Record<string, string> = {
  clue: "Personal hint", annotation: "Manual correction", edited_text: "Personal revision", title: "Title",
  caption: "Saved title", tags: "Tags", reading: "Reading status", purchase: "Purchase status",
  deleted: "Deletion status", card_id: "Linked book", capture_id: "Linked item",
};
const editable = new Set(["clue", "annotation", "edited_text", "title", "caption"]);
const kindNames: Record<string, string> = {captures: "Saved item", thoughts: "Thought", cards: "Card", items: "Item"};

function useEntries(target?: {kind: string; id: string}) {
  const state = useRecovery();
  const conflicts = (state.conflicts || []).filter(c => !target || sameRecord(target, conflictTarget(c)));
  const drafts = Object.entries(state.drafts).filter(([,d]) => !target || sameRecord(target, d.target));
  const queue = state.queue.filter(row => !target || sameRecord(row.target, target));
  const foreign = target ? [] : state.foreign;
  return {state, conflicts, drafts, queue, foreign};
}

export function RecoveryLink({target}: {target?: Ref | ItemRef}) {
  const {state, conflicts, drafts, queue} = useEntries(target);
  if (!state.identity || isLocal(state.identity)) return null;
  const dirty = drafts.filter(([, d]) => hasUnsaved(d)).length;
  const label = conflicts.length ? conflicts.length + (conflicts.length === 1 ? " conflict" : " conflicts") : queue.length ? queue.length + " pending sync"
    : state.error ? "Check sync status" : state.conflicts ? "Synced" : "Check sync status";
  const Icon = conflicts.length ? Split : queue.length ? CloudUpload : dirty ? PencilLine : CheckCircle2;
  return <a href={"#" + recoveryRoute(target)}
    className={"recovery-link" + (conflicts.length || dirty ? " needs-attention" : "")}
    aria-label={(target ? "View sync and recovery for this item" : "View sync and recovery for the library") + ", " + label +
      (dirty ? ", " + dirty + (dirty === 1 ? " unsaved edit" : " unsaved edits") : "")}>
    <Icon size={16} aria-hidden="true"/>
    <span>{label}{dirty > 0 && <small>{dirty} unsaved</small>}</span>
    <ChevronRight size={14} aria-hidden="true"/>
  </a>;
}

type ItemInfo = {
  title?: string; caption?: string; text?: string; candidate?: string; filename?: string;
  url?: string; original_text?: string; edited_text?: string;
};
export function displayName(item?: ItemInfo) {
  return item && (item.title || item.caption || item.text || item.candidate || item.filename || item.url || item.original_text);
}
function useName(target: {kind: string; id: string}, revision: number, deleted = false) {
  const item = useResource<ItemInfo>(deleted ? "" : "/api/items/" + target.kind + "/" + target.id, revision);
  const trash = useResource<(Ref & {label: string})[]>(deleted ? "/api/trash" : "", revision);
  return displayName(item.data) || trash.data?.find(row => sameRecord(row, target))?.label;
}

function Value({field, value}: {field: string; value: unknown}) {
  const relation = field === "card_id" ? "cards" : field === "capture_id" ? "captures" : "";
  const related = useResource<ItemInfo>(relation && typeof value === "string" && value
    ? "/api/items/" + relation + "/" + value : "", 0);
  if (value === null || value === undefined || value === "") return <>Empty</>;
  if (relation) return <>{displayName(related.data) || (field === "card_id" ? "Linked book" : "Linked item")}</>;
  if (field === "reading") return <>{readings[String(value)] || "Not set"}</>;
  if (field === "purchase") return <>{purchases[String(value)] || "Not set"}</>;
  if (field === "deleted") return <>{value ? "Moved to Recently deleted" : "Keep item"}</>;
  if (field === "tags") {
    const tags = recordTags(value);
    return <>{Array.isArray(tags) && tags.length ? tags.join(", ") : "No tags"}</>;
  }
  return <>{String(value)}</>;
}

type Message = {target: Ref; name: string; text: string};
function RecoveryRecord({id, target, conflict, draft, message, complete, refresh}: {
  id: string; target: Ref; conflict?: Conflict; draft?: MergeDraft; message?: Message;
  complete: (id: string, msg: Message) => void; refresh: () => void;
}) {
  const {draftKey, reload} = useRecovery();
  const name = useName(target, conflict?.current_version ?? draft?.version ?? 0, conflict?.deleted)
    || draft?.name || message?.name || kindNames[target.kind];
  const submit = useSubmit();
  const keys = Object.keys(conflict?.local || draft?.fields || {});
  const followup = !conflict && Boolean(draft);
  const update = (field: string, value: string) => {
    const current = readDrafts(draftKey)[id];
    storeDraft(draftKey, id, {...current, target, name, fields: {...current?.fields, [field]: value}});
  };
  async function save(choice: "local" | "remote" | "merge" | "follow") {
    const submitted = readDrafts(draftKey)[id];
    let version: number;
    let changes: Record<string, unknown>;
    if (choice === "follow" && submitted) {
      if (submitted.version !== undefined) version = submitted.version;
      else {
        const prior = await api<{resolved: string}>("/api/operations/" + id);
        const receipt = await api<{result: {version: number}}>("/api/operations/" + prior.resolved);
        version = receipt.result.version;
      }
      changes = submitted.fields;
    } else if (conflict) {
      version = conflict.current_version;
      changes = {...(choice === "remote" ? conflict.current : conflict.local)};
      if (choice === "merge") Object.assign(changes, submitted?.fields);
      if (choice !== "remote" && conflict.deleted && !("deleted" in changes)) changes.deleted = 0;
      if (typeof changes.tags === "string") changes.tags = JSON.parse(changes.tags);
    } else return;
    const receipt = await mutate(target, version, changes, choice === "follow" ? undefined : id, {name, onQueued: op => {
      const current = readDrafts(draftKey)[id];
      storeDraft(draftKey, id, {...current, target, name, fields: current?.fields || {},
        pending: {id:op, fields: submitted?.fields || {}}});
    }});
    acknowledgeDraft(draftKey, id, receipt.operationId, receipt.version);
    complete(id, {target, name, text: choice === "follow" ? "Additional edits saved and synced." : "Conflict resolved and changes synced."});
    reload();
    refresh();
  }
  return <article className="recovery-record" aria-label={name}>
    <div className="recovery-record-head">
      <div><p className="recovery-kind">{kindNames[target.kind]}</p><h3>{name}</h3></div>
      {!conflict?.deleted && <a href={"#" + routeFor(target)}>View item</a>}
    </div>
    <p className="recovery-notice" role="status">{draft?.pending ? "Changes queued. Check them after syncing." : followup
      ? "Previous merge saved. Your later edits are still here."
      : conflict ? "Resolve this conflict" : message?.text}</p>
    <div className="recovery-fields">
      {keys.map(field => <div className="recovery-field" key={field}>
        <h4>{fields[field] || "Item field"}</h4>
        {conflict && <div className="recovery-values">
          <p><strong>Local changes</strong><Value field={field} value={conflict.local[field]}/></p>
          <p><strong>Current item</strong><Value field={field} value={conflict.current[field]}/></p>
        </div>}
        {editable.has(field) && <label className="recovery-editor">
          <span>{followup ? "Continue editing" : "Merged text"} · {fields[field]}</span>
          <textarea value={draft?.fields[field] ?? String(conflict?.local[field] ?? "")}
            onChange={e => update(field, e.target.value)}/>
        </label>}
      </div>)}
    </div>
    {conflict && <div className="recovery-actions">
      {keys.some(k => editable.has(k)) && <button className="primary" disabled={submit.busy || !!draft?.pending}
        onClick={() => void submit.run(() => save("merge"))}>Use merged text</button>}
      <button disabled={submit.busy || !!draft?.pending} onClick={() => void submit.run(() => save("local"))}>
        {conflict.deleted ? "Restore and keep local" : "Keep local"}</button>
      <button disabled={submit.busy || !!draft?.pending} onClick={() => void submit.run(() => save("remote"))}>Keep remote</button>
    </div>}
    {followup && <div className="recovery-actions">
      <button className="primary" disabled={submit.busy || !!draft?.pending} onClick={() => void submit.run(() => save("follow"))}>Save additional edits</button>
      <button disabled={submit.busy || !!draft?.pending} onClick={() => {
        storeDraft(draftKey, id);
        complete(id, {target, name, text: "Additional edits discarded. Synced content is unchanged."});
      }}>Discard additional edits</button>
    </div>}
    <ErrorLine message={submit.error}/>
    {conflict && <details className="recovery-technical"><summary>Technical details</summary>
      <p>Item ID {target.id}</p><p>Conflict ID {id}</p>
      <p>Local edits started from v{conflict.base_version}, current v{conflict.current_version}</p>
    </details>}
  </article>;
}

function QueuedRecord({row}: {row: ReturnType<typeof useRecovery>["queue"][number]}) {
  const name = useName(row.target, 0) || row.name || kindNames[row.target.kind];
  const retry=useSubmit();
  const isCommit = Boolean(row.body.item);
  const [verified,setVerified]=useState(false);
  useEffect(()=>{
    let current=true;
    setVerified(false);
    if (isCommit) localItem(row.target.id,row.scope).then(record=>record && localContent(record))
      .then(parts=>current && setVerified(Boolean(parts?.length))).catch(()=>{});
    return ()=>{current=false;};
  },[row.target.id,row.body.operationId,isCommit]);
  return <div className="recovery-queued">
    <strong>{name}</strong><p>{row.blocked ? "Check required · " + row.blocked :
      isCommit ? (verified ? "Local copy verified. Waiting to sync." : "Submission queued. The original still needs verification.") :
        "Changes saved locally. Sync will resume when the connection returns."}</p>
    {row.blocked && !isLocal(row.scope) && <button disabled={retry.busy} onClick={()=>void retry.run(async()=>{await retryOperation(row.body.operationId,row.scope)})}>Check and retry</button>}
    <ErrorLine message={retry.error} />
    <details className="recovery-technical"><summary>Technical details</summary>
      <p>{isCommit ? "Item ID " + row.target.id : "Operation ID " + row.body.operationId}</p></details>
  </div>;
}

function ForeignRecord({row, refresh}: {
  row: ReturnType<typeof useRecovery>["foreign"][number]; refresh: () => void;
}) {
  const {identity, reload} = useRecovery();
  const submit = useSubmit();
  const name = row.name || kindNames[row.target.kind];
  const [complete,setComplete]=useState(false);
  useEffect(()=>{
    let current=true;
    void localItem(row.target.id,LOCAL).then(record=>record && localContent(record))
      .then(parts=>current && setComplete(Boolean(parts?.length))).catch(()=>{});
    return ()=>{current=false;};
  },[row.target.id,row.body.operationId]);
  const from = isLocal(row.scope) ? "Saved before pairing" : "Saved to another library";
  return <div className="recovery-queued">
    <strong>{name}</strong>
    <p>{complete ? from+". Original verified locally. Confirm to add it to this library." : "Local content is unverified. The operation record is still available."}</p>
    {identity && !isLocal(identity) && complete && (
      <div className="recovery-actions">
        <button className="primary" disabled={submit.busy}
          onClick={() => void submit.run(async () => {
            await adopt(row.body.operationId, identity);
            reload(); refresh();
          })}>Sync to this library</button>
      </div>
    )}
    <ErrorLine message={submit.error} />
    <details className="recovery-technical"><summary>Technical details</summary>
      <p>Operation ID {row.body.operationId}</p>
      <p>Library {row.scope.libraryId}</p></details>
  </div>;
}

function ScopeName({target}: {target: Ref}) {
  const name = useName(target, 0);
  return name ? <p className="recovery-scope-name">{name}</p> : null;
}

export function RecoveryPanel({target, refresh, embedded = false}: {
  target?: Ref; refresh: () => void; embedded?: boolean;
}) {
  const {state, conflicts, drafts, queue, foreign} = useEntries(target);
  const [messages, setMessages] = useState<Record<string, Message>>({});
  const heading = useRef<HTMLHeadingElement>(null);
  const submit = useSubmit();
  const records = new Map<string, Ref>();
  for (const c of conflicts) records.set(c.id, conflictTarget(c));
  for (const [id, d] of drafts) records.set(id, d.target);
  for (const [id, m] of Object.entries(messages)) if (!target || sameRecord(target, m.target)) records.set(id, m.target);
  useEffect(() => { if (!embedded) heading.current?.focus({preventScroll:true}); }, [embedded, target?.id, target?.kind]);
  useEffect(() => { setMessages({}); }, [state.draftKey]);
  const complete = (id: string, message: Message) => setMessages(prior => ({...prior, [id]: message}));
  const title = target ? "Sync and recovery for this item" : "Sync & recovery";
  const stateText = queue.length ? "Saved locally and waiting to sync · " + queue.length + "." :
    state.error ? "Could not check the server status." : !state.conflicts ? "Checking sync status…" :
    conflicts.length ? "Unresolved conflicts · " + conflicts.length + "." : "Sync complete.";
  const dirty = drafts.filter(([,d]) => hasUnsaved(d)).length;
  const unsaved = dirty ? (conflicts.length ? " Unsaved edits · " : " Unsaved additions · ") + dirty + "." : "";
  return <section className="paper recovery-panel" aria-label={title}>
    {embedded ? <h2 ref={heading}>Pending sync and conflicts</h2> : <h1 tabIndex={-1} ref={heading}>{title}</h1>}
    {target && !records.size && !queue.length && <ScopeName target={target}/>}
    <p className="recovery-summary" role="status">{stateText}{queue.length > 0 && conflicts.length > 0 && " Unresolved conflicts · " + conflicts.length + "."}{unsaved}</p>
    <ErrorLine message={state.error && /fetch|network|load failed/i.test(state.error)
      ? "Could not reach the library. Check again after reconnecting." : state.error || submit.error}/>
    {state.conflicts && [...records].sort(([a], [b]) => a.localeCompare(b)).map(([id, ref]) => <RecoveryRecord key={state.draftKey + "/" + id}
      id={id} target={ref} conflict={conflicts.find(c => c.id === id)} draft={state.drafts[id]}
      message={messages[id]} complete={complete} refresh={refresh}/>)}
    {queue.map(row => <QueuedRecord key={row.body.operationId} row={row}/>)}
    {foreign.length > 0 && !target && (
      <section aria-label="Pending items from other libraries">
        <h2 className="recovery-foreign-title">Items available to import ({foreign.length})</h2>
        {foreign.map(row => <ForeignRecord key={row.body.operationId} row={row} refresh={refresh}/>)}
      </section>
    )}
    <div className="recovery-actions">
      {(Boolean(conflicts.length) || state.error) && <button onClick={state.reload}>Refresh conflicts</button>}
      {queue.length > 0 && state.identity && <button disabled={submit.busy} onClick={() => void submit.run(async () => {
        await resend(state.identity!, false); refresh();
      })}>Retry sync</button>}
      {target && <a href="#recovery">View all recovery tasks</a>}
    </div>
  </section>;
}
