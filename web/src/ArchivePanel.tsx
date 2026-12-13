import { activeScope, isLocal } from "./libraryScope";
import { AutoArchive } from "./AutoArchive";
import { useEffect, useMemo, useRef, useState, useSyncExternalStore } from "react";
import { api, json } from "./data";
import type { Identity } from "./operations";
import "./ArchivePanel.css";

/* ArchiveSettings manages destinations and credentials. ArchiveRecords
   previews the selection and shows a separate receipt for each destination.
   Requests to /api/knowledge use the shared library identity headers. */

interface Target {
  id: string; kind: "notion" | "obsidian"; display: string;
  revision: number; status: string; config: Record<string, unknown>;
}
interface Part {
  part_id: string; kind: string; label: string; selected: boolean;
  text?: string; text_length?: number; url?: string;
  filename?: string; size?: number; mime?: string;
}
interface Bundle {
  ref: { kind: string; id: string; version: number; manifest_version?: number };
  title: string; marker: string; content_sha: string;
  words: { label: string; text: string }[];
  links: string[]; source: string; captured_at: string;
  tags: string[]; clue: string;
  attachments: { part_id: string; digest: string; filename?: string | null;
                 mime?: string | null; size?: number | null }[];
  parts: Part[];
  selection: string[];
}
interface Operation {
  id: string; status: string; phase: string; attempt: number;
  remote_ref: string | null; detail: string;
  target: string; target_kind?: string; target_display?: string;
  selection: string[]; needs_reauthorization?: boolean;
  record: { kind: string; id: string; version: number; manifest_version?: number };
  receipt: { url?: string; note?: { path?: string }; verified?: boolean;
             page?: string } | null;
}
interface Job { id: string; created: string; operations: Operation[] }
interface Preview {
  records: Bundle[]; previewHash: string; targets: Target[];
  missing: { kind: string; id: string; reason: string }[];
}
const SENSITIVE = new Set(["ocr", "ai", "thought", "material", "clue"]);
const NORMALIZE: Record<string, string> = {
  item: "items", items: "items", capture: "captures", captures: "captures",
  thought: "thoughts", thoughts: "thoughts", card: "cards", cards: "cards",
};
const recordKey = (kind: string, id: string) =>
  `${NORMALIZE[(kind || "item").toLowerCase()] || kind}:${id}`;
type Selection = Record<string, string[]>;

function scope(): Record<string, string> {
  try {
    const id=activeScope();
    if (isLocal(id)) throw new Error("Connect to this library before setting up an archive destination.");
    if (!id.libraryId || !id.serverInstanceId) throw new Error();
    return { "X-JX-Library": id.libraryId, "X-JX-Instance": id.serverInstanceId };
  } catch { throw new Error("Connect to the correct library before archiving."); }
}
async function kapi<T>(path: string, options: RequestInit = {}): Promise<T> {
  return api<T>(path, { ...options, headers: { ...scope(), ...(options.headers || {}) } });
}
function archiveScopeKey() {
  try {
    const headers = scope();
    return JSON.stringify([headers["X-JX-Library"], headers["X-JX-Instance"]]);
  } catch { return ""; }
}
function watchScope(update: () => void) {
  window.addEventListener("jx-scope", update);
  return () => window.removeEventListener("jx-scope", update);
}
function LocalArchiveHint() {
  return <p>You are using a local library. Open <a href="#recovery">Sync & recovery</a> to confirm your library before choosing an archive destination.</p>;
}
const KIND_LABEL: Record<string, string> = {
  item: "Item", items: "Item", capture: "Saved item", captures: "Saved item",
  thought: "Thought", thoughts: "Thought", card: "Card", cards: "Card",
};
const STATUS_LABEL: Record<string, string> = {
  pending: "Queued", running: "In progress", succeeded: "Archived",
  failed: "Failed", uncertain: "Needs confirmation",
};

export function ArchiveSettings() {
  const library = useSyncExternalStore(watchScope, archiveScopeKey);
  if (!library) return <section className="archive-settings"><h2>Archive destinations</h2><LocalArchiveHint /></section>;
  return <BoundArchiveSettings key={library} />;
}

function BoundArchiveSettings() {
  const [list, setList] = useState<Target[]>([]);
  const [error, setError] = useState("");
  const [token, setToken] = useState("");
  const [source, setSource] = useState("");
  const [titleField, setTitleField] = useState("");
  const [markerField, setMarkerField] = useState("");
  const [rebind, setRebind] = useState(false);
  const [account, setAccount] = useState<{ credential: string; account: string } | null>(null);
  const [busy, setBusy] = useState(false);
  const load = () => kapi<Target[]>("/api/knowledge/targets").then(setList).catch((e) => setError(e.message));
  useEffect(() => { load(); }, []);

  async function connect() {
    setBusy(true); setError("");
    try {
      if (!window.isSecureContext) throw new Error("Open this page over HTTPS or localhost to connect Notion.");
      const body = token.trim() ? { token: token.trim() } : {};
      const res = await kapi<{ credential: string; account: string }>(
        "/api/knowledge/targets/notion/connect", json("POST", body));
      setAccount(res); setToken("");
    } catch (e) { setError((e as Error).message); }
    setBusy(false);
  }
  async function addTarget() {
    if (!account || !source.trim()) return;
    setBusy(true); setError("");
    try {
      await kapi("/api/knowledge/targets/notion", json("POST", {
        credential: account.credential, data_source: source.trim(), confirm_rebind: rebind,
        title_property: titleField.trim() || null, marker_property: markerField.trim() || null,
      }));
      setAccount(null); setToken(""); setSource(""); setRebind(false);
      await load();
    } catch (e) { setError((e as Error).message); }
    setBusy(false);
  }
  async function revoke(t: Target) {
    if (!window.confirm(`Revoke archive access for “${t.display}”? Existing receipts will remain available.`)) return;
    try { await kapi(`/api/knowledge/targets/${t.id}`, { method: "DELETE" }); await load(); }
    catch (e) { setError((e as Error).message); }
  }

  const notion = list.filter((t) => t.kind === "notion");
  const obsidian = list.filter((t) => t.kind === "obsidian");
  return (
    <section className="archive-settings">
      <h2>Archive destinations</h2>
      <p className="dim">Archiving sends only the selected content to the destinations you confirm. Edits at the destination are preserved.</p>
      {error && <p className="archive-error">{error}</p>}
      <h3>Notion</h3>
      {notion.map((t) => (
        <div className="archive-target" key={t.id}>
          <strong>{t.display}</strong>
          <span>{t.status === "active" ? "Authorized" : "Revoked"} · Rule v{t.revision}</span>
          <span className="dim">Title field {String((t.config.title_property as { name?: string })?.name || "?")}</span>
          {t.status === "active" && <button onClick={() => revoke(t)}>Revoke</button>}
        </div>
      ))}
      {!account ? (
        <div className="archive-connect">
          <p className="dim">Enter your Notion internal integration token. Jianxiang stores it in a protected directory on the server.</p>
          <input type="password" placeholder="ntn_… (leave blank to use the server token)" value={token}
                 onChange={(e) => setToken(e.target.value)} autoComplete="off" />
          <button className="primary" disabled={busy} onClick={connect}>Connect workspace</button>
        </div>
      ) : (
        <div className="archive-connect">
          <p>Connected to {account.account}. Share the data source with your integration in Notion, then enter its ID here.</p>
          <input placeholder="Data source ID" value={source} onChange={(e) => setSource(e.target.value)} />
          <details><summary>Field mapping</summary>
            <label>Title field <input value={titleField} onChange={(e) => setTitleField(e.target.value)} placeholder="Detect automatically" /></label>
            <label>Archive ID field <input value={markerField} onChange={(e) => setMarkerField(e.target.value)} placeholder="Optional text field" /></label>
            <label><input type="checkbox" checked={rebind} onChange={(e) => setRebind(e.target.checked)} />Register this destination on this device if the previous device lost access</label>
          </details>
          <button className="primary" disabled={busy || !source.trim()} onClick={addTarget}>Register data source</button>
          <button onClick={() => setAccount(null)}>Cancel</button>
        </div>
      )}
      <h3>Obsidian</h3>
      <p className="dim">Choose and register a vault on an authorized Mac. Only the device and a private vault identifier are stored on the server.</p>
      {obsidian.map((t) => (
        <div className="archive-target" key={t.id}>
          <strong>{t.display}</strong>
          <span>{t.status === "active" ? "Authorized" : "Revoked"} · Device {String(t.config.device_name || "")}</span>
          {t.status === "active" && <button onClick={() => revoke(t)}>Revoke</button>}
        </div>
      ))}
      <AutoArchive targets={list} />
    </section>
  );
}

interface RecordRef { id: string; kind?: string; version?: number }

export function ArchiveRecords({ records }: { records: RecordRef[] }) {
  const library = useSyncExternalStore(watchScope, archiveScopeKey);
  if (!records.length) return null;
  if (!library) return <LocalArchiveHint />;
  return <BoundArchiveRecords key={library} records={records} />;
}

function BoundArchiveRecords({ records }: { records: RecordRef[] }) {
  const [targets, setTargets] = useState<Target[]>([]);
  const [picked, setPicked] = useState<Set<string>>(new Set());
  const [selection, setSelection] = useState<Selection>({});
  const [preview, setPreview] = useState<Preview | null>(null);
  const [job, setJob] = useState<Job | null>(null);
  const [history, setHistory] = useState<Operation[]>([]);
  const [error, setError] = useState("");
  const [busy, setBusy] = useState(false);
  const [bindPage, setBindPage] = useState<Record<string, string>>({});
  const [newGrant, setNewGrant] = useState<{ op: string; preview: Preview } | null>(null);

  const recordsKey = JSON.stringify(records.map((r) => [r.id, r.kind || "item", r.version ?? null]));
  const refList = useMemo(() => (JSON.parse(recordsKey) as [string, string, number | null][]).map(([id, kind, version]) =>
    ({ id, kind: kind.toLowerCase(), version: version ?? undefined })), [recordsKey]);
  const activeRecords = useRef(refList);
  activeRecords.current = refList;
  const previewRequest = useRef(0);

  async function loadReceipts() {
    const merged: Record<string, Operation> = {};
    for (const ref of refList) {
      const kind = NORMALIZE[ref.kind] || ref.kind;
      try {
        const ops = await kapi<Operation[]>(`/api/knowledge/records/${kind}/${ref.id}/receipts`);
        for (const op of ops) merged[op.id] = op;
      } catch { /* Keep the archive controls available if receipt loading fails. */ }
    }
    if (activeRecords.current === refList) setHistory(Object.values(merged));
  }

  useEffect(() => {
    let current = true;
    previewRequest.current++;
    setTargets([]); setPicked(new Set()); setSelection({});
    setPreview(null); setJob(null); setHistory([]); setNewGrant(null); setError(""); setBusy(false);
    kapi<Target[]>("/api/knowledge/targets")
      .then((all) => {
        if (!current) return;
        const active = all.filter((t) => t.status === "active");
        const soleTarget = new Set(active.length === 1 ? [active[0].id] : []);
        setTargets(active);
        setPicked(soleTarget);
        if (soleTarget.size) void makePreview({}, soleTarget);
      })
      .catch((e) => { if (current) setError(e.message); });
    void loadReceipts();
    return () => { current = false; previewRequest.current++; };
  }, [refList]);

  async function makePreview(sel?: Selection, targetsNow?: Set<string>) {
    const attempt = ++previewRequest.current;
    setBusy(true); setError("");
    try {
      const result = await kapi<Preview>("/api/knowledge/preview", json("POST", {
        records: refList, targets: [...(targetsNow || picked)], selection: sel || selection,
      }));
      if (attempt !== previewRequest.current) return;
      setPreview(result);
      // Adopt the server's effective selection (defaults when untouched) so
      // what the user confirms is exactly what the previewHash covers.
      const next: Selection = {};
      for (const b of result.records) {
        next[recordKey(b.ref.kind, b.ref.id)] = [...b.selection];
      }
      setSelection(next);
    } catch (e) {
      if (attempt === previewRequest.current) { setPreview(null); setError((e as Error).message); }
    } finally {
      if (attempt === previewRequest.current) setBusy(false);
    }
  }

  function toggleTarget(id: string, on: boolean) {
    const next = new Set(picked);
    if (on) next.add(id); else next.delete(id);
    setPicked(next);
    setPreview(null);
    if (next.size) void makePreview(undefined, next);
    else { previewRequest.current++; setBusy(false); }
  }

  function togglePart(bundle: Bundle, part: Part, on: boolean) {
    const key = recordKey(bundle.ref.kind, bundle.ref.id);
    const current = new Set(selection[key] || bundle.selection);
    if (on) current.add(part.part_id); else current.delete(part.part_id);
    const next = { ...selection, [key]: [...current] };
    setSelection(next);
    // Re-preview immediately: the confirm hash must cover the exact picks.
    void makePreview(next);
  }

  async function send() {
    if (!preview || !preview.targets.length || preview.missing.length || preview.records.some((b) => !b.selection.length)) return;
    setBusy(true); setError("");
    try {
      setJob(await kapi<Job>("/api/knowledge/archive", json("POST", {
        records: refList, targets: [...picked], selection, previewHash: preview.previewHash,
      })));
      setPreview(null);
      void loadReceipts();
    } catch (e) { setError((e as Error).message); }
    setBusy(false);
  }
  async function refresh() {
    if (!job) { await loadReceipts(); return; }
    try {
      setJob(await kapi<Job>(`/api/knowledge/jobs/${job.id}`));
      void loadReceipts();
    } catch (e) { setError((e as Error).message); }
  }
  async function verifyPage(op: Operation) {
    setBusy(true); setError("");
    try {
      await kapi("/api/knowledge/operations/" + op.id + "/verify", json("POST", {}));
      await refresh();
    } catch (e) { setError((e as Error).message); }
    setBusy(false);
  }
  async function retry(op: Operation) {
    setBusy(true); setError("");
    try {
      await kapi(`/api/knowledge/operations/${op.id}/retry`, json("POST", {
        confirm_uncertain: false,
      }));
      await refresh();
    } catch (e) { setError((e as Error).message); }
    setBusy(false);
  }
  async function bind(op: Operation) {
    const page = (bindPage[op.id] || "").trim();
    if (!page) return;
    setBusy(true); setError("");
    try {
      await kapi(`/api/knowledge/operations/${op.id}/bind`, json("POST", { page_id: page }));
      await refresh();
    } catch (e) { setError((e as Error).message); }
    setBusy(false);
  }

  async function reviewGrant(op: Operation) {
    setBusy(true); setError("");
    try {
      const result = await kapi<Preview>("/api/knowledge/preview", json("POST", {
        records: [op.record], targets: [op.target],
        selection: { [recordKey(op.record.kind, op.record.id)]: op.selection },
      }));
      if (result.missing.length || !result.records[0]?.selection.length || result.targets[0]?.status !== "active")
        throw new Error("The record or destination changed. Check the record and select the destination again.");
      if (activeRecords.current === refList) setNewGrant({ op: op.id, preview: result });
    } catch (e) { setError((e as Error).message); }
    setBusy(false);
  }

  async function confirmGrant() {
    if (!newGrant) return;
    setBusy(true); setError("");
    try {
      await kapi("/api/knowledge/operations/" + newGrant.op + "/reauthorize", json("POST", {
        confirm: true, previewHash: newGrant.preview.previewHash,
      }));
      setNewGrant(null); await refresh();
    } catch (e) { setError((e as Error).message); }
    setBusy(false);
  }

  const liveOps = job?.operations || [];
  const liveIds = new Set(liveOps.map((o) => o.id));
  const shown = [...liveOps, ...history.filter((o) => !liveIds.has(o.id))];
  const unsettled = shown.some((o) => o.status === "pending" || o.status === "running");
  useEffect(() => {
    if (!unsettled) return;
    const timer = setTimeout(() => { void refresh(); }, 2500);
    return () => clearTimeout(timer);
  }, [job, history, unsettled]);

  return (
    <section className="archive-records">
      <h3>Archive items ({records.length})</h3>
      {error && <p className="archive-error">{error}</p>}
      {!targets.length && (
        <p className="dim">No destinations yet. Connect Notion under Settings → Archive destinations or register a vault on an authorized Mac.</p>
      )}
      <fieldset>
        <legend>Destinations (separate receipts)</legend>
        {targets.map((t) => (
          <label key={t.id} className="archive-choice">
            <input type="checkbox" checked={picked.has(t.id)}
                   disabled={busy}
                   onChange={(e) => toggleTarget(t.id, e.target.checked)} />
            {t.display} <span className="dim">{t.kind === "notion" ? "Notion" : "Obsidian"}</span>
          </label>
        ))}
      </fieldset>
      {busy && !preview && !job && <p role="status">Checking destinations and selected content…</p>}
      {picked.size > 0 && !preview && !busy && (
        <button disabled={busy} onClick={() => makePreview()}>
          {job ? "Review selection again" : "Preview archive"}
        </button>
      )}
      {preview && (
        <div className="archive-preview">
          {preview.missing.map((m) => (
            <p className="archive-error" key={m.kind + m.id}>
              {KIND_LABEL[m.kind] || m.kind} {m.id.slice(0, 8)} cannot be archived. {m.reason}
            </p>
          ))}
          {preview.records.map((b) => {
            const key = recordKey(b.ref.kind, b.ref.id);
            const chosen = new Set(selection[key] || b.selection);
            return (
              <article key={key} className="archive-bundle">
                <h4>{b.title || "(Untitled)"} <span className="dim">v{b.ref.version}</span></h4>
                <p className="dim">{b.source} · {b.captured_at} {b.tags.length ? "· " + b.tags.join(", ") : ""}</p>
                <fieldset>
                  <legend>Choose content. Sensitive fields start unchecked.</legend>
                  {b.parts.map((p) => (
                    <label key={p.part_id}
                           className={"archive-choice" + (SENSITIVE.has(p.kind) ? " archive-sensitive" : "")}>
                      <input type="checkbox" checked={chosen.has(p.part_id)}
                             disabled={busy} onChange={(e) => togglePart(b, p, e.target.checked)} />
                      <span>
                        <strong>{p.label}</strong>
                        {p.text !== undefined && <> · {p.text.slice(0, 120)}{(p.text_length || 0) > 120 ? "…" : ""}</>}
                        {p.filename && <> · {p.filename}</>}
                        {p.size ? <> · {Math.round(p.size / 1024)} KB</> : null}
                        {p.url && <> · {p.url}</>}
                      </span>
                    </label>
                  ))}
                </fieldset>
                {b.words.map((w, i) => (
                  <p key={i} className="archive-word"><strong>{w.label} · </strong>
                    {w.text.slice(0, 400)}{w.text.length > 400 ? "…" : ""}</p>
                ))}
                {b.links.map((u) => <p key={u} className="archive-link">{u}</p>)}
                {b.attachments.length > 0 && (
                  <p className="dim">Attachments ({b.attachments.length}) ·
                    {b.attachments.map((a) => a.filename || a.digest.slice(0, 8)).join(", ")}</p>
                )}
              </article>
            );
          })}
          <p className="dim">Each destination saves your selection. Changes are saved as new versions.</p>
          <button className="primary" disabled={busy || !preview.targets.length || !!preview.missing.length || preview.records.some((b) => !b.selection.length)} onClick={send}>Archive to {preview.targets.length} {preview.targets.length === 1 ? "destination" : "destinations"}</button>
          <button onClick={() => setPreview(null)}>Cancel</button>
        </div>
      )}
      {shown.length > 0 && (
        <div className="archive-receipts">
          <h4>Archive receipts</h4>
          {shown.map((op) => (
            <div className="archive-target" key={op.id}>
              <strong>{KIND_LABEL[op.record.kind] || op.record.kind} {op.record.id.slice(0, 8)} v{op.record.version}</strong>
              <span>{op.target_display || op.target_kind} · {STATUS_LABEL[op.status] || op.status}
                {op.attempt > 1 ? ` · Attempt ${op.attempt}` : ""}</span>
              {op.receipt?.url && (
                <a className="archive-open" href={op.receipt.url} target="_blank" rel="noreferrer">Open in Notion</a>
              )}
              {op.receipt?.verified && op.receipt?.note?.path && <>
                <span className="dim">Vault · {op.receipt.note.path}</span>
                {op.target_display && <a href={"obsidian://open?vault=" + encodeURIComponent(op.target_display) + "&file=" + encodeURIComponent(op.receipt.note.path)}>
                  Open in Obsidian</a>}
              </>}
              {op.detail && <p className="archive-error">{op.detail}</p>}
              {op.needs_reauthorization && <button disabled={busy} onClick={() => reviewGrant(op)}>Review selection and authorize again</button>}
              {newGrant?.op === op.id && <div className="archive-preview">
                <strong>{newGrant.preview.targets[0].display} · {newGrant.preview.records[0].title}</strong>
                <p>{newGrant.preview.records[0].source} · {newGrant.preview.records[0].captured_at}
                  {newGrant.preview.records[0].tags.length > 0 && " · " + newGrant.preview.records[0].tags.join(", ")}</p>
                <ul>{newGrant.preview.records[0].parts.filter((p) => op.selection.includes(p.part_id)).map((p) =>
                  <li key={p.part_id}>{p.label} {p.filename || p.url || p.text}</li>)}</ul>
                <p>Resume using the existing receipt on this device. If the outcome is unknown, check the destination first.</p>
                <button disabled={busy} onClick={confirmGrant}>Resume on this device</button>
                <button disabled={busy} onClick={() => setNewGrant(null)}>Cancel</button>
              </div>}
              {!op.needs_reauthorization && op.status === "succeeded" && op.target_kind === "notion" &&
                <button disabled={busy} onClick={() => verifyPage(op)}>Read page again</button>}
              {!op.needs_reauthorization && op.status === "uncertain" && op.target_kind === "notion" && (
                <span className="archive-bind">
                  <input placeholder="Paste an existing page ID to link it"
                         value={bindPage[op.id] || ""}
                         onChange={(e) => setBindPage({ ...bindPage, [op.id]: e.target.value })} />
                  <button disabled={busy || !(bindPage[op.id] || "").trim()}
                          onClick={() => bind(op)}>Link existing page</button>
                </span>
              )}
              {!op.needs_reauthorization && (op.status === "failed" || op.status === "uncertain") && (
                <span>
                  <button disabled={busy} onClick={() => retry(op)}>
                    {op.status === "uncertain" && op.target_kind === "notion" ? "Check existing page" : "Retry destination"}
                  </button>
                </span>
              )}
            </div>
          ))}
          <button disabled={busy} onClick={refresh}>Refresh receipts</button>
        </div>
      )}
    </section>
  );
}
