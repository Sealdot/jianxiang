import { useEffect, useState } from "react";
import { api, date, fileURL, json, newID, useResource } from "./data";
import { Dialog, ErrorLine, useSubmit } from "./Forms";
import { routeFor, type Identity, type Ref } from "./operations";
import "./DraftWorkbench.css";

type Preferences = { language?: string; length?: string; angle?: string };
type Source = Ref & { name: string; version: number; origin?: string; digest?: string; url?: string };
type Material = { id: string; capture: string; kind: string; version: number; name: string; digest?: string };
type Input = { item: Source; sources: Source[]; materials: Material[]; thought_count: number };
export const defaultMaterialScope = { related_thoughts: false, ocr: false, personal_clues: false, supplements: false };
export type MaterialScope = typeof defaultMaterialScope;
type Preview = { inputs: Input[]; limits: Record<string, string>; material_scope: MaterialScope; input_hash: string;
  destination: {mode: string; host: string | null} };
type Draft = {
  id: string; kind: string; provider: string; model: string; status: string;
  created: string; body: string; reason: string; revision: number; stale: boolean;
  selection: Ref[]; inputs: Input[]; source_limits: Record<string, string>;
  params: Preferences & { topic?: string; topicVersion?: number; topicName?: string; materialScope?: MaterialScope };
};

const fields = [
  ["language", "Output language"], ["length", "Length"], ["angle", "Focus"],
] as const;
const states: Record<string, string> = {
  queued: "Queued", running: "Generating", review: "Ready to review", failed: "Generation failed",
  adopted: "Accepted", ignored: "Dismissed", cancelled: "Canceled",
};
const sourceTypes = { captures: "Saved item", thoughts: "Thought", cards: "Card" };
const plain = (text: string, max = 42) => text.length <= max ? text : text.slice(0, max) + "…";

export function useDraftPreview(items: Ref[], enabled: boolean, revision: number, scope: MaterialScope) {
  const selection = JSON.stringify(items);
  const materialScope = JSON.stringify(scope);
  const [result, setResult] = useState<{ key: string; data?: Preview; error?: string }>();
  const key = enabled ? revision + "/" + selection + "/" + materialScope : "";
  useEffect(() => {
    if (!key) { setResult(undefined); return; }
    const controller = new AbortController();
    api<Preview>("/api/draft-inputs/preview", {
      ...json("POST", { selection: JSON.parse(selection), material_scope: JSON.parse(materialScope) }), signal: controller.signal,
    }).then(data => {
      if (controller.signal.aborted) return;
      const requested = JSON.parse(materialScope) as MaterialScope;
      if (!data.destination || !/^[a-f0-9]{64}$/.test(data.input_hash) ||
          (Object.keys(requested) as (keyof MaterialScope)[]).some(k => data.material_scope?.[k] !== requested[k])) {
        setResult({key, error: "Update the library service to verify the selected content before generating a draft."});
        return;
      }
      setResult({ key, data });
    })
      .catch(e => { if (!controller.signal.aborted) setResult({ key, error: e.message }); });
    return () => controller.abort();
  }, [key, selection, materialScope]);
  return result?.key === key ? result : undefined;
}

const scopeFields = [
  ["related_thoughts", "Linked thoughts you did not select separately"],
  ["ocr", "Text and book titles recognized in images"],
  ["personal_clues", "Personal hints and tags"],
  ["supplements", "Corrections, added text, and attachment details"],
] as const;

export function DraftSharing({ scope, change }: { scope: MaterialScope; change: (scope: MaterialScope) => void }) {
  return <fieldset className="draft-sharing">
    <legend>What the model receives</legend>
    <p>The base selection includes the items you choose plus text, titles, and URLs from linked sources. Selecting a thought separately includes the original text and revisions.</p>
    {scopeFields.map(([key, label]) => <label key={key}>
      <input type="checkbox" checked={scope[key]} onChange={e => change({ ...scope, [key]: e.target.checked })} />
      {label}
    </label>)}
    <small>These options apply to this draft only. The model can read filenames and checksums. File contents stay in your library.</small>
  </fieldset>;
}

export function DraftMaterials({ data }: { data?: Preview }) {
  if (!data) return null;
  return (
    <section className="draft-inputs" aria-label="Selected content">
      <h3>Selected items · {data.inputs.length}</h3>
      <small>{data.destination.mode === "http" ? "Generation sends content to " + data.destination.host :
        data.destination.mode === "mock" ? "Generation uses a local mock model" : "Model service is off"}</small>
      <ul>{data.inputs.map(({ item, sources, thought_count, materials }) => (
        <li key={item.kind + item.id}>
          <strong>{sourceTypes[item.kind]} · {plain(item.name, 65)}</strong>
          <small>{[
            item.kind !== "captures" && sources.length
              ? sources.length + (sources.length === 1 ? " linked original · " : " linked originals · ") + sources.map(s => plain(s.name, 30)).join(", ") : "",
            item.kind !== "thoughts" && thought_count ? thought_count + (thought_count === 1 ? " personal note" : " personal notes") : "",
            materials.length ? materials.length + (materials.length === 1 ? " addition · " : " additions · ") + materials.map(m => plain(m.name, 25)).join(", ") : "",
          ].filter(Boolean).join(" · ")}</small>
          {sources.filter(s => data.limits[s.id]).map(s =>
            <p key={s.id}>{s.id !== item.id && plain(s.name) + " · "}{data.limits[s.id]}</p>)}
        </li>
      ))}</ul>
    </section>
  );
}

export function DraftParameters({ defaults, preset, overrides, change }: {
  defaults: Preferences; preset?: Preferences; overrides: Preferences; change: (p: Preferences) => void;
}) {
  const changed = fields.some(([key]) => Boolean(overrides[key]));
  return (
    <section className="draft-parameters" aria-label="Options for this draft">
      <div className="draft-section-title"><h3>Draft options</h3>
        {changed && <button type="button" onClick={() => change({})}>Restore inherited options</button>}
      </div>
      <div className="draft-fields">
        {fields.map(([key, label]) => {
          const inherited = preset?.[key] ?? defaults[key] ?? "";
          const effective = overrides[key] || inherited;
          const origin = overrides[key] ? "This draft only" : preset?.[key] != null ? "From topic" : "Personal default";
          return (
            <label key={key}>
              <span>{label}</span>
              {key === "length" ? (
                <select aria-label={label} value={overrides[key] || ""}
                  onChange={e => change({ ...overrides, [key]: e.target.value })}>
                  <option value="">Use {inherited}</option>
                  {["Short", "Medium", "Detailed"].map(length => <option key={length}>{length}</option>)}
                </select>
              ) : (
                <input aria-label={label} maxLength={key === "angle" ? 500 : 60}
                  value={overrides[key] ?? inherited} placeholder={inherited || "Summarize the material"}
                  onChange={e => change({ ...overrides, [key]: e.target.value })}/>
              )}
              <small>{effective || "Summarize the material"} · {origin}</small>
            </label>
          );
        })}
      </div>
    </section>
  );
}

function frozenSources(draft: Pick<Draft, "inputs">) {
  const sources = new Map<string, Source>();
  for (const group of draft.inputs) {
    for (const source of [group.item, ...group.sources]) {
      sources.set(source.kind + "/" + source.id, source);
    }
  }
  return Array.from(sources.values());
}

function citation(source: Source, index: number, bracketed: boolean) {
  return "\u3014" + (bracketed ? "Source " : "Item ") + (index + 1) + " · " + plain(source.name, 12) + "\u3015";
}

function bodyParts(raw: string, sources: Source[]) {
  const matches = /(\u3014Source\s+[a-f0-9-]{36}\u3015|\b[a-f0-9]{8}(?:-[a-f0-9]{4}){3}-[a-f0-9]{12}\b)/gi;
  return raw.split(matches).map((text, part) => {
    if (part % 2 === 0) return { text };
    const id = text.replace(/^\u3014Source\s+|\u3015$/g, "").toLowerCase();
    const index = sources.findIndex(s => s.id === id);
    return index < 0 ? { text } : { text: citation(sources[index], index, text.startsWith("\u3014")), source: sources[index] };
  });
}

function storedBody(edited: string, sources: Source[]) {
  return sources.reduce((text, source, i) => {
    return text.replaceAll(citation(source, i, true), "\u3014Source " + source.id + "\u3015")
      .replaceAll(citation(source, i, false), source.id);
  }, edited);
}

type RawSource = {
  version: number; title?: string; caption?: string; candidate?: string; filename?: string;
  original_text?: string; url?: string; edited_text?: string; text?: string; source?: string;
};
function SourceVersion({ frozen, materials, open }: { frozen: Source; materials: Material[]; open: (dest: string) => void }) {
  const current = useResource<RawSource>("/api/items/" + frozen.kind + "/" + frozen.id, 0);
  const item = current.data;
  const currentName = item && (item.title || item.caption || item.candidate || item.filename ||
    item.edited_text || item.text || item.original_text || item.url || item.source || "Untitled item");
  return (
    <section className="draft-source-version">
      <h3>{sourceTypes[frozen.kind]} · {plain(frozen.name, 65)}</h3>
      <p>Version used {frozen.version} · {frozen.name}</p>
      {item && currentName ? <p>Current item · Version {item.version} · {plain(currentName, 85)}</p> :
        <p>{current.error || "Loading current item…"}</p>}
      <div className="draft-source-actions">
        {item && <button onClick={() => open(routeFor(frozen))}>Open current item</button>}
        {frozen.digest && <a href={fileURL(frozen.digest)} download>Download original used</a>}
        {frozen.url && <a href={frozen.url} target="_blank" rel="noreferrer">Open source URL</a>}
      </div>
      {materials.length > 0 && <ul aria-label="Additional material used">{materials.map(m => <li key={m.id}>
        {m.digest ? <a href={fileURL(m.digest)} download>{m.name}</a> : m.name}
      </li>)}</ul>}
    </section>
  );
}

const destination = (kind: string) =>
  kind === "Suggested tags" ? "Accepting adds these tags to your selection." :
  kind === "Summary" ? "Accepting saves a separate summary under AI drafts for the selected items." :
  "Accepting creates a new card of type " + kind + " and keeps the original sources.";

export type RelatedDraft = Pick<Draft, "id" | "kind" | "status" | "body" | "provider" | "params" | "inputs" | "created">;
export function RelatedDraftExcerpt({ d }: { d: RelatedDraft }) {
  function mark() {
    const current = JSON.parse(sessionStorage.getItem("jx-current-library") || "{}");
    sessionStorage.setItem("jx-drafts/" + current.libraryId + "/" + current.serverInstanceId + "/source", d.id);
  }
  return <details>
    <summary>{d.kind} · {d.params.length} · {states[d.status]}{d.provider === "mock" && " · Mock"}</summary>
    <p>{d.params.topicName || d.inputs[0]?.item.name} · {date(d.created)}</p>
    <p className="verbatim">{bodyParts(d.body, frozenSources(d)).map(p => p.text).join("")}</p>
    <a href="#drafts" onClick={mark}>View sources and versions</a>
  </details>;
}

interface Editing { text: string; revision: number; start: number; end: number }

function DraftCard({ d, scope, refresh, open }: {
  d: Draft; scope: string; refresh: () => void; open: (dest: string) => void;
}) {
  const key = scope + "/edit/" + d.id;
  const [editing, setEditing] = useState<Editing | null>(() => JSON.parse(sessionStorage.getItem(key) || "null"));
  const [showSource, setShowSource] = useState(() => sessionStorage.getItem(scope + "/source") === d.id);
  useEffect(() => {
    if (sessionStorage.getItem(scope + "/source") === d.id) {
      sessionStorage.removeItem(scope + "/source");
      document.getElementById("draft-" + d.id)?.scrollIntoView({ block: "center" });
    }
  }, [scope, d.id]);
  const [notice, setNotice] = useState("");
  const submit = useSubmit();
  const [regenerate, setRegenerate] = useState(false);
  const [materialScope, setMaterialScope] = useState(d.params.materialScope || defaultMaterialScope);
  const [previewRevision, setPreviewRevision] = useState(0);
  const preview = useDraftPreview(d.selection, regenerate, previewRevision, materialScope);
  const sources = frozenSources(d);
  const materials = Array.from(new Map(d.inputs.flatMap(input => input.materials).map(m => [m.id, m])).values());
  const parts = bodyParts(d.body, sources);
  const body = parts.map(part => part.text).join("");
  const title = d.params.topicName || plain(d.inputs[0]?.item.name || "Item");
  function edit(value: Editing | null) {
    if (value) sessionStorage.setItem(key, JSON.stringify(value));
    else sessionStorage.removeItem(key);
    setEditing(value);
  }
  const act = (action: string, text?: string) => submit.run(async () => {
    await api("/api/drafts/" + d.id, json("PATCH", {
      action, revision: action === "edit" && editing ? editing.revision : d.revision, text,
    }));
    if (action === "edit") edit(null);
    setNotice(action === "adopt" ? "Accepted" + (d.kind === "Summary" ? " and saved as a separate summary" : "") : "");
    refresh();
  });
  function visit(dest: string) {
    sessionStorage.setItem(scope + "/return", JSON.stringify({ id: d.id, editor: Boolean(editing), y: window.scrollY }));
    open(dest);
  }
  return (
    <article className="paper draft-card" id={"draft-" + d.id}>
      <div className="draft-section-title">
        <h2>{d.kind} · {d.params.length || "Medium"}</h2><span>{states[d.status]}{d.stale && " · Source updated"}</span>
      </div>
      <p className="draft-theme">{title}</p>
      <p className="draft-meta"><time dateTime={d.created}>{date(d.created)}</time> · {d.params.language} · {d.params.angle || "Summarize the material"}{d.provider === "mock" && " · Local mock"}</p>
      {Object.entries(d.source_limits).map(([id, note]) => <p className="draft-limit" key={id}>Scope · {note}</p>)}
      {editing ? <div className="draft-inline-edit">
        <label>Draft text<textarea rows={4} data-draft-editor value={editing.text}
          onChange={e => edit({ ...editing, text: e.target.value, start: e.target.selectionStart, end: e.target.selectionEnd })}
          onSelect={e => { const el = e.currentTarget; if (editing.start !== el.selectionStart || editing.end !== el.selectionEnd)
            edit({ ...editing, start: el.selectionStart, end: el.selectionEnd }); }}/></label>
        <div className="jx-actions"><button disabled={submit.busy || !editing.text.trim() || d.status !== "review"}
          onClick={() => void act("edit", storedBody(editing.text, sources))}>Save draft</button>
          <button onClick={() => edit(null)}>Discard edits</button></div>
      </div> : <p className="verbatim">{d.body ? parts.map((part, i) => part.source ?
        <button key={i} className="draft-inline-cite" data-draft-citation
          aria-label={"View source · " + part.source.name} onClick={() => setShowSource(true)}>{part.text}</button>
        : part.text) : d.reason}</p>}
      {(editing || !parts.some(part => part.source)) && <button className="draft-cite" data-draft-citation onClick={() => setShowSource(true)}>
        View source · {plain(d.inputs[0]?.item.name || "Source item", 22)}{d.inputs.length > 1 && " · " + d.inputs.length + " items"}
      </button>}
      {d.status === "review" && <p className="draft-destination">{destination(d.kind)}</p>}
      <div className="jx-actions">
        {d.status === "review" && <>
          {!editing && <button onClick={() => edit({ text: body, revision: d.revision, start: 0, end: 0 })}>Edit draft</button>}
          <button disabled={d.stale || submit.busy || !!editing} onClick={() => void act("adopt")}>Accept</button>
          <button disabled={submit.busy || !!editing} onClick={() => void act("ignore")}>Dismiss</button>
        </>}
        {["running", "queued"].includes(d.status) && <button onClick={() => void act("cancel")}>Cancel task</button>}
        <button disabled={submit.busy} onClick={() => {
          setMaterialScope(d.params.materialScope || defaultMaterialScope);
          setRegenerate(true);
        }}>Generate again</button>
      </div>
      {notice && <p role="status">{notice}</p>}<ErrorLine message={submit.error}/>
      {regenerate && <Dialog title="Generate again" close={() => setRegenerate(false)}>
        <p>Generate a separate draft using the latest content. Current settings · {d.params.language} · {d.params.length}.</p>
        <DraftSharing scope={materialScope} change={setMaterialScope}/>
        <DraftMaterials data={preview?.data}/>
        <ErrorLine message={preview?.error || submit.error}/>
        {(preview?.error || submit.error) && <button type="button" onClick={() => setPreviewRevision(n => n+1)}>Refresh preview</button>}
        <button disabled={submit.busy || !preview?.data} onClick={() => void submit.run(async () => {
          if (!preview?.data) return;
          await api("/api/drafts", json("POST", { id: newID(), selection: d.selection, kind: d.kind,
            material_scope: preview.data.material_scope, preview_hash: preview.data.input_hash,
            overrides: { language: d.params.language, length: d.params.length, angle: d.params.angle } }));
          setRegenerate(false); refresh();
        })}>Generate draft</button>
      </Dialog>}
      {showSource && <Dialog title="Draft sources" close={() => setShowSource(false)}>
        <p>{d.params.materialScope ? "Content used · " +
          (scopeFields.filter(([k]) => d.params.materialScope?.[k]).map(([,label]) => label).join(", ") || "Base content only")
          : "This draft keeps a snapshot of its sources at the time of generation."}</p>
        {sources.map(s => <SourceVersion key={s.kind + s.id} frozen={s}
          materials={s.kind === "captures" ? materials.filter(m => m.capture === s.id) : []} open={visit}/>)}
        <details className="draft-technical"><summary>IDs, versions, and options</summary>
          <p>Draft {d.id} · Revision {d.revision} · {d.model}</p>
          {sources.map(s => <p key={s.kind + s.id}>{sourceTypes[s.kind]} {s.id} · Version {s.version}{s.digest ? " · SHA-256 " + s.digest : ""}</p>)}
          {materials.map(m => <p key={m.id}>Addition {m.id} · Version {m.version}{m.digest ? " · SHA-256 " + m.digest : ""}</p>)}
          <pre>{JSON.stringify(d.params, null, 2)}</pre>
        </details>
        <button onClick={() => setShowSource(false)}>Back to draft</button>
      </Dialog>}
    </article>
  );
}

export function Drafts({ revision, refresh, open, identity }: {
  revision: number; refresh: () => void; open: (dest: string) => void; identity?: Identity;
}) {
  const [tick, setTick] = useState(0);
  const list = useResource<Draft[]>("/api/drafts", revision + tick);
  const active = list.data?.some(d => ["queued", "running"].includes(d.status));
  const scope = identity && "jx-drafts/" + identity.libraryId + "/" + identity.serverInstanceId;
  useEffect(() => {
    if (!active) return;
    const timer = setTimeout(() => setTick(t => t + 1), 1000);
    return () => clearTimeout(timer);
  }, [active, tick, list.data]);
  useEffect(() => {
    if (!list.data || !scope) return;
    const key = scope + "/return", saved = sessionStorage.getItem(key);
    if (!saved) return;
    const back = JSON.parse(saved);
    const card = document.getElementById("draft-" + back.id);
    if (!card) return;
    const frame = requestAnimationFrame(() => {
      const editor = card.querySelector<HTMLTextAreaElement>("[data-draft-editor]");
      if (back.editor && editor) {
        const savedEdit = JSON.parse(sessionStorage.getItem(scope + "/edit/" + back.id) || "null");
        editor.focus({ preventScroll: true });
        if (savedEdit) editor.setSelectionRange(savedEdit.start, savedEdit.end);
      } else card.querySelector<HTMLElement>("[data-draft-citation]")?.focus({ preventScroll: true });
      window.scrollTo(0, back.y);
      sessionStorage.removeItem(key);
    });
    return () => cancelAnimationFrame(frame);
  }, [list.data, scope]);
  return <>
    <h1>AI drafts</h1><ErrorLine message={list.error}/>
    {list.data?.length === 0 && <p>Select items in search or open one in detail, then choose Generate a draft.</p>}
    {scope && list.data?.map(d => <DraftCard key={scope + d.id} d={d} scope={scope} refresh={refresh} open={open}/>)}
  </>;
}
