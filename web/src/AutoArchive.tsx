import { useEffect, useState } from "react";
import { api, json, newID } from "./data";
import { activeScope } from "./libraryScope";

interface Target {
  id: string; kind: "notion" | "obsidian"; display: string;
  revision: number; status: string;
}
interface Operation {
  id: string; status: string; phase: string; remote_ref: string | null;
  detail: string; origin?: string;
  record: { kind: string; id: string; version: number };
  receipt: { url?: string; note?: { path?: string } } | null;
}
interface Rule {
  id: string; status: "enabled" | "paused" | "revoked"; device: string;
  target: string; target_revision: number; target_status: string;
  target_display: string; target_kind: string; target_live_revision: number | null;
  source: string; part_kinds: string[]; match_kinds: string[] | null;
  sensitive: string[]; limit: number; enqueued: number;
  boundary: number; authorized_at: string;
  deliveries: Record<string, number>;
  created: string; updated: string; can_manage: boolean; device_active: boolean; hold_reason: string;
}

const CATEGORY_LABEL: Record<string, string> = {
  text: "Original text", link: "Source link", image: "Image", pdf: "PDF", file: "File",
};
const SENSITIVE_LABEL: Record<string, string> = {
  clue: "Personal hint", tags: "Tags",
};
const STATUS_LABEL: Record<string, string> = {
  enabled: "Enabled", paused: "Paused", revoked: "Revoked",
};
const OP_LABEL: Record<string, string> = {
  pending: "Queued", running: "In progress", succeeded: "Archived",
  failed: "Failed", uncertain: "Needs confirmation",
};

function localTime(value: string) {
  const date = new Date(value);
  return Number.isFinite(date.getTime()) ? date.toLocaleString(undefined, {
    year: "numeric", month: "2-digit", day: "2-digit", hour: "2-digit", minute: "2-digit", second: "2-digit",
    timeZoneName: "short",
  }) : "Needs review";
}

export function AutoArchive({ targets }: { targets: Target[] }) {
  const [rules, setRules] = useState<Rule[]>([]);
  const [error, setError] = useState("");
  const [busy, setBusy] = useState(false);
  const [target, setTarget] = useState("");
  const [source, setSource] = useState("");
  const [kinds, setKinds] = useState<Set<string>>(new Set());
  const [sensitive, setSensitive] = useState<Set<string>>(new Set());
  const [match, setMatch] = useState<Set<string>>(new Set());
  const [limit, setLimit] = useState(50);
  const [consent, setConsent] = useState<{ scope: string; id: string } | null>(null);
  const [resume, setResume] = useState("");
  const [loaded, setLoaded] = useState(false);
  const library = activeScope();
  const chosen = targets.find((t) => t.id === target);
  const [open, setOpen] = useState<Record<string, Operation[]>>({});

  const load = () => {
    return api<Rule[]>("/api/knowledge/auto/rules").then((items) => {
      setRules(items); setLoaded(true);
    }).catch((e: Error) => setError(e.message));
  };
  useEffect(() => { load(); }, []);
  const scope = JSON.stringify([library.libraryId, library.serverInstanceId, target, chosen?.revision,
    source.trim(), [...kinds].sort(), [...sensitive].sort(), [...match].sort(), limit]);
  const confirmed = consent?.scope === scope;

  const toggle = (set: Set<string>, v: string, apply: (s: Set<string>) => void) => {
    const next = new Set(set);
    if (next.has(v)) next.delete(v); else next.add(v);
    apply(next);
  };

  const canCreate = !!chosen && chosen.status === "active" && source.trim().length > 0 && kinds.size > 0
    && confirmed && limit >= 1 && limit <= 100;

  async function create() {
    if (!canCreate || !chosen || !consent) return;
    setBusy(true); setError("");
    try {
      await api("/api/knowledge/auto/rules", json("POST", {
        authorization_id: consent.id, target_revision: chosen.revision, target: chosen.id, source: source.trim(),
        part_kinds: [...kinds].sort(),
        match_kinds: match.size ? [...match].sort() : null,
        sensitive: [...sensitive].sort(), limit, confirmed: true,
      }));
      setSource(""); setSensitive(new Set()); setMatch(new Set()); setKinds(new Set());
      setConsent(null); load();
    } catch (e) { setError((e as Error).message); }
    setBusy(false);
  }
  async function act(rule: Rule, action: "pause" | "resume" | "revoke") {
    setBusy(true); setError("");
    try {
      if (action === "revoke")
        await api(`/api/knowledge/auto/rules/${rule.id}`, { method: "DELETE" });
      else
        await api(`/api/knowledge/auto/rules/${rule.id}/${action}`, json("POST", action === "resume" ? { confirmed: true, target_revision: rule.target_revision } : {}));
      setResume(""); await load();
    } catch (e) { setError((e as Error).message); }
    setBusy(false);
  }
  async function deliveries(rule: Rule, refresh = false) {
    if (open[rule.id] && !refresh) {
      setOpen((prev) => {
        const next = { ...prev };
        delete next[rule.id];
        return next;
      });
      return;
    }
    try {
      const path = "/api/knowledge/auto/rules/" + rule.id;
      const [ops, current] = await Promise.all([api<Operation[]>(path + "/deliveries"), api<Rule>(path)]);
      setOpen((prev) => ({ ...prev, [rule.id]: ops }));
      setRules((prev) => prev.map((item) => item.id === current.id ? current : item));
    } catch (e) { setError((e as Error).message); }
  }

  return <section className="auto-archive">
    <h3>Auto-archive</h3>
    {loaded && !rules.some((r) => r.status === "enabled") && <p>Off</p>}
    <p className="auto-hint">
      Authorize a destination to receive new items from a specific source. Set the content and item limit for each rule.
    </p>
    {error && <p className="error">{error}</p>}

    {rules.length > 0 && <ul className="auto-rules">
      {rules.map((r) => <li key={r.id} className={`auto-rule auto-${r.status}`}>
        <div className="auto-rule-head">
          <b>{r.target_display || r.target}</b>
          <span className="auto-badge">{STATUS_LABEL[r.status] || r.status}</span>
          {!r.device_active && <span>The authorized device is no longer active</span>}
          {r.target_status !== "active" && <span className="auto-badge warn">Destination · {r.target_status === "revoked" ? "Revoked" : "Changed"}</span>}
          {r.target_status === "active" && r.target_live_revision !== r.target_revision &&
            <span className="auto-badge warn">Destination updated (locked to r{r.target_revision})</span>}
        </div>
        <div className="auto-rule-meta">
          Source “{r.source}” · Fields {r.part_kinds.map((k) => CATEGORY_LABEL[k] || k).join("/")}
          {r.sensitive.length > 0 && <> · Include {r.sensitive.map((k) => SENSITIVE_LABEL[k] || k).join("/")}</>}
          {r.match_kinds && <> · Limit to {r.match_kinds.map((k) => CATEGORY_LABEL[k] || k).join("/")}</>}
          {" "}· Queued {r.enqueued}/{r.limit} · Authorized <time dateTime={r.authorized_at}>{localTime(r.authorized_at)}</time>
        </div>
        {r.hold_reason && <p>{r.hold_reason}</p>}
        <div className="auto-rule-actions">
          {r.can_manage && r.status === "enabled" && <button disabled={busy} onClick={() => act(r, "pause")}>Pause</button>}
          {r.can_manage && r.status === "paused" && r.target_status === "active" &&
            r.target_revision === r.target_live_revision &&
            <button disabled={busy} onClick={() => setResume(r.id)}>Resume rule</button>}
          {r.can_manage && r.status !== "revoked" && <button disabled={busy} onClick={() => act(r, "revoke")}>Revoke</button>}
          <button disabled={busy} onClick={() => deliveries(r)}>
            {open[r.id] ? "Hide receipts" : "View receipts"}
          </button>
          {open[r.id] && <button disabled={busy} onClick={() => deliveries(r, true)}>Refresh receipts</button>}
        </div>
        {resume === r.id && <div className="auto-consent">
          <p>Resume sending queued items and new matching items to “{r.target_display}” with the fields above. Items captured during the pause will be skipped. Remaining quota · {r.limit - r.enqueued}. Review any unconfirmed deliveries separately.</p>
          <button disabled={busy} onClick={() => act(r, "resume")}>Confirm and resume</button>
          <button onClick={() => setResume("")}>Cancel</button>
        </div>}
        {open[r.id] && <ul className="auto-ops">
          {open[r.id].length === 0 && <li>No queued items</li>}
          {open[r.id].map((o) => <li key={o.id}>
            {OP_LABEL[o.status] || o.status} · {o.record.id.slice(0, 8)}…
            {o.receipt?.url && <> · <a href={o.receipt.url} target="_blank" rel="noreferrer">Open page</a></>}
            {o.receipt?.note?.path && <> · {o.receipt.note.path}</>}
            {o.detail && <em> · {o.detail}</em>}
          </li>)}
        </ul>}
      </li>)}
    </ul>}

    <details><summary>Add auto-archive rule</summary>
    <fieldset className="auto-form" onChangeCapture={(e) => {
      if (!(e.target instanceof HTMLInputElement && e.target.dataset.confirm === "true")) setConsent(null);
    }}>
      <legend>Scope and content</legend>
      {!targets.some((t) => t.status === "active") && <p>Register an archive destination above first.</p>}
      <label>Destination
        <select aria-label="Auto-archive destination" value={target} onChange={(e) => setTarget(e.target.value)}>
          <option value="">Choose a registered destination</option>
          {targets.filter((t) => t.status === "active").map((t) =>
            <option key={t.id} value={t.id}>{t.display || t.id} ({t.kind} r{t.revision})</option>)}
        </select>
      </label>
      <label>Source (exact name required)
        <input value={source} onChange={(e) => setSource(e.target.value)}
               list="jx-auto-known-sources" placeholder="Enter or choose a source" maxLength={100}/>
        <datalist id="jx-auto-known-sources">
          {["Mac Quick Capture", "iPhone Quick Capture", "iPhone Share", "Web Capture"].map((name) => <option key={name} value={name} />)}
        </datalist>
      </label>
      <fieldset className="auto-group"><legend>Fields to archive</legend>
        {Object.entries(CATEGORY_LABEL).map(([k, label]) =>
          <label key={k}><input type="checkbox" checked={kinds.has(k)}
            onChange={() => toggle(kinds, k, setKinds)}/>{label}</label>)}
      </fieldset>
      <fieldset className="auto-group"><legend>Only include items containing these types (optional)</legend>
        {Object.entries(CATEGORY_LABEL).map(([k, label]) =>
          <label key={k}><input type="checkbox" checked={match.has(k)}
            onChange={() => toggle(match, k, setMatch)}/>{label}</label>)}
      </fieldset>
      <fieldset className="auto-group"><legend>Additional fields</legend>
        {Object.entries(SENSITIVE_LABEL).map(([k, label]) =>
          <label key={k}><input type="checkbox" checked={sensitive.has(k)}
            onChange={() => toggle(sensitive, k, setSensitive)}/>{label}</label>)}
      </fieldset>
      <label>Maximum items (1–100)
        <input type="number" min={1} max={100} value={limit}
               onChange={(e) => setLimit(Math.max(1, Math.min(100, Number(e.target.value) || 1)))}/>
      </label>
      {chosen && source.trim() && kinds.size > 0 && <div className="auto-consent">
        <b>Confirm authorization</b>
        <p>Archive new items from “{source.trim()}” to {chosen.display || chosen.id} ({chosen.kind}, revision {chosen.revision}).
           {match.size > 0 && <>Only include items with {[...match].map((k) => CATEGORY_LABEL[k]).join(", ")} content.</>}
           Include {[...kinds].map((k) => CATEGORY_LABEL[k]).concat([...sensitive].map((k) => SENSITIVE_LABEL[k])).join(", ")}, plus item ID, version, source, and capture time. Item limit · {limit}.</p>
        <p>Only new items captured and first submitted after activation are eligible. Imports of older items, edits, and later recognition results do not trigger archiving.</p>
        <details><summary>Review library and destination IDs</summary>
          <p>Library {library.libraryId}<br/>Instance {library.serverInstanceId}<br/>Destination {chosen.id}</p>
        </details>
        <label><input type="checkbox" data-confirm="true" checked={confirmed}
          onChange={(e) => setConsent(e.target.checked ? { scope, id: newID() } : null)}/>I checked the scope and destination and agree to enable this rule</label>
      </div>}
      <button disabled={!canCreate || busy} onClick={create}>Enable rule</button>
    </fieldset></details>
  </section>;
}
