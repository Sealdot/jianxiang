import { activeScope, confirmScope, LOCAL, isLocal, scopeKey, type Identity } from "./libraryScope";
import { useEffect, useState } from "react";

export function recordTags(raw: unknown): string[] {
  try {
    const values = typeof raw === "string" ? JSON.parse(raw) : raw;
    return Array.isArray(values) ? values.filter((value): value is string => typeof value === "string") : [];
  } catch { return []; }
}
export interface Editable { version:number; clue:string; tags:string; deleted:number }
export interface Capture extends Editable {
  caption:string; annotation:string;
  id: string;
  kind: "image" | "link" | "text";
  source: string;
  captured_at: string;
  url: string | null;
  digest: string | null;
  filename: string | null;
  candidate: string | null;
  ocr_status: string;
  ocr_text: string | null;
  content_status: string;
  content_message: string | null;
  original_text: string | null;
  card_id: string | null;
  card_title: string | null;
  summary_status: string;
  summary: string | null;
}
export interface Thought extends Editable {
  edited_text:string;
  id: string;
  text: string;
  source: string;
  captured_at: string;
  card_id: string | null;
  capture_id: string | null;
  linked_card_id: string | null;
  card_title: string | null;
}
export interface Card extends Editable {
  id: string;
  title: string;
  kind: string;
  reading: string;
  purchase: string;
  created_at: string;
  cover?: string | null;
  source_count?: number;
  summary: string | null;
  summary_status: string;
}
export interface Material {
  source:string;version:number;created_at:string;
  id: string;
  kind: string;
  text: string | null;
  digest: string | null;
  filename: string | null;
}
export interface Library {
  totals?:{captures:number;thoughts:number;cards:number};
  captures: Capture[];
  cards: Card[];
  thoughts: Thought[];
}
export interface FullCard extends Card {
  captures: Capture[];
  thoughts: Thought[];
}
export interface FullCapture extends Capture {
  materials: Material[];
  thoughts: Thought[];
}

export const kinds: Record<string, string> = {
  book: "Book",
  method: "Method",
  ai: "AI product",
  other: "Knowledge card",
};
export const readings: Record<string, string> = {
  want: "Want to read",
  reading: "Reading",
  finished: "Finished",
};
export const purchases: Record<string, string> = {
  unset: "Not set",
  want: "Want to buy",
  bought: "Purchased",
};
export function newestFirst(left: string, right: string) {
  const a = Date.parse(left), b = Date.parse(right);
  if (!Number.isFinite(a)) return Number.isFinite(b) ? 1 : 0;
  return Number.isFinite(b) ? b - a : -1;
}

export const date = (stamp: string) =>
  new Intl.DateTimeFormat("en-US", {
    year: "numeric",
    month: "2-digit",
    day: "2-digit",
    hour: "2-digit",
    minute: "2-digit",
    hourCycle: "h23",
  }).format(new Date(stamp));
export function scopedReadURL(path: string, scope: Identity = activeScope()) {
  if (!path.startsWith("/api/") || isLocal(scope)) return path;
  const url = new URL(path, window.location.origin);
  if (!url.searchParams.has("jx_library") && !url.searchParams.has("jx_instance")) {
    url.searchParams.set("jx_library",scope.libraryId);
    url.searchParams.set("jx_instance",scope.serverInstanceId);
  }
  return url.pathname + url.search;
}
export const fileURL = (digest: string) => scopedReadURL("/api/files/" + digest);
export const previewURL = (digest: string) => scopedReadURL("/api/previews/" + digest);
export const captureTitle = (c: Capture) =>
  c.caption || c.card_title || c.candidate || c.url || c.filename || c.original_text?.slice(0,50) || "Untitled item";
export const status = (c: Capture) =>
  c.content_status === "partial" ? "Partial content" : c.content_status === "cancelled" || c.ocr_status === "cancelled" ? "Processing canceled" : c.content_status === "processing" || c.ocr_status === "processing" ? "Processing" : c.content_status === "missing"
    ? "Needs more detail"
    : c.content_status === "supplemented"
      ? "Material added"
      : c.card_id
        ? "Archived"
        : c.ocr_status === "pending"
          ? "Recognizing text"
          : c.content_status === "pending"
            ? "Loading"
            : "Needs review";
export const go = (route: string) => {
  window.location.hash = route;
};
export function newID() {
  if (typeof crypto.randomUUID === "function") return crypto.randomUUID();
  const b = crypto.getRandomValues(new Uint8Array(16));
  b[6] = (b[6] & 15) | 64;
  b[8] = (b[8] & 63) | 128;
  const hex = Array.from(b, (n) => n.toString(16).padStart(2, "0")).join("");
  return [
    hex.slice(0, 8),
    hex.slice(8, 12),
    hex.slice(12, 16),
    hex.slice(16, 20),
    hex.slice(20),
  ].join("-");
}
export class ApiError extends Error { constructor(public status:number,message:string,public retryAt=0){super(message)} }
export async function api<T>(
  path: string,
  options: RequestInit = {},
): Promise<T> {
  const oldScope = activeScope();
  const needsLibrary = path.startsWith("/api/") && path !== "/api/health" && path !== "/api/pair";
  if (needsLibrary && isLocal(oldScope)) throw new ApiError(401, "Using a local library.");
  const headers = new Headers(options.headers);
  if (needsLibrary) {
    if (!headers.has("X-JX-Library")) headers.set("X-JX-Library",oldScope.libraryId);
    if (!headers.has("X-JX-Instance")) headers.set("X-JX-Instance",oldScope.serverInstanceId);
  }
  const res = await fetch(path, {...options,headers});
  if (!res.ok) {
    if (res.status === 401 && activeScope() === oldScope) {
      confirmScope(LOCAL);
      window.dispatchEvent(new Event("jx-unauthorized"));
    }
    const body = await res.json().catch(() => ({}));
    if (res.status===409 && activeScope()===oldScope && typeof body.detail==="string" && body.detail.toLowerCase().includes("instance has changed"))
      confirmScope(LOCAL);
    const delay = res.headers.get("Retry-After");
    const retryAt = !delay ? 0 : /^\d+$/.test(delay) ? Date.now() + Number(delay)*1000 : Date.parse(delay) || 0;
    throw new ApiError(res.status,
      typeof body.detail === "string"
        ? body.detail
        : "Submission failed. Check your input and connection.", retryAt,
    );
  }
  const body = await res.json();
  if (path === "/api/health" && activeScope() === oldScope) confirmScope(body as Identity);
  return body;
}
export function json(method: string, body: unknown): RequestInit {
  return {
    method,
    headers: { "Content-Type": "application/json" },
    body: JSON.stringify(body),
  };
}
export function useResource<T>(
  path: string,
  revision: number,
): { data?: T; error?: string } {
  const [scope,setScope]=useState(()=>scopeKey(activeScope()));
  useEffect(()=>{
    const changed=()=>setScope(scopeKey(activeScope()));
    window.addEventListener("jx-scope", changed);
    changed();
    return ()=>window.removeEventListener("jx-scope",changed);
  },[]);
  const [result, setResult] = useState<{path:string;scope:string;data?:T;error?:string}>({path:"",scope:""});
  useEffect(() => {
    if (!path) return;
    const controller = new AbortController();
    api<T>(path, {signal:controller.signal})
      .then(data=>{
        if (!controller.signal.aborted && scope===scopeKey(activeScope())) setResult({path,scope,data});
      })
      .catch(error=>{
        if (controller.signal.aborted || scope!==scopeKey(activeScope())) return;
        setResult(old=>({path,scope,
          data:old.path===path && old.scope===scope && error.status!==401 && error.status!==409 ? old.data : undefined,
          error:error.message}));
      });
    return ()=>controller.abort();
  },[path,revision,scope]);
  return result.path===path && result.scope===scopeKey(activeScope()) ? result : {};

}
export type ItemPartKind = "text" | "link" | "image" | "pdf" | "file";
export interface ItemPart {
  id:string; item_id:string; version:number; position:number;
  kind:ItemPartKind; text:string|null; url:string|null;
  digest:string|null; filename:string|null; mime:string|null; size:number|null;
  fetch_status:string; fetch_text:string|null; fetch_message:string|null;
}
export interface Item extends Editable {
  timeline?: import("./timeline").Timeline;
  id:string; source:string; captured_at:string; created_at:string;
  manifest_hash:string; category:string; note:string;
  parts:ItemPart[]; versions?:number[];
}
export const partFileURL = (item:string, part:string) =>
  scopedReadURL(`/api/items/${item}/parts/${part}/file`);
export const listItems = () => api<Item[]>("/api/items");
export const itemDetail = (id:string) => api<Item>(`/api/items/${id}`);
export const fetchItemPart = (item:string, part:string) =>
  api<ItemPart>(`/api/items/${item}/parts/${part}/fetch`, json("POST", {}));
export interface ItemMutation {
  operationId:string; baseVersion:number;
  changes:Record<string,unknown>; resolves?:string;
}
export const itemOperation = (id:string, body:ItemMutation) =>
  api<Item>(`/api/items/${id}/operations`, json("POST", body));
export interface LocalItemShape {
  id: string;
  source: string;
  captured_at: string;
  saved_at: string;
  manifest_hash: string;
  status: string;
  parts: {
    id: string; kind: ItemPartKind; position: number; text?: string;
    url?: string; filename?: string; mime?: string; size?: number;
  }[];
}
// Adapter so a record from the browser-side library renders in the same
// list/detail components as a service-side item.
export const localToItem = (r: LocalItemShape): Item => ({
  id: r.id,
  source: r.source,
  captured_at: r.captured_at,
  created_at: r.saved_at,
  manifest_hash: r.manifest_hash,
  category: "",
  note: "",
  version: 0,
  clue: "",
  tags: "[]",
  deleted: 0,
  parts: r.parts.map((p) => ({
    id: p.id,
    item_id: r.id,
    version: 0,
    position: p.position,
    kind: p.kind,
    text: p.text ?? null,
    url: p.url ?? null,
    digest: null,
    filename: p.filename ?? null,
    mime: p.mime ?? null,
    size: p.size ?? null,
    fetch_status: "",
    fetch_text: null,
    fetch_message: null,
  })),
});
export const itemTitle = (item: Item) => {
  const first = item.parts?.[0];
  const text =
    first?.kind === "text"
      ? first.text
      : first?.kind === "link"
        ? first.url
        : first?.filename;
  return (text?.trim() || "Untitled item").slice(0, 80);
};
export const formatSize = (size?: number | null) =>
  size == null
    ? ""
    : size >= 1048576
      ? (size / 1048576).toFixed(1) + " MB"
      : Math.max(1, Math.round(size / 1024)) + " KB";
export function mime(file: File) {
  if (file.type) return file.type;
  const ext = file.name.split(".").pop()?.toLowerCase() || "";
  return (
    (
      {
        heic: "image/heic",
        heif: "image/heif",
        mov: "video/quicktime",
        mp4: "video/mp4",
      } as Record<string, string>
    )[ext] || "application/octet-stream"
  );
}
