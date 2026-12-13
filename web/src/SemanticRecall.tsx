import { useEffect, useRef, useState } from "react";
import { ChevronRight, Download, Sparkles } from "lucide-react";
import { api } from "./data";
import { scopeHeaders, type Identity } from "./operations";
import { bindSearchOriginal, hitRoute, kindLabel, queryDateBounds, type SearchHit } from "./webapi";

export interface SemanticFilters {
  type?: string;
  source?: string;
  since?: string;
  until?: string;
  topic?: string;
  favorite?: boolean;
}

export interface SemanticScope {
  records: number;
  fields: number;
  limit: number;
  model?: string | null;
  elapsed_ms?: number | null;
  capped?: boolean;
  embedded?: number;
  skipped_other_language?: number;
  min_score?: number;
}

export interface SemanticHit extends SearchHit {
  score: number;
}

export interface SemanticReply {
  status: "ok" | "unavailable" | "timeout" | "busy" | "error";
  reason?: string;
  items: SemanticHit[];
  scope?: SemanticScope;
}

export function SemanticRecall({
  query,
  filters,
  identity,
  open,
  onResults,
}: {
  query: string;
  filters?: SemanticFilters;
  identity?: Identity;
  open: (route: string) => void;
  onResults?: (reply: SemanticReply) => void;
}) {
  const [reply, setReply] = useState<SemanticReply | null>(null);
  const [busy, setBusy] = useState(false);
  const [notice, setNotice] = useState("");
  const abort = useRef<AbortController | null>(null);
  const run = () => {
    const q = query.trim();
    if (!q || busy) return;
    abort.current?.abort();
    const controller = new AbortController();
    abort.current = controller;
    setBusy(true);
    setNotice("");
    const params = new URLSearchParams({ q });
    for (const [k, v] of Object.entries({type: filters?.type, source: filters?.source, since: filters?.since, until: filters?.until, topic: filters?.topic, favorite: filters?.favorite}))
      if (v !== undefined && v !== "" && v !== false) params.set(k, String(v));
    for (const [key, value] of Object.entries(queryDateBounds(filters || {}))) params.set(key, value);
    api<SemanticReply>("/api/semantic?" + params, {
      headers: identity ? scopeHeaders(identity) : {},
      signal: controller.signal,
    })
      .then((result) => {
        if (controller.signal.aborted) return;
        const bound = identity ? {...result, items: result.items.map(hit => bindSearchOriginal(hit,identity))} : result;
        setReply(bound);
        onResults?.(bound);
      })
      .catch((e) => {
        if (controller.signal.aborted) return;
        setReply({ status: "error", reason: "request_failed", items: [] });
        setNotice(e instanceof Error ? e.message : "Could not send the request");
      })
      .finally(() => !controller.signal.aborted && setBusy(false));
  };
  useEffect(() => () => abort.current?.abort(), []);
  const hits = reply?.items || [];
  const scope = reply?.scope;
  return (
    <section className="semantic-recall" aria-label="Search by meaning">
      <div style={{ display: "flex", gap: 10, alignItems: "center", flexWrap: "wrap", marginBottom: 8 }}>
        <button
          className="secondary"
          aria-pressed={busy}
          disabled={!query.trim() || busy}
          onClick={run}
        >
          <Sparkles size={15} />
          {busy ? "Comparing meanings…" : "Search by meaning"}
        </button>
        <span className="dim">
          Use the local model to find related text and hints (beta)
        </span>
      </div>
      {reply?.status === "unavailable" && (
        <p className="dim">
          Local semantic search is unavailable ({reply.reason === "model_unavailable" ? "missing system model" : "semantic search tool has not been built"}). You can still use exact search above.
        </p>
      )}
      {reply?.status === "timeout" && (
        <p className="dim">
          Semantic search timed out. Choose fewer types or a shorter date range and try again.
          <button className="text-button" onClick={run}>Retry</button>
        </p>
      )}
      {reply?.status === "busy" && (
        <p className="dim">A semantic search is already running. Try again later.</p>
      )}
      {reply?.status === "error" && (
        <p className="error">Semantic search failed · {notice || reply.reason || "Unknown error"}</p>
      )}
      {reply?.status === "ok" && scope && (
        <p className="dim">
          Recent items · {scope.records} · Fields · {scope.fields} · Processed locally · {scope.embedded ?? 0}
          {scope.model ? ` (${scope.model})` : ""}
          {!!scope.skipped_other_language && ` · Fields skipped due to language · ${scope.skipped_other_language}`}
          {typeof scope.elapsed_ms === "number" && ` · ${scope.elapsed_ms} ms`}
          {scope.capped ? " · Sample limit reached" : ""}.
        </p>
      )}
      {reply?.status === "ok" &&
        (hits.length === 0 ? (
          <p className="dim">No close matches in this selection.</p>
        ) : (
          <div className="hit-list">
            {hits.map((h) => (
              <div className="hit-row" key={h.kind + "/" + h.id + "/" + h.field + "/" + (h.part_id || h.material_id || "")}>
                <button className="hit-main" onClick={() => open(hitRoute(h))}>
                  <span className={"thumbnail " + h.type}>
                    <Sparkles size={18} />
                  </span>
                  <span className="row-copy">
                    <strong>{h.title}</strong>
                    <small>
                      {kindLabel[h.kind]} · {h.source}
                      <i /> Similarity {h.score.toFixed(2)}
                    </small>
                    {h.snippet && (
                      <small className="hit-snippet">
                        <em>{h.field} · </em>
                        {h.snippet}
                      </small>
                    )}
                  </span>
                  <ChevronRight className="muted" size={16} />
                </button>
                {h.original_url && (
                  <span className="hit-actions">
                    <a
                      className="icon-btn"
                      href={h.original_url}
                      target="_blank"
                      rel="noreferrer"
                      aria-label="Open original"
                    >
                      <Download size={15} />
                    </a>
                  </span>
                )}
              </div>
            ))}
          </div>
        ))}
    </section>
  );
}
