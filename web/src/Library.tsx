import { CategoryMark } from "./TimelinePanel";
import { SemanticRecall } from "./SemanticRecall";
import { workspaceSession } from "./libraryScope";
import { MixedExport } from "./MixedExport";
import { useEffect, useMemo, useRef, useState } from "react";
import {
  Archive,
  CircleDashed,
  SlidersHorizontal,
  Check,
  ChevronRight,
  Download,
  FileText,
  Image as ImageIcon,
  Layers3,
  Link2,
  MessageSquare,
  Paperclip,
  Star,
} from "lucide-react";
import { date, newestFirst, previewURL } from "./data";
import { localBlob, type LocalRecord } from "./localstore";
import type { Identity } from "./operations";
import { Dialog } from "./Forms";
import { SelectionActions } from "./Workbench";
import type { Table } from "./operations";
import { ArchiveRecords } from "./ArchivePanel";
import {
  calendarDay, favoriteIds, favoriteStatus,
  hitRoute,
  kindLabel,
  localSearch,
  search,
  setFavorite,
  setLocalFav,
  type SearchHit,
  type SearchQuery,
} from "./webapi";
import "./library.css";

export interface FeedFilters {
  type: string;
  since: string;
  until: string;
  topic: string;
}
export const emptyFilters: FeedFilters = { type: "", since: "", until: "", topic: "" };
const TYPE_CHOICES = [
  ["", "All"],
  ["mixed", "Mixed"],
  ["text", "Text"],
  ["link", "Link"],
  ["image", "Image"],
  ["pdf", "PDF"],
  ["file", "File"],
  ["thought", "Thought"],
  ["book", "Books"],
  ["method", "Methods"],
  ["ai", "AI products"],
  ["other", "Knowledge card"],
];
const RANGE_CHOICES: [string, string][] = [
  ["", "All time"],
  ["today", "Today"],
  ["week", "Last 7 days"],
  ["month", "Last 30 days"],
];
function rangeDates(choice: string): [string, string] {
  const day = calendarDay;
  const now = new Date();
  if (choice === "today") return [day(now), day(now)];
  if (choice === "week") return [day(new Date(now.getFullYear(), now.getMonth(), now.getDate() - 6)), day(now)];
  if (choice === "month") return [day(new Date(now.getFullYear(), now.getMonth(), now.getDate() - 29)), day(now)];
  return ["", ""];
}

export interface TopicOption {
  id: string;
  name: string;
}

export function FilterBar({
  filters,
  change,
  topics,
}: {
  filters: FeedFilters;
  change: (f: FeedFilters) => void;
  topics: TopicOption[];
}) {
  const activeRange = !filters.since && !filters.until ? "" : RANGE_CHOICES.slice(1).find(([v]) => {
    const [since, until] = rangeDates(v);
    return filters.since === since && filters.until === until;
  })?.[0] || "custom";
  const [picked, setPicked] = useState(activeRange);
  const [custom, setCustom] = useState(activeRange === "custom");
  const chooseRange = (v: string) => {
    setPicked(v);
    if (v === "custom") {
      setCustom(true);
      return;
    }
    setCustom(false);
    const [since, until] = rangeDates(v);
    change({ ...filters, since, until });
  };
  return (
    <div className="filter-bar" role="group" aria-label="Filters">
      <div className="filters" aria-label="Type">
        {TYPE_CHOICES.map(([v, label]) => (
          <button
            key={v || "all"}
            aria-pressed={filters.type === v}
            onClick={() => change({ ...filters, type: v })}
          >
            {label}
          </button>
        ))}
      </div>
      <div className="filter-row">
        <select
          aria-label="Date range"
          value={custom ? "custom" : picked}
          onChange={(e) => chooseRange(e.target.value)}
        >
          {RANGE_CHOICES.map(([v, label]) => (
            <option key={v} value={v}>
              {label}
            </option>
          ))}
          <option value="custom">Custom dates</option>
        </select>
        {custom && (
          <>
            <input
              type="date"
              aria-label="Start date"
              value={filters.since}
              onChange={(e) => change({ ...filters, since: e.target.value })}
            />
            <span aria-hidden="true">—</span>
            <input
              type="date"
              aria-label="End date"
              value={filters.until}
              onChange={(e) => change({ ...filters, until: e.target.value })}
            />
          </>
        )}
        <select
          aria-label="Collection"
          value={filters.topic}
          onChange={(e) => change({ ...filters, topic: e.target.value })}
        >
          <option value="">All collections</option>
          {topics.map((t) => (
            <option key={t.id} value={t.id}>
              {t.name}
            </option>
          ))}
        </select>
      </div>
    </div>
  );
}

export function StarButton({
  hit,
  onToggle,
  compact,
}: {
  hit: SearchHit;
  onToggle: (hit: SearchHit, next: boolean) => void;
  compact?: boolean;
}) {
  const [busy, setBusy] = useState(false);
  return (
    <button
      type="button"
      className={"star-btn" + (hit.favorite ? " starred" : "")}
      aria-pressed={hit.favorite}
      aria-label={hit.favorite ? "Unstar" : "Star"}
      disabled={busy}
      onClick={(e) => {
        e.stopPropagation();
        e.preventDefault();
        setBusy(true);
        void Promise.resolve(onToggle(hit, !hit.favorite)).finally(() =>
          setBusy(false),
        );
      }}
    >
      <Star size={compact ? 15 : 17} fill={hit.favorite ? "currentColor" : "none"} />
      {!compact && (hit.favorite ? "Starred" : "Star")}
    </button>
  );
}

function TypeIcon({ hit }: { hit: SearchHit }) {
  const t = hit.type;
  if (hit.kind === "thoughts" || t === "thought" || t === "text")
    return <MessageSquare size={20} />;
  if (t === "link") return <Link2 size={20} />;
  if (t === "image") return <ImageIcon size={20} />;
  if (t === "pdf") return <FileText size={20} />;
  if (hit.kind === "cards" || ["book", "method", "ai", "other"].includes(t))
    return <Layers3 size={20} />;
  return <Paperclip size={20} />;
}

function HitPreview({ hit, card = false }: { hit: SearchHit; card?: boolean }) {
  const ref = useRef<HTMLSpanElement>(null);
  const [localURL, setLocalURL] = useState("");
  const [failed, setFailed] = useState("");
  const part = hit.preview_part;
  useEffect(() => {
    setLocalURL("");
    const node = ref.current;
    if (!node || !part) return;
    let live = true, objectURL = "";
    const read = () => {
      void localBlob(part).then(row => {
        if (live && row) {
          objectURL = URL.createObjectURL(row.blob);
          setLocalURL(objectURL);
        }
      }).catch(() => {});
    };
    const observer = typeof IntersectionObserver === "undefined" ? null : new IntersectionObserver(entries => {
      if (entries.some(entry => entry.isIntersecting)) { observer?.disconnect(); read(); }
    });
    if (observer) observer.observe(node); else read();
    return () => { live = false; observer?.disconnect(); if (objectURL) URL.revokeObjectURL(objectURL); };
  }, [part]);
  const url = hit.local ? localURL : hit.preview_digest ? previewURL(hit.preview_digest) : "";
  return <span ref={ref} className={(card ? "hit-card-icon" : "thumbnail") + " " + hit.type + (url && failed !== url ? " has-preview" : "")}>
    {url && failed !== url ? <img loading="lazy" decoding="async" alt="" src={url} onError={() => setFailed(url)} /> : <TypeIcon hit={hit} />}
  </span>;
}

function searchHitKey(hit: SearchHit) {
  return JSON.stringify([hit.kind, hit.id, hit.field, hit.part_id || ""]);
}

function timelineDate(value:string) {
  const at = new Date(value), today = new Date();
  if (calendarDay(at) === calendarDay(today))
    return at.toLocaleTimeString("en-US",{hour:"2-digit",minute:"2-digit",hourCycle:"h23"});
  today.setDate(today.getDate() - 1);
  if (calendarDay(at) === calendarDay(today)) return "Yesterday";
  return at.toLocaleDateString("en-US", {month:"short",day:"numeric",
    ...(at.getFullYear() === new Date().getFullYear() ? {} : {year:"numeric"})});
}

export function HitRow({
  hit,
  open,
  selectable,
  selected,
  onSelect,
  onToggle,
}: {
  hit: SearchHit;
  open: (hit: SearchHit) => void;
  selectable: boolean;
  selected: boolean;
  onSelect: (hit: SearchHit, on: boolean) => void;
  onToggle: (hit: SearchHit, next: boolean) => void;
}) {
  return (
    <div className={"hit-row" + (selected ? " selected" : "")}>
      {selectable && (
        <label className="hit-check" onClick={(e) => e.stopPropagation()}>
          <input
            type="checkbox"
            checked={selected}
            aria-label={"Select " + hit.title}
            onChange={(e) => onSelect(hit, e.target.checked)}
          />
        </label>
      )}
      <button className="hit-main" data-result={searchHitKey(hit)} onClick={() => open(hit)}>
        <time dateTime={hit.at} title={date(hit.at)}>{timelineDate(hit.at)}</time>
        <span className="row-copy">
          <strong>{hit.title}</strong>
          {hit.snippet && hit.snippet !== hit.title && hit.field !== "Item" && (
            <small className="hit-snippet"><em>{hit.field} · </em>{hit.snippet}</small>
          )}
          <small className="jx-row-meta">
            {hit.timeline ? <CategoryMark value={hit.timeline}/> :
              <span className="jx-category">{kindLabel[hit.type] || kindLabel[hit.kind]}</span>}
            <span>{hit.source}</span>
            {hit.timeline?.related.some(r => r.relation === "exact" || r.relation === "confirmed") && <span>Linked</span>}
            {(hit.part_count || 0) > 1 && <span>{hit.part_count} parts</span>}
          </small>
        </span>
        {(hit.preview_part || hit.preview_digest) && <HitPreview hit={hit} />}
        <ChevronRight className="muted" size={16} />
      </button>
      <span className="hit-actions">
        {hit.original_url && (
          <a
            className="icon-btn"
            href={hit.original_url}
            target="_blank"
            rel="noreferrer"
            aria-label="Open original"
            onClick={(e) => e.stopPropagation()}
          >
            <Download size={15} />
          </a>
        )}
        <StarButton hit={hit} onToggle={onToggle} compact />
      </span>
    </div>
  );
}

function HitCard({
  hit,
  open,
  selectable,
  selected,
  onSelect,
  onToggle,
}: Parameters<typeof HitRow>[0]) {
  return (
    <div className={"hit-card" + (selected ? " selected" : "")}>
      {selectable && (
        <label className="hit-check" onClick={(e) => e.stopPropagation()}>
          <input
            type="checkbox"
            checked={selected}
            aria-label={"Select " + hit.title}
            onChange={(e) => onSelect(hit, e.target.checked)}
          />
        </label>
      )}
      <button className="hit-card-main" data-result={searchHitKey(hit)} onClick={() => open(hit)}>
        <HitPreview hit={hit} card />
        <strong>{hit.title}</strong>
        {hit.snippet && (hit.snippet !== hit.title || hit.field !== "Item") && (
          <small className="hit-snippet">{hit.field !== "Item" && <em>{hit.field} · </em>}{hit.snippet}</small>
        )}
        <small className="hit-card-meta">
          {hit.timeline && <CategoryMark value={hit.timeline}/>} {hit.source} · {date(hit.at)}
          {hit.local ? " · Local" : ""}
        </small>
      </button>
      <span className="hit-actions">
        {hit.original_url && (
          <a
            className="icon-btn"
            href={hit.original_url}
            target="_blank"
            rel="noreferrer"
            aria-label="Open original"
            onClick={(e) => e.stopPropagation()}
          >
            <Download size={15} />
          </a>
        )}
        <StarButton hit={hit} onToggle={onToggle} compact />
      </span>
    </div>
  );
}

interface PageProps {
  identity?: Identity;
  localRecs: LocalRecord[];
  serverDown: boolean;
  open: (route: string) => void;
  refresh: () => void;
  topics: TopicOption[];
}

// Merges service hits with this origin's own library records — a synced local
// record disappears once the service reports the same id.
function mergeHits(remote: SearchHit[], locals: LocalRecord[], params: SearchQuery) {
  const remoteIds = new Set(remote.map((h) => h.id));
  const extra = localSearch(
    locals.filter((r) => !remoteIds.has(r.id)),
    params,
  );
  return [...remote, ...extra].sort((a, b) => newestFirst(a.at, b.at) || b.id.localeCompare(a.id) || b.kind.localeCompare(a.kind));
}

export function useFavorites(
  identity: Identity | undefined,
  localRecs: LocalRecord[],
  revision: number,
) {
  const [favs, setFavs] = useState<Set<string>>(new Set());
  useEffect(() => {
    let live = true;
    const base = new Set<string>();
    for (const r of localRecs)
      if ((r as LocalRecord & { favorite?: boolean | number }).favorite)
        base.add("items/" + r.id);
    if (!identity) {
      setFavs(base);
      return;
    }
    favoriteIds(identity)
      .then((remote) => {
        if (!live) return;
        for (const k of remote) base.add(k);
        setFavs(base);
      })
      .catch(() => live && setFavs(base));
    return () => {
      live = false;
    };
  }, [identity?.libraryId, identity?.serverInstanceId, localRecs, revision]);
  return favs;
}

// Star toggle for legacy detail pages (capture/thought/card) — same
// favorites contract as list rows. Disabled until state is known.
export function DetailStar({
  kind,
  id,
  identity,
  refresh,
}: {
  kind: "captures" | "thoughts" | "cards";
  id: string;
  identity?: Identity;
  refresh?: () => void;
}) {
  const [fav, setFav] = useState<boolean | undefined>();
  const [error, setError] = useState("");
  useEffect(() => {
    if (!identity) return;
    let live = true;
    favoriteStatus(kind,id,identity)
      .then(value => live && setFav(value))
      .catch(() => live && setFav(false));
    return () => {
      live = false;
    };
  }, [kind, id, identity?.libraryId, identity?.serverInstanceId]);
  const toggle = () => {
    if (fav === undefined || !identity) return;
    const next = !fav;
    setFav(next);
    setError("");
    setFavorite(kind, id, next, identity)
      .then(() => refresh?.())
      .catch((e) => {
        setFav(!next);
        setError(e instanceof Error ? e.message : "Could not update star");
      });
  };
  return (
    <span className="detail-star">
      <button
        className={"secondary" + (fav ? " starred" : "")}
        aria-pressed={fav}
        disabled={fav === undefined}
        onClick={toggle}
      >
        <Star size={15} fill={fav ? "currentColor" : "none"} />
        {fav ? "Starred" : "Star"}
      </button>
      {error && <span className="error">{error}</span>}
    </span>
  );
}

export function LibraryPage({
  mode,
  query,
  pendingQuery = false,
  identity,
  localRecs,
  serverDown,
  open,
  refresh,
  topics,
}: PageProps & { mode: "all" | "starred" | "search" | "pending"; query?: string; pendingQuery?: boolean }) {
  const filterKey = "feed-filters/" + mode;
  const [filters, setFilters] = useState<FeedFilters>(() => {
    try { return { ...emptyFilters, ...JSON.parse(workspaceSession().getItem(filterKey) || "{}") }; }
    catch { return emptyFilters; }
  });
  const results = useRef<HTMLElement>(null);
  const searchRequest = useRef(0);
  const loadingMore = useRef(false);
  const [view, setView] = useState(
    () => sessionStorage.getItem("jx-view") || "list",
  );
  const [selMode, setSelMode] = useState(false);
  const [sel, setSel] = useState<Set<string>>(new Set());
  const [hits, setHits] = useState<SearchHit[]>([]);
  const [more, setMore] = useState(false);
  const [loading, setLoading] = useState(true);
  const [completedQuery, setCompletedQuery] = useState("");
  const [error, setError] = useState("");
  const [advanced, setAdvanced] = useState(false);
  const [archiveSel, setArchiveSel] = useState(false);
  const pageSize = 60;
  const page = useRef(0);
  const params = useMemo<SearchQuery>(
    () => ({
      q: mode === "search" ? (query || "").trim() : "",
      type: filters.type || undefined,
      since: filters.since || undefined,
      until: filters.until || undefined,
      topic: filters.topic || undefined,
      favorite: mode === "starred" || undefined,
      pending: mode === "pending" || undefined,
      limit: pageSize,
    }),
    [mode, query, filters],
  );
  const queryKey = JSON.stringify(params);
  const waiting = pendingQuery || loading || completedQuery !== queryKey;
  const returnKey = "feed-return/" + mode + "/" + queryKey;
  function returnPosition(): { key: string; pages: number } | undefined {
    try { return JSON.parse(workspaceSession().getItem(returnKey) || "null") || undefined; }
    catch { return undefined; }
  }
  function openResult(hit: SearchHit) {
    workspaceSession().setItem(returnKey, JSON.stringify({ key: searchHitKey(hit), pages: page.current }));
    open(hitRoute(hit));
  }
  useEffect(() => {
    let live = true;
    searchRequest.current += 1;
    loadingMore.current = false;
    setLoading(true);
    page.current = 0;
    if (serverDown) {
      setHits(localSearch(localRecs, params));
      setCompletedQuery(queryKey);
      setMore(false);
      setLoading(false);
      setError("");
      return;
    }
    const restore = returnPosition();
    async function readPages() {
      const remote: SearchHit[] = [];
      let current = 0;
      let more = false;
      do {
        const res = await search({ ...params, offset: current * pageSize }, identity);
        if (!live) return;
        remote.push(...res.items);
        more = res.more;
        page.current = current++;
      } while (restore && more && current <= restore.pages && !remote.some(h => searchHitKey(h) === restore.key));
      setHits(mergeHits(remote, localRecs, params));
      setMore(more);
      setError("");
    }
    readPages()
      .catch((e) => {
        if (!live) return;
        setError(e.message || "Search is unavailable");
        setHits(localSearch(localRecs, params));
      })
      .finally(() => { if (live) { setCompletedQuery(queryKey); setLoading(false); } });
    return () => {
      live = false;
    };
  }, [params, serverDown, identity?.libraryId, identity?.serverInstanceId, localRecs]);
  useEffect(() => {
    if (waiting) return;
    const position = returnPosition();
    if (!position) return;
    const target = Array.from(results.current?.querySelectorAll<HTMLButtonElement>("button[data-result]") || [])
      .find(button => button.dataset.result === position.key);
    if (target) {
      target.focus({ preventScroll: true });
      target.scrollIntoView({ block: "nearest" });
      workspaceSession().removeItem(returnKey);
    }
  }, [hits, waiting, returnKey]);
  const loadMore = () => {
    if (loadingMore.current) return;
    loadingMore.current = true;
    const request = searchRequest.current;
    const next = page.current + 1;
    search({ ...params, offset: next * pageSize }, identity)
      .then((res) => {
        if (request !== searchRequest.current) return;
        page.current = next;
        setHits((old) => {
          const seen = new Set(old.map(searchHitKey));
          return [...old, ...res.items.filter((h) => !seen.has(searchHitKey(h)))];
        });
        setMore(res.more);
      })
      .catch(e => { if (request === searchRequest.current) setError(e.message || "Could not load more results"); })
      .finally(() => { if (request === searchRequest.current) loadingMore.current = false; });
  };
  const toggle = (hit: SearchHit, next: boolean) => {
    const apply = () =>
      setHits((old) =>
        old.map((h) =>
          h.kind === hit.kind && h.id === hit.id ? { ...h, favorite: next } : h,
        ),
      );
    const undo = () =>
      setHits((old) =>
        old.map((h) =>
          h.kind === hit.kind && h.id === hit.id
            ? { ...h, favorite: hit.favorite }
            : h,
        ),
      );
    apply();
    const task = hit.local
      ? setLocalFav(hit.id, next)
      : setFavorite(hit.kind, hit.id, next, identity);
    return task.then(refresh).catch((e: unknown) => {
      undo();
      setError(e instanceof Error ? e.message : "Could not update star");
    });
  };
  const onSelect = (hit: SearchHit, on: boolean) =>
    setSel((old) => {
      const next = new Set(old);
      if (on) next.add(hit.kind + "/" + hit.id);
      else next.delete(hit.kind + "/" + hit.id);
      return next;
    });
  const selected = Array.from(new Map(
    hits.filter((hit) => sel.has(hit.kind + "/" + hit.id)).map((hit) => [hit.kind + "/" + hit.id, hit]),
  ).values());
  const localSelection = selected.filter((hit) => hit.local);
  const remoteSelection = selected.filter((hit) => !hit.local);
  const batchFav = (next: boolean) => {
    for (const h of selected) void toggle(h, next);
    setSel(new Set());
    setSelMode(false);
  };
  const viewToggle = (v: string) => {
    setView(v);
    sessionStorage.setItem("jx-view", v);
  };
  function preview(hit: SearchHit) {
    if (params.q || !hit.timeline?.summary) return hit;
    return {...hit,title:hit.timeline.summary,snippet:""};
  }
  const heading = {all:"Recent captures", starred:"Starred", pending:"To sort", search:"Search results"}[mode];
  const filtered = Object.values(filters).some(Boolean);
  const pending = hits.filter(h => h.timeline?.category === "pending").length;
  const changeFilters = (value:FeedFilters) => {
    workspaceSession().setItem(filterKey, JSON.stringify(value));
    setFilters(value);
  };
  return (
    <section aria-label={heading} ref={results} className="jx-feed">
      <div className="jx-feed-title">
        <h1>{heading}</h1>
        <div className="feed-controls">
          {mode !== "all" && <button onClick={() => open("all")}>View all</button>}
          {mode === "all" && <>
            <button aria-label="Starred" title="Starred" onClick={() => open("starred")}><Star size={17}/></button>
            <button onClick={() => open("pending")} className="feed-pending"><CircleDashed size={16}/> To sort
              {!waiting && !filtered && !more && pending > 0 && <b>{pending}</b>}
            </button>
          </>}
          <button aria-label="Filters and bulk actions" title="Filters and bulk actions" aria-expanded={advanced}
            className={filtered || advanced ? "active" : ""} onClick={() => setAdvanced(!advanced)}>
            <SlidersHorizontal size={17}/>
          </button>
        </div>
      </div>
      {(advanced || filtered || selMode) && <div className="feed-tools">
        {advanced && <FilterBar filters={filters} change={changeFilters} topics={topics}/>}
        <div className="page-tools">
          {filtered && <button onClick={() => changeFilters(emptyFilters)}>Clear filters</button>}
          {advanced && <span className="view-toggle" role="group" aria-label="View">
            <button aria-pressed={view === "list"} onClick={() => viewToggle("list")}>List</button>
            <button aria-pressed={view === "cards"} onClick={() => viewToggle("cards")}>Card</button>
          </span>}
          {(advanced || selMode) && <button className={selMode ? "primary" : "secondary"}
            aria-pressed={selMode} onClick={() => {setSelMode(!selMode);setSel(new Set());}}>
            <Check size={15}/>{selMode ? "Done" : "Select"}
          </button>}
        </div>
      </div>}
      {!waiting && selMode && sel.size > 0 && (
        <>
          <div className="selection-bar" role="toolbar" aria-label="Bulk actions">
            <span>{sel.size} selected</span>
            <button onClick={() => batchFav(true)}>
              <Star size={14} /> Star
            </button>
            <button onClick={() => batchFav(false)}>Unstar</button>
            <button onClick={() => setArchiveSel(true)}>
              <Archive size={14} /> Archive…
            </button>
          </div>
          {(() => {
            const legacy = selected
              .filter((h) => h.kind !== "items" && !h.local)
              .map((h) => ({ kind: h.kind as Table, id: h.id }));
            const mixed = selected.filter(h=>h.kind==="items" && !h.local).map(h=>h.id);
            return (
              <>
                {legacy.length > 0 && <SelectionActions items={legacy} />}
                {mixed.length > 0 && <MixedExport items={mixed} />}
              </>
            );
          })()}
        </>
      )}
      {error && <p className="error">{error}</p>}
      {waiting ? (
        <p className="dim">Loading…</p>
      ) : hits.length === 0 ? (
        <div className="timeline-empty">
          {mode === "all" && !filtered ? <>
            <FileText size={28} strokeWidth={1.4}/>
            <h2>Capture now, organize later</h2>
            <p>Write a thought above and press Enter. Jianxiang sorts clear matches and leaves the rest in To sort.</p>
          </> : <p>{mode === "search" || filtered ? "No matches. Try another term or broaden the type or date range."
            : mode === "pending" ? "Nothing left to sort."
            : "No starred items yet. Star any item to see it here."}</p>}
        </div>
      ) : view === "cards" ? (
        <div className="hit-grid">
          {hits.map((h) => (
            <HitCard
              key={searchHitKey(h)}
              hit={preview(h)}
              open={openResult}
              selectable={selMode}
              selected={sel.has(h.kind + "/" + h.id)}
              onSelect={onSelect}
              onToggle={toggle}
            />
          ))}
        </div>
      ) : (
        <div className="hit-list">
          {hits.map((h) => (
            <HitRow
              key={searchHitKey(h)}
              hit={preview(h)}
              open={openResult}
              selectable={selMode}
              selected={sel.has(h.kind + "/" + h.id)}
              onSelect={onSelect}
              onToggle={toggle}
            />
          ))}
        </div>
      )}
      {mode === "search" && query?.trim() && !pendingQuery && !serverDown && identity && (
        <SemanticRecall key={JSON.stringify([query, filters, identity.libraryId, identity.serverInstanceId])}
          query={query} filters={params} identity={identity} open={open} />
      )}
      {more && !serverDown && (
        <p className="load-more">
          <button className="secondary" onClick={loadMore}>
            Load more results
          </button>
        </p>
      )}
      {archiveSel && (
        <Dialog title="Archive selected items" close={() => setArchiveSel(false)}>
          {localSelection.length > 0 && (
            <div>
              <p>Local items · {localSelection.length}. Open <a href="#recovery" onClick={() => setArchiveSel(false)}>Sync & recovery</a> to choose a library before archiving them.</p>
              <ul>{localSelection.map((hit) => <li key={hit.kind + "/" + hit.id}>{hit.title}</li>)}</ul>
            </div>
          )}
          {remoteSelection.length > 0 && <>
            {localSelection.length > 0 && <p>Synced items to archive · {remoteSelection.length}.</p>}
            <ArchiveRecords records={remoteSelection.map((hit) => ({
              id: hit.id, kind: hit.kind, version: hit.version,
            }))} />
          </>}
        </Dialog>
      )}
    </section>
  );
}
