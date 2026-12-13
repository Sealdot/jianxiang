import { watchScope, scopeSnapshot, workspaceSession } from "./libraryScope";
import { useEffect, useMemo, useRef, useState, useSyncExternalStore } from "react";
import { createRoot } from "react-dom/client";
import { BookOpen, Menu, Search, X } from "lucide-react";
import { go, useResource, type Item, type Library, type Thought } from "./data";
import { localItems, type LocalRecord } from "./localstore";
import {
  AssociationForm,
  CaptureForm,
  Dialog,
  ErrorLine,
  PairForm,
  ThoughtForm,
} from "./Forms";
import { CardList, Empty, ThoughtList } from "./Lists";
import { CardDetail, CaptureDetail } from "./Details";
import { ItemDetail } from "./ItemDetail";
import { Topics, Settings, Drafts, ItemTools } from "./Workbench";
import { watchOutbox, type Identity, type Table } from "./operations";
import { RecoveryLink, RecoveryPanel, RecoveryProvider } from "./Recovery";
import { savedOptions, standardOptions, workspaceKey, WorkspaceSettings, type WorkspaceOptions } from "./WorkspaceOptions";
import { DetailStar, LibraryPage, type TopicOption } from "./Library";
import { ArchiveSettings } from "./ArchivePanel";
import "./style.css";

import "./timeline.css";

const blank: Library = { captures: [], thoughts: [], cards: [] };
function App() {
  const storage = workspaceSession();
  const readRoute = () => location.hash.slice(1) || "all";
  const [route, setRoute] = useState(readRoute),
    [query, setQuery] = useState(() => readRoute() === "all" ? "" : storage.getItem("jx-search") || ""),
    [needle, setNeedle] = useState(()=>(storage.getItem("jx-search") || "").trim());
  const [filter, setFilter] = useState("All"),
    [revision, setRevision] = useState(0),
    [modal, setModal] = useState(""),
    [note, setNote] = useState<Thought>();
  const search = useRef<HTMLInputElement>(null);
  const menu = useRef<HTMLDetailsElement>(null);
  const refresh = () => setRevision((n) => n + 1);
  useEffect(() => {
    const onHash = () => {
      if (menu.current) menu.current.open = false;
      setRoute(readRoute());
      setFilter(storage.getItem("jx-tab-"+readRoute())||"All");
    };
    const key = (e: KeyboardEvent) => {
      if (e.isComposing || e.keyCode === 229 || document.querySelector("dialog[open]")) return;
      if (e.key === "Escape" && menu.current?.open) {
        menu.current.open = false;
        menu.current.querySelector("summary")?.focus();
      }
      if ((e.metaKey || e.ctrlKey) && e.key.toLowerCase() === "k") {
        e.preventDefault();
        search.current?.focus();
      }
    };
    const visible = () => {
      if (!document.hidden) refresh();
    };
    const outside = (e: Event) => {
      if (menu.current?.open && !menu.current.contains(e.target as Node)) menu.current.open = false;
    };
    document.addEventListener("pointerdown", outside);
    document.addEventListener("focusin", outside);
    window.addEventListener("hashchange", onHash);
    window.addEventListener("keydown", key);
    document.addEventListener("visibilitychange", visible);
    return () => {

      document.removeEventListener("pointerdown", outside);
      document.removeEventListener("focusin", outside);
      window.removeEventListener("hashchange", onHash);
      window.removeEventListener("keydown", key);
      document.removeEventListener("visibilitychange", visible);
    };
  }, []);
  useEffect(() => {
    const timer = setTimeout(() => setNeedle(query.trim()), 140);
    return () => clearTimeout(timer);
  }, [query]);
  const [limit,setLimit]=useState(250);
  const lib = useResource<Library>("/api/library?limit="+limit, revision);
  const unified = useResource<Item[]>("/api/items", revision);
  const [localRecs, setLocalRecs] = useState<LocalRecord[]>([]);
  useEffect(() => {
    let live = true;
    const load = () =>
      localItems()
        .then((rows) => live && setLocalRecs(rows))
        .catch(() => {});
    load();
    window.addEventListener("jx-local-change", load);
    window.addEventListener("jx-outbox", load);
    return () => {
      live = false;
      window.removeEventListener("jx-local-change", load);
      window.removeEventListener("jx-outbox", load);
    };
  }, [revision]);
  const localOnly = useMemo(() => {
    const serverIds = new Set((unified.data || []).map(i => i.id));
    return localRecs.filter(r => !serverIds.has(r.id));
  }, [localRecs,unified.data]);
  const health=useResource<Identity>("/api/health",revision);
  const topicsRes = useResource<TopicOption[]>(
    lib.error ? "" : "/api/topics",
    revision,
  );
  const prefsKey = health.data ? workspaceKey(health.data) : "";
  const [, optionsUpdated] = useState(0);
  const options = prefsKey ? savedOptions(prefsKey) : standardOptions;
  const started = useRef("");
  function changeOptions(value: WorkspaceOptions) {
    if (!prefsKey) return;
    localStorage.setItem(prefsKey, JSON.stringify(value));
    optionsUpdated(n => n + 1);
  }
  function rememberPosition() {
    if (!prefsKey || ["settings","recovery"].includes(route.split("/")[0])) return;
    const filters = storage.getItem("jx-filters") || "{}";
    const pageKey = "jx-find-page/" + JSON.stringify({...JSON.parse(filters), q:query.trim()});
    localStorage.setItem(prefsKey + "/position", JSON.stringify({
      route, query, filters, pageKey, offset:storage.getItem(pageKey) || "0",
      scroll:window.scrollY, returnTo:storage.getItem("jx-return") || "all",
    }));
  }
  useEffect(() => {
    if (!prefsKey || started.current === prefsKey) return;
    started.current = prefsKey;
    if (location.hash) return;
    const start = savedOptions(prefsKey).start;
    if (/^topics\/[a-f0-9-]{36}$/i.test(start)) { go(start); return; }
    if (start !== "last") return;
    let last;
    try { last = JSON.parse(localStorage.getItem(prefsKey + "/position") || "null"); } catch { return; }
    if (!last || !/^(inbox|all|starred|pending|search|shelf|thoughts|find|drafts|topics|settings|recovery|(capture|thought|card|topics|item)\/[a-f0-9-]{36})$/i.test(last.route)) return;
    setQuery(last.query || "");
    storage.setItem("jx-filters", last.filters || "{}");
    if (typeof last.pageKey === "string" && last.pageKey.startsWith("jx-find-page/")) storage.setItem(last.pageKey, last.offset || "0");
    storage.setItem("jx-return", last.returnTo || "all");
    storage.setItem("jx-y-" + last.route, String(last.scroll || 0));
    go(last.route);
  }, [prefsKey]);
  useEffect(() => {
    const leave = () => rememberPosition();
    window.addEventListener("pagehide", leave);
    return () => window.removeEventListener("pagehide", leave);
  }, [prefsKey, route, query]);
  useEffect(()=>{const id=health.data;if(!id)return;
    return watchOutbox(id,refresh);
  },[health.data?.libraryId,health.data?.serverInstanceId]);
  useEffect(()=>{if(!lib.data)return;
    const pending=lib.data.captures.some(c=>["pending","processing"].includes(c.ocr_status)||["pending","processing"].includes(c.content_status));
    const tick=window.setTimeout(()=>{if(!document.hidden)refresh()},pending?1200:45000);
    return ()=>clearTimeout(tick);
  },[lib.data,revision]);
  useEffect(()=>{storage.setItem("jx-search",query)},[query]);
  useEffect(()=>{const target=Number(storage.getItem("jx-y-"+route)||"0");
    window.scrollTo(0,target);
    if(!target || typeof ResizeObserver !== "function")return;const observer=new ResizeObserver(()=>{if(document.documentElement.scrollHeight>=target+innerHeight){window.scrollTo(0,target);observer.disconnect()}});
    observer.observe(document.body);const timer=setTimeout(()=>observer.disconnect(),1500);
    return ()=>{observer.disconnect();clearTimeout(timer)};
  },[route]);
  const data = lib.data || blank;
  const [page0, id, recoveryId] = route.split("/");
  // Old bookmarks resolve to views of the same timeline.
  const page = page0 === "inbox" ? "all" : page0 === "find" ? "search" : page0;
  const recoveryTarget = ["captures","cards","thoughts"].includes(id) && /^[a-f0-9-]{36}$/i.test(recoveryId || "") ? {kind:id as Table, id:recoveryId} : undefined;
  const active = page;
  const home = page === "all" || page === "starred" || page === "pending" || page === "search";
  function open(dest: string) {
    if (menu.current) menu.current.open = false;
    rememberPosition();
    storage.setItem("jx-y-"+route,String(window.scrollY));
    if(!route.includes("/") && dest.includes("/"))storage.setItem("jx-return",route);
    if (dest !== "search" && !dest.includes("/") && dest !== "recovery" && dest !== "settings") {
      setQuery("");
      setNeedle("");
    }
    if (route===dest)return;
    go(dest);
  }
  function associate(t: Thought) {
    setNote(t);
    setModal("associate");
  }
  function saved() {
    setModal("");
    refresh();
  }
  const detailProps = { id, revision, refresh, open, associate };
  const tabs =
    active === "thoughts"
      ? ["All", "Unlinked", "Linked"]
      : ["All", "Books", "Other cards"];
  const titles: Record<string, string> = {
    all: "All",
    starred: "Starred",
    search: "Search",
    inbox: "All",
    thoughts: "My thoughts",
    shelf: "Books and cards",find:"Search",topics:"Following",drafts:"AI drafts",settings:"Settings & recovery",recovery:"Sync & recovery",
  };
  const descriptions: Record<string, string> = {
    thoughts: "Browse your thoughts by date and link them to a book or saved item.",
    shelf: "Books, methods, and knowledge cards created from saved items.",
  };
  const counts: Record<string, number> = {
    thoughts: data.totals?.thoughts??data.thoughts.length,
    shelf: data.totals?.cards??data.cards.length,
  };
  const thoughts = data.thoughts.filter(
    (t) =>
      filter === "All" ||
      (filter === "Linked"
        ? !!(t.card_id || t.capture_id)
        : !(t.card_id || t.capture_id)),
  );
  const cards = data.cards.filter(
    (c) =>
      filter === "All" ||
      (filter === "Books" ? c.kind === "book" : c.kind !== "book"),
  );
  const back=()=>open(storage.getItem("jx-return")||"all");
  function clearSearch() {
    setQuery("");
    setNeedle("");
    if (page === "search") open("all");
  }
  return (
    <RecoveryProvider identity={health.data} revision={revision}><div className="app">
      <div className="workspace">
        <header className="jx-header">
          <div className="jx-bar">
          <button className="jx-brand" onClick={() => open("all")} aria-label="Back home">
            <BookOpen size={23} strokeWidth={2}/> Jianxiang
          </button>
          <div className="searchbox">
            <Search size={17} />
            <input
              aria-label="Search library"
              ref={search}
              value={query}
              maxLength={250}
              onChange={e => {setQuery(e.target.value); if (!e.target.value) clearSearch(); else if (page !== "search") open("search");}}
              placeholder="Search notes…"
              onKeyDown={(e) => {
                if (e.nativeEvent.isComposing || e.nativeEvent.keyCode === 229) return;
                if (e.key === "Escape") {
                  clearSearch();
                  search.current?.blur();
                }
              }}
            />
            {query ? (
              <button
                className="icon-btn"
                aria-label="Clear search"
                onClick={clearSearch}
              >
                <X size={14} />
              </button>
            ) : (
              <kbd>⌘ K</kbd>
            )}
          </div>
          <details className="jx-menu" ref={menu}>
            <summary aria-label="More options" title="More options"><Menu size={21}/></summary>
            <div className="jx-popover">
              <div className="jx-status">
                <i className={lib.error ? "dot off" : "dot"}/>
                {lib.error ? "Local library" : lib.data ? "Library connected" : "Connecting"}
                <button onClick={() => {if (menu.current) menu.current.open = false; setModal("pair");}}>
                  {lib.error ? "Connect device" : "Device"}
                </button>
              </div>
              {["shelf","thoughts","topics","drafts"].map(key =>
                <button key={key} onClick={() => open(key)}>{titles[key]}</button>)}
              <button onClick={() => open("settings")}>{titles.settings}</button>
              <button onClick={() => open("recovery")}>{titles.recovery}</button>
              <RecoveryLink/>
            </div>
          </details>
          </div>
        </header>
        <main className={home ? "jx-home " + options.density : "jx-inner"}>
          <CaptureForm visible={page === "all"} saved={refresh}/>
          {!home && !id && <button className="back" onClick={() => open("all")}>Back home</button>}
          {home ? (
            <LibraryPage
              key={page}
              mode={page}
              query={page==="search" ? needle : undefined}
              pendingQuery={page==="search" && query.trim()!==needle}
              identity={health.data}
              localRecs={localOnly}
              serverDown={!!lib.error}
              open={open}
              refresh={refresh}
              topics={topicsRes.data || []}
            />
          ) : page==="topics" ? <Topics focusId={id} revision={revision} refresh={refresh} find={q=>{storage.setItem("jx-filters",JSON.stringify(q));setQuery(q.q||"");open("search")}}/> :
            page==="drafts" ? <Drafts revision={revision} refresh={refresh} open={open} identity={health.data}/> :
            page==="settings" ? <><WorkspaceSettings options={options} change={changeOptions} revision={revision}/><Settings revision={revision} refresh={refresh} identity={health.data}/><ArchiveSettings/></> :
            page==="recovery" ? <RecoveryPanel refresh={refresh} target={recoveryTarget}/> :
            page==="thought" && id ? <><button className="back" onClick={back}>Back to list</button><h1>My words</h1><DetailStar kind="thoughts" id={id} identity={health.data} refresh={refresh}/><ItemTools key={id} target={{kind:"thoughts",id}} revision={revision} refresh={refresh}/></>
          : page === "capture" && id ? (
            <CaptureDetail key={route} {...detailProps} back={back} tools={<><DetailStar kind="captures" id={id} identity={health.data} refresh={refresh}/><ItemTools key={id} target={{kind:"captures",id}} revision={revision} refresh={refresh}/></>}/>
          ) : page === "card" && id ? (
            <><CardDetail key={route} {...detailProps} library={data} back={back}/><DetailStar kind="cards" id={id} identity={health.data} refresh={refresh}/><ItemTools key={id} target={{kind:"cards",id}} revision={revision} refresh={refresh}/></>
          ) : page === "item" && id ? (
            <ItemDetail key={route} id={id} revision={revision} refresh={refresh} back={back} identity={health.data}/>
          ) : (
            <>
              {page === "thoughts" && <button className="primary" onClick={() => setModal("thought")}>New thought</button>}
              <div className="page-title">
                <h1>{titles[active]}</h1>
                <span>
                  {counts[active]} {active === "thoughts" ? (counts[active] === 1 ? "thought" : "thoughts") : (counts[active] === 1 ? "card" : "cards")}
                </span>
              </div>
              <p className="subtitle">{descriptions[active]}</p>
              <div className="filters" aria-label="Filters">
                {tabs.map((t) => (
                  <button
                    key={t}
                    aria-pressed={filter === t}
                    onClick={() => {setFilter(t);storage.setItem("jx-tab-"+route,t)}}
                  >
                    {t}
                  </button>
                ))}
              </div>
              {!lib.data && !lib.error ? (
                <p className="dim">Loading library…</p>
              ) : page === "thoughts" ? (
                thoughts.length ? (
                  <ThoughtList
                    items={thoughts}
                    associate={associate}
                    open={open}
                  />
                ) : (
                  <Empty type="thoughts" title="No thoughts yet">
                    Choose New thought or press ⌃⌥Space on your Mac to capture one.
                  </Empty>
                )
              ) : cards.length ? (
                <CardList items={cards} open={open} />
              ) : (
                <Empty type="shelf" title="No cards of this type yet">
                  Open a saved item and confirm its title to see it here.
                </Empty>
              )}
            </>
          )}
          {!id && ["shelf","thoughts"].includes(page) && counts[active]>limit && <button onClick={()=>setLimit(n=>Math.min(n+250,20000))}>Load more items</button>}
        </main>
      </div>
      {modal === "thought" && (
        <Dialog title="New thought" close={() => setModal("")}>
          <ThoughtForm
            saved={() => {
              saved();
              open("thoughts");
            }}
          />
        </Dialog>
      )}
      {modal === "associate" && note && (
        <Dialog title="Link item" close={() => setModal("")}>
          <AssociationForm note={note} library={data} saved={saved} />
        </Dialog>
      )}
      {modal === "pair" && (
        <Dialog title="Connect to Jianxiang" close={() => setModal("")}>
          <PairForm saved={()=>{saved();window.dispatchEvent(new Event("jx-paired"));}} />
        </Dialog>
      )}
    </div></RecoveryProvider>
  );
}
function ScopedApp() {
  const scope = useSyncExternalStore(watchScope, scopeSnapshot);
  return <App key={scope} />;
}
createRoot(document.getElementById("root")!).render(<ScopedApp />);
