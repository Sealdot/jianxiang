import { activeScope, workspaceSession } from "./libraryScope";
import { useEffect, useRef, useState } from "react";
import { WorkspaceSettings, type WorkspaceOptions } from "./WorkspaceOptions";
import { api, date, go, json, newID, useResource } from "./data";
import { Dialog, ErrorLine, useSubmit } from "./Forms";
import { defaultMaterialScope, DraftMaterials, DraftParameters, DraftSharing, RelatedDraftExcerpt, useDraftPreview, type RelatedDraft } from "./DraftWorkbench";
import { ExportActions } from "./ExportScope";
import { ArchiveRecords } from "./ArchivePanel";
export { Drafts } from "./DraftWorkbench";
import {
  mutate,
  routeFor,
  type Identity,
  type Ref,
} from "./operations";
import { displayName, RecoveryLink, RecoveryPanel } from "./Recovery";

type Prefs = { language?: string; length?: string; angle?: string };
type Filters = {
  q: string;
  type: string;
  source: string;
  since: string;
  until: string;
};
type Topic = {
  id: string;
  name: string;
  query: Partial<Filters>;
  preset: Prefs;
  version: number;
  members: Ref[];
};
const jobKinds = ["Summary", "Suggested tags", "Knowledge card", "Method card", "AI product card"];
const none: Filters = { q: "", type: "", source: "", since: "", until: "" };
function Params({
  value,
  onChange,
}: {
  value: Prefs;
  onChange: (p: Prefs) => void;
}) {
  return (
    <div className="fields">
      <label>
        Output language
        <input
          value={value.language ?? ""}
          onChange={(e) => onChange({ ...value, language: e.target.value })}
        />
      </label>
      <label>
        Length
        <select
          aria-label="Length"
          value={value.length ?? ""}
          onChange={(e) => onChange({ ...value, length: e.target.value })}
        >
          <option value="">Use default</option>
          {["Short", "Medium", "Detailed"].map((x) => (
            <option key={x}>{x}</option>
          ))}
        </select>
      </label>
      <label>
        Focus
        <input
          value={value.angle ?? ""}
          onChange={(e) => onChange({ ...value, angle: e.target.value })}
        />
      </label>
    </div>
  );
}
function compact(obj: object) {
  return Object.fromEntries(
    Object.entries(obj).filter(([, v]) => v !== "" && v != null),
  );
}
export function SelectionActions({
  items,
  topic,
  revision = 0,
}: {
  items: Ref[];
  topic?: string;
  revision?: number;
}) {
  const [panel, setPanel] = useState(""),
    [kind, setKind] = useState(jobKinds[0]),
    [prefs, setPrefs] = useState<Prefs>({}),
    [notice, setNotice] = useState("");
  const [theme, setTheme] = useState(topic || "");
  const selection = JSON.stringify(items);
  const [materialScope, setMaterialScope] = useState(defaultMaterialScope);
  const [previewRevision, setPreviewRevision] = useState(0);
  const submit = useSubmit();
  const topics = useResource<Topic[]>(panel ? "/api/topics" : "", revision);
  const defaults = useResource<{ effective: Prefs }>(
    panel === "draft" ? "/api/preferences" : "",
    revision,
  );
  const materials = useDraftPreview(items, panel === "draft", revision + previewRevision, materialScope);
  const preset = topics.data?.find((t) => t.id === theme)?.preset;
  useEffect(() => {
    setNotice("");
  }, [selection]);
  return (
    <div className="jx-actions">
      <button disabled={!items.length} onClick={() => {
        setTheme(topic || "");
        setPrefs({});
        setMaterialScope(defaultMaterialScope);
        setKind(jobKinds[0]);
        setPanel("draft");
      }}>
        Generate a draft
      </button>
      <button disabled={!items.length} onClick={() => setPanel("topic")}>
        Add to topic
      </button>
      <ExportActions key={selection} items={items} revision={revision} />
      {notice && <small role="status">{notice}</small>}
      <ErrorLine message={submit.error} />
      {panel && (
        <Dialog
          title={panel === "draft" ? "Generate a draft" : "Add to topic"}
          close={() => setPanel("")}
        >
          <label>
            Topic
            <select
              aria-label="Topic"
              value={theme}
              onChange={(e) => setTheme(e.target.value)}
            >
              <option value="">No topic</option>
              {topics.data?.map((t) => (
                <option key={t.id} value={t.id}>
                  {t.name}
                </option>
              ))}
            </select>
          </label>
          {panel === "draft" && (
            <>
              <DraftSharing scope={materialScope} change={setMaterialScope} />
              <DraftMaterials data={materials?.data} />
              <ErrorLine message={materials?.error || defaults.error || topics.error || submit.error} />
              {(materials?.error || submit.error) && <button type="button" onClick={() => setPreviewRevision(n => n+1)}>Refresh preview</button>}
              <label>
                Draft type
                <select
                  aria-label="Draft type"
                  value={kind}
                  onChange={(e) => setKind(e.target.value)}
                >
                  {jobKinds.map((x) => (
                    <option key={x}>{x}</option>
                  ))}
                </select>
              </label>
              {defaults.data && topics.data && <DraftParameters defaults={defaults.data.effective}
                preset={preset} overrides={prefs} change={setPrefs} />}
            </>
          )}
          {!theme && panel === "topic" && <a href="#topics">Create topic</a>}
          <button
            className="primary"
            disabled={submit.busy || (panel === "topic" && !theme) ||
              (panel === "draft" && (!materials?.data || !defaults.data || !topics.data))}
            onClick={() =>
              void submit.run(async () => {
                if (panel === "draft") {
                  const request = {
                    selection: items,
                    kind,
                    topic: theme || null,
                    overrides: compact(prefs),
                    material_scope: materials!.data!.material_scope,
                    preview_hash: materials!.data!.input_hash,
                  };
                  const scope = activeScope();
                  const key =
                    "jx-draft-request/" +
                    scope.libraryId +
                    "/" +
                    scope.serverInstanceId +
                    "/" +
                    JSON.stringify(request);
                  const id = localStorage.getItem(key) || newID();
                  localStorage.setItem(key, id);
                  await api("/api/drafts", json("POST", { id, ...request }));
                  localStorage.removeItem(key);
                  setPanel("");
                  go("drafts");
                } else {
                  for (const r of items)
                    await api(
                      "/api/topics/" +
                        theme +
                        "/members/" +
                        r.kind +
                        "/" +
                        r.id,
                      { method: "PUT" },
                    );
                  setPanel("");
                  setNotice("Added to topic");
                }
              })
            }
          >
            {panel === "draft" ? "Generate draft" : "Add to topic"}
          </button>
          <ErrorLine message={submit.error} />
        </Dialog>
      )}
    </div>
  );
}
export function Finder({
  q,
  searchText,
  revision,
  open,
  identity, options, changeOptions,
}: {
  q: string;
  searchText: string;
  revision: number;
  open: (r: string) => void;
  identity?: Identity;
  options: WorkspaceOptions;
  changeOptions: (value: WorkspaceOptions) => void;
}) {
  const [f, setF] = useState<Filters>(() => ({
    ...none,
    ...JSON.parse(workspaceSession().getItem("jx-filters") || "{}"),
  }));
  const [filterPanel, showFilters] = useState(false);
  const [viewed, setViewed] = useState("");
  const [selected, select] = useState<Ref[]>([]),
    [saved, setSaved] = useState(""),
    [savedPage, savePage] = useState({ key: "", value: 0 });
  const query = { ...f, q };
  const requested = { ...f, q: searchText };
  const pageKey = "jx-find-page/" + JSON.stringify(requested);
  const nameKey = "jx-view-name/" + (identity?.serverInstanceId || "") + "/" + JSON.stringify(query);
  const [nameDraft, setNameDraft] = useState({ key: "", value: "" });
  const name = nameDraft.key === nameKey ? nameDraft.value : workspaceSession().getItem(nameKey) || "";
  function setName(value: string) {
    if (value) workspaceSession().setItem(nameKey, value);
    else workspaceSession().removeItem(nameKey);
    setNameDraft({key: nameKey, value});
  }
  const offset =
    savedPage.key === pageKey
      ? savedPage.value
      : Number(workspaceSession().getItem(pageKey) || 0);
  const setOffset = (value: number) => {
    workspaceSession().setItem(pageKey, String(value));
    savePage({ key: pageKey, value });
  };
  const submit = useSubmit();
  const params = new URLSearchParams({
    ...compact(requested),
    offset: String(offset),
  });
  const hits = useResource<{
    items: (Ref & {
      title: string;
      type: string;
      field: string;
      snippet: string;
      source: string;
      at: string;
    })[];
    more: boolean;
  }>("/api/search?" + params, revision);
  useEffect(() => {
    workspaceSession().setItem("jx-filters", JSON.stringify(f));
  }, [f]);
  const field = (key: keyof Filters, value: string) =>
    setF((prev) => ({ ...prev, [key]: value }));
  const positionKey = "jx-return-hit/" + (identity?.serverInstanceId || "") + "/" + pageKey + "/" + offset;
  useEffect(() => {
    if (!hits.data) return;
    const id = workspaceSession().getItem(positionKey);
    if (!id) return;
    const button = document.getElementById("found-" + id);
    if (!button) return;
    workspaceSession().removeItem(positionKey);
    setViewed(id);
    button.focus({preventScroll:true});
    const rect=button.getBoundingClientRect();
    const bar=document.querySelector(".work-context")?.getBoundingClientRect();
    if (rect.bottom <= (bar?.height ?? 60) || rect.top >= window.innerHeight) {
      button.scrollIntoView({block:"center"});
    }
  }, [hits.data, positionKey]);
  const types: Record<string,string> = {thought:"Thought",text:"External text",image:"Image",link:"Link",book:"Book",method:"Method",ai:"AI product",other:"Knowledge card"};
  const criteria = [types[f.type], f.source, f.since && ("From " + f.since), f.until && ("To " + f.until)].filter(Boolean);
  const filterFields = (<div className="jx-filters">
        <label>
          Type
          <select
            aria-label="Type"
            value={f.type}
            onChange={(e) => field("type", e.target.value)}
          >
            <option value="">All types</option>
            {Object.entries({
              image: "Image",
              link: "Link",
              text: "External text",
              thought: "Thought",
              book: "Book",
              method: "Method",
              ai: "AI product",
              other: "Knowledge card",
            }).map(([k, v]) => (
              <option value={k} key={k}>
                {v}
              </option>
            ))}
          </select>
        </label>
        <label>
          Source
          <input
            placeholder="e.g. iPhone Share"
            value={f.source}
            onChange={(e) => field("source", e.target.value)}
          />
        </label>
        <label>
          Start date
          <input
            type="date"
            value={f.since}
            onChange={(e) => field("since", e.target.value)}
          />
        </label>
        <label>
          End date
          <input
            type="date"
            value={f.until}
            onChange={(e) => field("until", e.target.value)}
          />
        </label>
        <button onClick={() => setF(none)}>Clear filters</button>
      </div>);
  return (
    <>
      <h1>Find by hint</h1>
      {filterFields}
      <ErrorLine message={hits.error} />
      <details>
        <summary>Save this search as a topic</summary>
        <label>
          Topic name
          <input value={name} onChange={(e) => setName(e.target.value)} />
        </label>
        <button
          disabled={!name.trim()}
          onClick={() =>
            void submit.run(async () => {
              await api(
                "/api/topics/" + newID(),
                json("PUT", { name, query: compact(query) }),
              );
              setSaved("Search saved");
              setName("");
            })
          }
        >
          Save search
        </button>
        <span role="status">{saved}</span>
        <ErrorLine message={submit.error} />
      </details>
      <WorkspaceSettings options={options} change={changeOptions} revision={revision}/>
      <div className="work-context" aria-label="Search criteria">
        <div><strong>{q ? "Searching for “" + q + "”" : "Browse all items"}</strong>
          <small>{criteria.length ? criteria.join(" · ") : "All types, sources, and dates"}</small></div>
        <button aria-haspopup="dialog" onClick={() => showFilters(true)}>Filters</button>
      </div>
      {filterPanel && <Dialog title="Filter results" close={() => showFilters(false)}>
        {filterFields}<button className="primary" onClick={() => showFilters(false)}>Back to results</button>
      </Dialog>}
      <div className={"jx-results jx-" + options.density}>
        {hits.data?.items.map((r) => (
          <article key={r.kind + r.id} aria-current={viewed === r.kind + r.id || undefined}>
            <input
              type="checkbox"
              aria-label={"Select " + r.title}
              checked={selected.some((x) => x.id === r.id && x.kind === r.kind)}
              onChange={(e) =>
                select(
                  e.target.checked
                    ? [...selected, { kind: r.kind, id: r.id }]
                    : selected.filter(
                        (x) => x.id !== r.id || x.kind !== r.kind,
                      ),
                )
              }
            />
            <button id={"found-" + r.kind + r.id} onClick={() => {
              workspaceSession().setItem(positionKey, r.kind + r.id);
              open(routeFor(r));
            }}>
              <strong>{r.title}</strong>
              {q && r.snippet && !r.title.includes(r.snippet) && <span><b className="match-field">{r.field}</b> · {r.snippet}</span>}
              <small>
                {q && (!r.snippet || r.title.includes(r.snippet)) && <><b className="match-field">Matched · {r.field}</b> · </>}
                <span className="record-type">{types[r.type] || "Item"}</span> · {r.source} · {date(r.at)}
              </small>
            </button>
          </article>
        ))}
      </div>
      {hits.data && !hits.data.items.length && (
        <p>No matches. Clear filters for type, source, or date, or try another word from the original text.</p>
      )}
      {(offset > 0 || hits.data?.more) && (
        <div className="jx-actions">
          <button disabled={!offset} onClick={() => setOffset(offset - 80)}>
            Previous
          </button>
          <button
            disabled={!hits.data?.more}
            onClick={() => setOffset(offset + 80)}
          >
            Next
          </button>
        </div>
      )}
      <SelectionActions items={selected} revision={revision} />
    </>
  );
}
type Item = Ref & {
  version: number;
  clue: string;
  tags: string;
  edited_text?: string;
  text?: string;
  annotation?: string;
  caption?: string;
  title?: string;
  reading?: string;
  capture_id?: string | null;
  card_id?: string | null;
};
export function ItemTools({
  target,
  revision,
  refresh,
}: {
  target: Ref;
  revision: number;
  refresh: () => void;
}) {
  const { data: item, error } = useResource<Item>(
    "/api/items/" + target.kind + "/" + target.id,
    revision,
  );
  const related = useResource<RelatedDraft[]>("/api/items/" + target.kind + "/" + target.id + "/drafts", revision);
  const original = useRef<Item | null>(null);
  const [showArchive, setShowArchive] = useState(false);
  const [edit, start] = useState<Item>(),
    [tags, setTags] = useState(""),
    [notice, setNotice] = useState("");
  const submit = useSubmit();
  const prefs = useResource<{ book_search_url: string }>(
    item?.title ? "/api/preferences" : "",
    revision,
  );
  if (!item) return <ErrorLine message={error} />;
  return (
    <section className="paper jx-tools">
      {target.kind === "thoughts" && <p className="verbatim">{item.text}</p>}
      {target.kind === "thoughts" && (item.capture_id || item.card_id) && (
        <nav className="note-links" aria-label="Source linked to this thought">
          {item.capture_id && <a href={"#capture/" + item.capture_id}>View saved item</a>}
          {item.card_id && <a href={"#card/" + item.card_id}>View linked card</a>}
        </nav>
      )}
      <button className="secondary" onClick={() => setShowArchive(true)}>Archive…</button>
      {showArchive && <Dialog title="Archive this item" close={() => setShowArchive(false)}>
        <ArchiveRecords records={[{ ...target, version: item.version }]} />
      </Dialog>}
      <h2>Personal notes</h2>
      <RecoveryLink target={target}/>
      {item.clue && <p>Personal hint · {item.clue}</p>}
      {JSON.parse(item.tags).length > 0 && (
        <p>Tags · {JSON.parse(item.tags).join(", ")}</p>
      )}
      {item.annotation && <p>Manual correction · {item.annotation}</p>}
      {item.edited_text && <p>Personal revision · {item.edited_text}</p>}
      <div className="jx-actions">
        <button
          onClick={() => {
            original.current = item;
            start({ ...item });
            setTags(JSON.parse(item.tags).join(", "));
          }}
        >
          Edit hint and tags
        </button>
        {item.reading && item.title && prefs.data && (
          <a
            href={prefs.data.book_search_url.replace(
              "{title}",
              encodeURIComponent(item.title),
            )}
            target="_blank"
            rel="noreferrer"
          >
            Find a bookseller
          </a>
        )}
        <button
          onClick={() =>
            void submit.run(async () => {
              await mutate(target, item.version, { deleted: 1 });
              refresh();
              go("settings");
            })
          }
        >
          Move to Recently deleted
        </button>
      </div>
      {related.data?.length ? (
        <section>
          <h3>AI drafts</h3>
          {related.data.map(d => <RelatedDraftExcerpt key={d.id} d={d}/>)}
        </section>
      ) : null}
      <SelectionActions items={[target]} revision={revision} />
      <small role="status">{notice}</small>
      <ErrorLine message={submit.error} />
      {edit && (
        <Dialog title="Personal notes" close={() => start(undefined)}>
          <label>
            Personal hint
            <input
              value={edit.clue}
              onChange={(e) => start({ ...edit, clue: e.target.value })}
            />
          </label>
          <label>
            Tags (comma-separated)
            <input value={tags} onChange={(e) => setTags(e.target.value)} />
          </label>
          {target.kind === "captures" && (
            <>
              <label>
                Saved title
                <input
                  value={edit.caption || ""}
                  onChange={(e) => start({ ...edit, caption: e.target.value })}
                />
              </label>
              <label>
                Manual correction
                <textarea
                  value={edit.annotation || ""}
                  onChange={(e) =>
                    start({ ...edit, annotation: e.target.value })
                  }
                />
              </label>
            </>
          )}
          {target.kind === "thoughts" && (
            <label>
              Edited text
              <textarea
                value={edit.edited_text || edit.text}
                onChange={(e) =>
                  start({ ...edit, edited_text: e.target.value })
                }
              />
            </label>
          )}
          <button
            className="primary"
            disabled={submit.busy}
            onClick={() =>
              void submit.run(async () => {
                const first = original.current!;
                const changes: Record<string, unknown> = {};
                for (const key of [
                  "clue",
                  "caption",
                  "annotation",
                  "edited_text",
                ] as const) {
                  if (first[key] !== edit[key]) changes[key] = edit[key];
                }
                const nextTags = [
                  ...new Set(
                    tags
                      .split(/[,\uff0c]/)
                      .map((t) => t.trim())
                      .filter(Boolean),
                  ),
                ];
                if (
                  JSON.stringify(nextTags) !==
                  JSON.stringify(JSON.parse(first.tags))
                )
                  changes.tags = nextTags;
                if (Object.keys(changes).length)
                  await mutate(target, edit.version, changes, undefined, {name:displayName(item)});
                start(undefined);
                setNotice("Saved");
                refresh();
              })
            }
          >
            Save changes
          </button>
          <ErrorLine message={submit.error} />
          {submit.error && <RecoveryLink target={target}/>}
        </Dialog>
      )}
    </section>
  );
}
export function Topics({
  revision,
  refresh,
  find, focusId,
}: {
  revision: number;
  refresh: () => void;
  find: (q: Partial<Filters>) => void;
  focusId?: string;
}) {
  const list = useResource<Topic[]>("/api/topics", revision);
  const [editing, edit] = useState<Topic>();
  const submit = useSubmit();
  return (
    <>
      <h1>Following</h1>
      {focusId && <p><a href="#topics">All topics</a></p>}
      {focusId && list.data && !list.data.some(t => t.id === focusId) && <p>This topic was deleted. Choose another from All topics.</p>}
      <button
        onClick={() =>
          edit({
            id: newID(),
            name: "",
            query: {},
            preset: {},
            version: 0,
            members: [],
          })
        }
      >
        New topic
      </button>
      <ErrorLine message={list.error || submit.error} />
      {list.data?.filter(t => !focusId || t.id === focusId).map((t) => (
        <article className="paper" key={t.id}>
          <h2>{t.name}</h2>
          <div className="jx-actions">
            <button onClick={() => find(t.query)}>Open saved search</button>
            <button onClick={() => edit({ ...t })}>Edit topic</button>
            <button
              onClick={() =>
                edit({
                  ...t,
                  id: newID(),
                  name: t.name + " copy",
                  version: 0,
                  members: [],
                })
              }
            >
              Duplicate preset
            </button>
            <button
              onClick={() =>
                void submit.run(async () => {
                  await api("/api/topics/" + t.id + "?version=" + t.version, {
                    method: "DELETE",
                  });
                  refresh();
                })
              }
            >
              Delete topic
            </button>
          </div>
          {t.members.map((m) => (
            <p key={m.id}>
              <a href={"#" + routeFor(m)}>View item {m.id.slice(0, 8)}</a>{" "}
              <button
                onClick={() =>
                  void submit.run(async () => {
                    await api(
                      "/api/topics/" + t.id + "/members/" + m.kind + "/" + m.id,
                      { method: "DELETE" },
                    );
                    refresh();
                  })
                }
              >
                Remove from topic
              </button>
            </p>
          ))}
          {!t.members.length && (
            <p className="dim">Open an item to add it to this topic.</p>
          )}
          <SelectionActions
            items={t.members}
            topic={t.id}
            revision={revision}
          />
        </article>
      ))}
      {editing && (
        <Dialog title="Topic" close={() => edit(undefined)}>
          <label>
            Topic name
            <input
              value={editing.name}
              onChange={(e) => edit({ ...editing, name: e.target.value })}
            />
          </label>
          <Params
            value={editing.preset}
            onChange={(p) => edit({ ...editing, preset: p })}
          />
          <button
            disabled={!editing.name.trim()}
            onClick={() =>
              void submit.run(async () => {
                await api(
                  "/api/topics/" + editing.id,
                  json("PUT", {
                    ...editing,
                    preset: compact(editing.preset),
                    query: compact(editing.query),
                  }),
                );
                edit(undefined);
                refresh();
              })
            }
          >
            Save topic
          </button>
          <ErrorLine message={submit.error} />
        </Dialog>
      )}
    </>
  );
}
export function Settings({
  revision,
  refresh,
  identity,
}: {
  revision: number;
  refresh: () => void;
  identity?: Identity;
}) {
  const prefs = useResource<{ effective: Prefs }>("/api/preferences", revision),
    devices = useResource<{ id: string; name: string; revoked: number }[]>(
      "/api/devices",
      revision,
    );
  const trash = useResource<(Ref & { label: string; version: number })[]>(
      "/api/trash",
      revision,
    );
  const [p, set] = useState<Prefs>();
  const submit = useSubmit();
  const current = p ?? prefs.data?.effective ?? {};
  const save = (values: Prefs) =>
    void submit.run(async () => {
      await api("/api/preferences", json("PUT", compact(values)));
      set(undefined);
      refresh();
    });
  return (
    <>
      <h1>Settings & recovery</h1>
      <ErrorLine
        message={
          submit.error ||
          prefs.error ||
          devices.error ||
          trash.error
        }
      />
      <section className="paper">
        <h2>Default draft settings</h2>
        <Params value={current} onChange={set} />
        <p>
          Local preview · {current.language} · {current.length} ·{" "}
          {current.angle || "Summarize the material"} with source IDs
        </p>
        <div className="jx-actions">
          <button onClick={() => save(current)}>Save as my defaults</button>
          <button onClick={() => save({})}>Reset to system defaults</button>
        </div>
      </section>
      <section className="paper">
        <h2>Library and device access</h2>
        <p>
          {identity?.profile} · {identity?.libraryId}
        </p>
        {devices.data?.map((d) => (
          <p key={d.id}>
            {d.name} · {d.revoked ? "Revoked" : "Paired"}{" "}
            {!d.revoked && (
              <button
                onClick={() =>
                  void submit.run(async () => {
                    await api("/api/devices/" + d.id, { method: "DELETE" });
                    refresh();
                  })
                }
              >
                Revoke device
              </button>
            )}
          </p>
        ))}
      </section>
      <RecoveryPanel refresh={refresh} embedded />
      <section className="paper">
        <h2>Recently deleted</h2>
        {trash.data?.length === 0 && <p>No deleted items.</p>}
        {trash.data?.map((r) => (
          <p key={r.id}>
            {r.label}{" "}
            <button
              onClick={() =>
                void submit.run(async () => {
                  await mutate(r, r.version, { deleted: 0 });
                  refresh();
                })
              }
            >
              Restore
            </button>
          </p>
        ))}
      </section>
    </>
  );
}
