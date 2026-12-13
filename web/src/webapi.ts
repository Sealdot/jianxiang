import { localFeed, localTimeline, type Timeline } from "./timeline";
import { api, scopedReadURL, type ItemPartKind } from "./data";
import { localItems, localBlob, setLocalFavorite, type LocalRecord } from "./localstore";
import { scopeHeaders, type Identity } from "./operations";

export type RecordKind = "items" | "captures" | "thoughts" | "cards";

export interface SearchHit {
  timeline?: Timeline;
  id: string;
  kind: RecordKind;
  type: string;
  types?: ItemPartKind[];
  title: string;
  at: string;
  source: string;
  field: string;
  snippet: string;
  version: number;
  favorite: boolean;
  part_id?: string | null;
  part_count?: number;
  original_url?: string;
  digest?: string | null;
  material_id?: string | null;
  original_version?: number | null;
  local?: boolean;
  preview_digest?: string | null;
  preview_part?: string;
}

export interface SearchQuery {
  pending?: boolean;
  q?: string;
  type?: string;
  source?: string;
  since?: string;
  until?: string;
  topic?: string;
  favorite?: boolean;
  limit?: number;
  offset?: number;
}

export interface SearchResult {
  items: SearchHit[];
  more: boolean;
}

const headers = (identity?: Identity | null) =>
  identity ? scopeHeaders(identity) : {};

export function calendarDay(value: Date) {
  const pad = (n: number) => String(n).padStart(2,"0");
  return [value.getFullYear(), pad(value.getMonth()+1), pad(value.getDate())].join("-");
}
export function queryDateBounds(params: SearchQuery) {
  const bounds: Record<string,string> = {};
  function midnight(day:string, next:number) {
    const [year,month,date] = day.split("-").map(Number);
    return new Date(year, month-1, date+next).toISOString();
  }
  if (params.since) bounds.from_instant = midnight(params.since,0);
  if (params.until) bounds.before = midnight(params.until,1);
  return bounds;
}

export function bindSearchOriginal<T extends SearchHit>(hit: T, scope: Identity): T {
  if (!hit.original_url?.startsWith("/api/")) return hit;
  const url = new URL(hit.original_url, window.location.origin);
  if (hit.part_id && /\/versions\/\d+$/.test(url.pathname))
    url.searchParams.set("read_part",hit.part_id);
  else if ((hit.kind === "thoughts" || hit.kind === "captures") && !hit.digest)
    url.searchParams.set("as_text","true");
  return {...hit, original_url: scopedReadURL(url.pathname + url.search, scope)};
}

export function search(
  params: SearchQuery,
  identity?: Identity | null,
): Promise<SearchResult> {
  const query = new URLSearchParams();
  for (const [k, v] of Object.entries(params))
    if (v !== undefined && v !== "" && v !== false) query.set(k, String(v));
  for (const [key,value] of Object.entries(queryDateBounds(params))) query.set(key,value);
  return api<SearchResult>("/api/search?" + query, {
    headers: headers(identity),
  }).then(page => identity ? {...page, items: page.items.map(hit => bindSearchOriginal(hit,identity))} : page);
}

export function setFavorite(
  kind: RecordKind,
  id: string,
  favorite: boolean,
  identity?: Identity | null,
) {
  return api<{ kind: string; id: string; favorite: boolean }>(
    `/api/favorites/${kind}/${id}`,
    { method: favorite ? "PUT" : "DELETE", headers: headers(identity) },
  );
}

// Every favorited record, paginated to exhaustion — no artificial cap. A
export async function favoriteStatus(kind: RecordKind, id: string, identity: Identity) {
  const reply=await api<{favorite:boolean}>("/api/favorites/"+kind+"/"+id,{headers:scopeHeaders(identity)});
  return reply.favorite;
}

export async function favoriteIds(
  identity?: Identity | null,
): Promise<Set<string>> {
  const out = new Set<string>();
  let offset = 0;
  for (;;) {
    const page = await search(
      { favorite: true, limit: 250, offset },
      identity,
    );
    for (const hit of page.items) out.add(hit.kind + "/" + hit.id);
    if (!page.more || page.items.length === 0) break;
    offset += page.items.length;
  }
  return out;
}

export const setLocalFav = setLocalFavorite;

export const hitRoute = (hit: Pick<SearchHit, "kind" | "id">) =>
  ({
    items: "item",
    captures: "capture",
    thoughts: "thought",
    cards: "card",
  })[hit.kind] +
  "/" +
  hit.id;

export const kindLabel: Record<string, string> = {
  items: "Item",
  captures: "Saved item",
  thoughts: "Thought",
  cards: "Card",
  mixed: "Mixed",
  text: "Text",
  link: "Link",
  image: "Image",
  pdf: "PDF",
  file: "File",
  thought: "Thought",
  book: "Book",
  method: "Method",
  ai: "AI product",
  other: "Knowledge card",
};

export function localToHit(r: LocalRecord, timeline = localTimeline(r)): SearchHit {
  const first = r.parts[0];
  const kinds = [...new Set(r.parts.map((p) => p.kind))];
  return {
    id: r.id,
    kind: "items",
    type: kinds.length > 1 ? "mixed" : (kinds[0] ?? "text"),
    types: kinds,
    title:
      (first?.text || first?.url || first?.filename || "Untitled item").slice(0, 160),
    at: r.captured_at,
    source: r.source,
    field: "Item",
    snippet: (first?.text || first?.url || first?.filename || "").slice(0, 180),
    version: 0,
    favorite: Boolean(
      (r as LocalRecord & { favorite?: boolean | number }).favorite,
    ),
    part_count: r.parts.length,
    local: true,
    timeline,
    preview_part: r.parts.find(p=>p.kind==="image" && p.digest)?.id,
  };
}

// The independent IndexedDB library is small and fully local: searching it
// scans the complete store, never a truncated page.
export function localSearch(
  records: LocalRecord[],
  params: SearchQuery,
): SearchHit[] {
  const q = (params.q || "").trim().toLowerCase();
  const matches: SearchHit[] = [];
  const timelines = localFeed(records);
  for (const record of records) {
    const hit = localToHit(record,timelines.get(record.id));
    if (params.pending && hit.timeline?.category !== "pending") continue;
    if (params.topic || (params.favorite && !hit.favorite)) continue;
    if (params.type && !(params.type==="mixed" ? hit.type==="mixed" : record.parts.some(p=>p.kind===params.type))) continue;
    const day=calendarDay(new Date(record.captured_at));
    if ((params.since && day<params.since) || (params.until && day>params.until) ||
        (params.source && params.source!==record.source)) continue;
    if (q) {
      const fields: {field:string;value?:string;part?:string}[]=[];
      for (const part of record.parts) {
        fields.push({field:"Original text",value:part.text,part:part.id},{field:"Link",value:part.url,part:part.id},
                    {field:"Original filename",value:part.filename,part:part.id});
      }
      fields.push({field:"Personal hint",value:record.clue},{field:"Source",value:record.source});
      for (const tag of record.tags || []) fields.push({field:"Tags",value:tag});
      const match=fields.find(f=>f.value?.toLowerCase().includes(q));
      if (!match || !match.value) continue;
      const pos=match.value.toLowerCase().indexOf(q);
      hit.field=match.field;
      hit.part_id=match.part;
      hit.snippet=match.value.slice(Math.max(0,pos-30),pos+q.length+60);
    }
    matches.push(hit);
  }
  return matches;
}

export async function localOriginal(part: string) {
  const row = await localBlob(part);
  return row ? URL.createObjectURL(row.blob) : "";
}
