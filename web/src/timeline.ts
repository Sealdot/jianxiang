import type { LocalRecord } from "./localstore";

export const categories = {
  reading: "Reading", idea: "Idea", plan: "Plan", reference: "Reference", keep: "Keep as is", pending: "To sort",
} as const;
export type Category = keyof typeof categories;
export type Choice = Exclude<Category, "pending">;
export type Relation = {
  kind: "items" | "cards";
  id: string;
  title: string;
  relation: "exact" | "suggested" | "confirmed";
  reason: string;
};
export type Timeline = {
  category: Category;
  manual: boolean;
  revision: number;
  summary: string;
  reason: string;
  related: Relation[];
};
export type Change = {
  category?: Choice | null;
  target?: Pick<Relation, "kind" | "id"> & {action: "link" | "hide" | "reset"};
};
export type Decisions = {
  revision: number;
  category?: Choice;
  targets?: Record<string, "link" | "hide">;
};

const idea = /^(?:\u60f3\u6cd5|idea)[:\uff1a]/i;
const plan = /^(?:\u8ba1\u5212|plan)[:\uff1a]/i;
const titlePattern = /\u300a([^\u300a\u300b\n]{1,82})\u300b/gu;
const stop = new Set([
  ..."idea plan https http with that have from this will then next about".split(" "),
  ..."\u4e0b\u6b21 \u8fd9\u4e2a \u65f6\u5019 \u6211\u4eec \u4eca\u5929 \u53ef\u4ee5 \u4e00\u4e2a \u8ba1\u5212 \u60f3\u6cd5 \u660e\u5929 \u4ed6\u4eec \u8fd8\u662f \u4ee5\u540e \u5982\u679c".split(" "),
]);

function keywords(raw:string) {
  const words = new Set<string>();
  const text = Array.from(raw.slice(0,280)).slice(0,140).join("").toLowerCase();
  for (const word of text.match(/[a-z]{4,}|[\u3400-\u9fff]{2,}/g) || []) {
    if (/^[a-z]/.test(word)) words.add(word);
    else for (let i=0; i<word.length-1; ++i) words.add(word.slice(i,i+2));
  }
  return [...words].filter(w => !stop.has(w)).sort().slice(0,32);
}

export function isWebURL(value:string) {
  if (!/^https?:\/\/\S+$/i.test(value)) return false;
  try { return !!new URL(value).hostname; } catch { return false; }
}

function clues(record: LocalRecord) {
  const raw = record.parts.map(p => p.text || "").filter(Boolean).join("\n").trim();
  const url = record.parts.find(p => p.url)?.url || "";
  const file = record.parts.find(p => p.filename)?.filename || "";
  const titles = new Set<string>();
  for (const match of raw.matchAll(titlePattern)) {
    const name = match[1].trim();
    if (name && Array.from(name).length <= 80 && !name.includes("://")) titles.add(name);
    if (titles.size > 1) break;
  }
  const title = titles.size === 1 ? [...titles][0] : "";
  const label = raw || url || file || "Original";
  const body = label.replace(/^(?:\u60f3\u6cd5|idea|\u8ba1\u5212|plan)[:\uff1a]/i,"");
  const first = body.slice(0,240).split(/[\n\r\u3002\uff01\uff1f!?;\uff1b\uff0c,]/).find(s => s.trim());
  const lead = Array.from((first?.trim() || label).slice(0,84));
  const summary = lead.length <= 40 ? lead.join("") : lead.slice(0,39).join("") + "…";
  const classified: [Category,string] =
    titles.size > 1 ? ["pending", "Several books are mentioned. Choose a category when you’re ready."] :
    title ? ["reading", "A book title appears in the text."] :
    idea.test(raw) ? ["idea", "The text is marked as an idea."] :
    plan.test(raw) ? ["plan", "The text is marked as a plan."] :
    isWebURL(raw) || (!raw && !!(url || file)) ? ["reference", "This capture contains a link or file."] :
    ["pending", "There isn’t enough information to sort this yet."];
  const timeline: Timeline = {
    category: record.decisions?.category || classified[0], summary, manual: !!record.decisions?.category,
    revision: record.decisions?.revision || 0,
    reason: record.decisions?.category ? "Your choice is saved." : classified[1],
    related: [],
  };
  return {timeline,title,raw:titles.size > 1 || classified[0] === "reference" ? "" : raw};
}

// Only compare sources when opening a record. A list never needs pairwise
// comparisons. Generated metadata stays outside the original manifest.
export function localTimeline(record: LocalRecord, library?: LocalRecord[]): Timeline {
  const current = clues(record);
  const result = current.timeline;
  if (!library) return result;
  const tokens = new Set(keywords(current.raw));
  const exact: Relation[] = [];
  const suggested: {score:number; link:Relation}[] = [];
  for (const other of library) {
    if (other.id === record.id) continue;
    const action = record.decisions?.targets?.[other.id];
    if (action === "hide") continue;
    const match = clues(other);
    const target = {kind:"items" as const, id:other.id, title:match.timeline.summary};
    if (action === "link") {
      result.related.push({...target,relation:"confirmed",reason:"You confirmed this link."});
    } else if (current.title && current.title === match.title) {
      exact.push({...target,relation:"exact",reason:"Both items name the same book."});
    } else if (!current.title || !match.title) {
      const score = keywords(match.raw).filter(w => tokens.has(w)).length;
      if (score) suggested.push({score, link:{...target,relation:"suggested",reason:"Shared keywords"}});
    }
  }
  result.related.push(...exact.slice(0,6));
  if (result.related.length < 3) {
    suggested.sort((a,b) => b.score - a.score);
    result.related.push(...suggested.slice(0,3).map(s => s.link));
  }
  return result;
}

// Index exact matches once per feed. Only a single link is needed for the
// list badge. Detail views expand every relation, including weak suggestions.
export function localFeed(records: LocalRecord[]) {
  const index = new Map(records.map(record => [record.id,clues(record)]));
  const byBook = new Map<string,string[]>();
  for (const [id,{title}] of index) {
    if (!title) continue;
    const group = byBook.get(title) || [];
    group.push(id);
    byBook.set(title,group);
  }
  const result = new Map<string,Timeline>();
  for (const row of records) {
    const {title,timeline} = index.get(row.id)!;
    const decisions = row.decisions?.targets;
    const confirmed = Object.keys(decisions || {}).find(id => decisions?.[id] === "link" && index.has(id));
    const target = confirmed || byBook.get(title)?.find(id => id !== row.id && decisions?.[id] !== "hide");
    if (target) timeline.related.push({
      kind:"items", id:target, title:index.get(target)!.timeline.summary,
      relation:confirmed ? "confirmed" : "exact",
      reason:confirmed ? "You confirmed this link." : "Both items name the same book.",
    });
    result.set(row.id,timeline);
  }
  return result;
}
