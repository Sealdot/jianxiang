import { useEffect, useState } from "react";
import { Check, CircleDashed, Link2, RotateCcw } from "lucide-react";
import { api, go, json } from "./data";
import { activeScope, isLocal, sameScope, type Identity } from "./libraryScope";
import { localItems, saveDecision, type LocalRecord } from "./localstore";
import { scopeHeaders } from "./operations";
import { categories, localTimeline, type Change, type Choice, type Timeline } from "./timeline";
import { ErrorLine } from "./Forms";

export function CategoryMark({value}: {value: Timeline}) {
  return <span className={"jx-category cat-" + value.category}>
    {value.manual ? <Check size={13} /> : value.category === "pending" && <CircleDashed size={13} />}
    {categories[value.category]}
  </span>;
}

const choices: Choice[] = ["reading", "idea", "plan", "reference", "keep"];

export function TimelinePanel({id, initial, identity, local, refresh}: {
  id: string;
  initial?: Timeline;
  identity?: Identity;
  local?: LocalRecord;
  refresh: () => void;
}) {
  const path = "/api/items/" + id + "/timeline";
  const [current, setCurrent] = useState(initial);
  const [undo, setUndo] = useState<{revision:number; patch:Change}>();
  const [busy, setBusy] = useState(false);
  const [error, setError] = useState("");
  const [editing, setEditing] = useState(false);
  const mutable = local ? isLocal(activeScope()) : identity && sameScope(identity,activeScope());

  useEffect(() => {
    const controller = new AbortController();
    async function read() {
      if (local) return localTimeline(local, await localItems());
      if (initial) return initial;
      if (!identity) return;
      return api<Timeline>(path,{headers:scopeHeaders(identity),signal:controller.signal});
    }
    void read().then(value => {
      if (!controller.signal.aborted && value)
        setCurrent(old => old && old.revision > value.revision ? old : value);
    }).catch(e => { if (!controller.signal.aborted) setError(e.message); });
    return () => controller.abort();
  }, [local, initial, identity, path]);

  async function update(patch: Change, previous?: Change) {
    if (!current || busy || !mutable) return;
    setBusy(true);
    setError("");
    try {
      let next: Timeline;
      if (local) {
        await saveDecision(id,current.revision,patch);
        const records = await localItems();
        const row = records.find(r => r.id === id);
        if (!row) throw new Error("Related item not found.");
        next = localTimeline(row,records);
      } else {
        if (!identity || !sameScope(identity,activeScope())) return;
        next = await api<Timeline>(path, {
          ...json("PUT",{revision:current.revision,...patch}),
          headers:{...scopeHeaders(identity),"Content-Type":"application/json"},
        });
      }
      setCurrent(next);
      setEditing(false);
      setUndo(previous && {revision:next.revision,patch:previous});
      refresh();
    } catch (e) {
      setError(e instanceof Error ? e.message : "Cannot connect to the service");
      refresh();
    } finally {
      setBusy(false);
    }
  }

  if (!current) return <ErrorLine message={error}/>;
  const manual = current.manual && current.category !== "pending" ? current.category : null;
  const choosing = editing || current.category === "pending";
  return <section aria-label="Category and links" className="decision-panel">
    <div className="decision-bar">
      <CategoryMark value={current}/>
      <span>{current.reason}</span>
      {mutable && current.category !== "pending" &&
        <button type="button" aria-expanded={editing} onClick={() => setEditing(!editing)}>{editing ? "Collapse" : "Change category"}</button>}
      {undo && current.revision === undo.revision &&
        <button type="button" disabled={busy} onClick={() => update(undo.patch)}><RotateCcw size={14}/> Undo</button>}
    </div>
    {mutable && choosing && <div className="decision-options">
      {choices.map(category => <button key={category} disabled={busy} aria-pressed={manual === category}
        onClick={() => update({category},{category:manual})}>{categories[category]}</button>)}
      {manual && <button disabled={busy} onClick={() => update({category:null},{category:manual})}>Restore automatic sorting</button>}
    </div>}
    {current.related.map(r => {
      const target = {kind:r.kind,id:r.id};
      const previous: Change = {target:{...target,action:r.relation === "confirmed" ? "link" : "reset"}};
      return <div className="decision-link" key={r.kind + r.id}>
        <Link2 size={17}/>
        <div>
          <span>{r.relation === "suggested" ? "Suggested" : r.relation === "exact" ? "Linked automatically" : "Linked"}</span>
          <button onClick={() => go((r.kind === "items" ? "item/" : "card/") + r.id)}>{r.title}</button>
          <small>{r.reason}</small>
        </div>
        {mutable && <div className="decision-buttons">
          {r.relation === "suggested" && <button disabled={busy}
            onClick={() => update({target:{...target,action:"link"}},previous)}>Confirm link</button>}
          <button disabled={busy} onClick={() => update({target:{...target,action:"hide"}},previous)}>
            {r.relation === "suggested" ? "Dismiss" : "Unlink"}
          </button>
        </div>}
      </div>;
    })}
    <ErrorLine message={error}/>
  </section>;
}
