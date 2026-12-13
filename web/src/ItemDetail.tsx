import { TimelinePanel } from "./TimelinePanel";
import { localTimeline } from "./timeline";
import { ItemDistill } from "./ItemDistill";
import { ItemOrganization } from "./ItemOrganization";
import { activeScope, isLocal } from "./libraryScope";
import { MixedExport } from "./MixedExport";
import { Archive, ArrowUpRight, Download, RefreshCw, Star } from "lucide-react";
import { useEffect, useState, type ReactNode } from "react";
import {
  date,
  fetchItemPart,
  formatSize,
  itemTitle,
  fileURL,
  previewURL,
  recordTags,
  useResource,
  type Item,
  type ItemPart,
} from "./data";
import { Dialog, ErrorLine, useSubmit } from "./Forms";
import { localBlob, localItem, type LocalRecord } from "./localstore";
import type { Identity } from "./operations";
import { ArchiveRecords } from "./ArchivePanel";
import { favoriteStatus, setFavorite, setLocalFav } from "./webapi";

const localFav = (r: LocalRecord) =>
  Boolean((r as LocalRecord & { favorite?: boolean | number }).favorite);

// Favorite toggle + archive entry shared by service-backed and IndexedDB-only
// items. Each archive path uses the record's current library identity.
function ItemActions({
  id,
  version,
  identity,
  local,
  refresh,
}: {
  id: string;
  version: number;
  identity?: Identity;
  local?: LocalRecord;
  refresh: () => void;
}) {
  const [fav, setFav] = useState<boolean | undefined>(
    local ? localFav(local) : undefined,
  );
  const [archive, setArchive] = useState(false);
  const [error, setError] = useState("");
  useEffect(() => {
    if (local) {
      setFav(localFav(local));
      return;
    }
    if (!identity) return;
    let live = true;
    favoriteStatus("items",id,identity)
      .then(value => live && setFav(value))
      .catch(() => live && setFav(false));
    return () => {
      live = false;
    };
  }, [id, local, identity?.libraryId, identity?.serverInstanceId]);
  const toggle = () => {
    if (fav === undefined) return;
    const next = !fav;
    setFav(next);
    setError("");
    const task = local
      ? setLocalFav(id, next)
      : setFavorite("items", id, next, identity);
    task.then(refresh).catch((e) => {
      setFav(!next);
      setError(e.message || "Could not update star");
    });
  };
  return (
    <div className="detail-actions">
      <button
        className={"secondary" + (fav ? " starred" : "")}
        aria-pressed={fav}
        disabled={fav === undefined}
        onClick={toggle}
      >
        <Star size={15} fill={fav ? "currentColor" : "none"} />
        {fav ? "Starred" : "Star"}
      </button>
      <button className="secondary" onClick={() => setArchive(true)}>
        <Archive size={15} />
        Archive…
      </button>
      {!local && <MixedExport items={[id]} />}
      {error && <span className="error">{error}</span>}
      {archive && (
        <Dialog title="Archive this item" close={() => setArchive(false)}>
          {local ? <p>This item is stored locally. Open <a href="#recovery" onClick={()=>setArchive(false)}>Sync & recovery</a> to choose a library before archiving this item.</p> : <ArchiveRecords records={[{ id, kind: "items", version }]} />}
        </Dialog>
      )}
    </div>
  );
}

function PartView({
  item,
  part,
  refresh,
}: {
  item: Item;
  part: ItemPart;
  refresh: () => void;
}) {
  const { busy, error, run } = useSubmit();
  return (
    <article className="paper item-part">
      <div className="metadata">
        <span className="badge">{{text:"Original text", link:"Link", image:"Image", pdf:"PDF", file:"File"}[part.kind]}</span>
        {part.filename && <span>{part.filename}</span>}
        {part.size != null && <span>{formatSize(part.size)}</span>}
      </div>
      {part.kind === "text" && <p className="verbatim">{part.text}</p>}
      {part.kind === "link" && (
        <>
          <p>
            <a href={part.url!} target="_blank" rel="noreferrer">
              {part.url}
              <ArrowUpRight size={14} />
            </a>
          </p>
          {part.fetch_status !== "done" ? (
            <button
              className="text-button"
              disabled={busy}
              onClick={() =>
                void run(async () => {
                  await fetchItemPart(item.id, part.id);
                  refresh();
                })
              }
            >
              <RefreshCw size={14} />
              {part.fetch_status === "failed"
                ? "Retry text extraction"
                : "Get article text"}
            </button>
          ) : null}
          {part.fetch_message && <p className="dim">{part.fetch_message}</p>}
          {part.fetch_text && (
            <blockquote>{part.fetch_text.slice(0, 600)}</blockquote>
          )}
          <ErrorLine message={error} />
        </>
      )}
      {part.digest && (
        <>
          {part.kind === "image" && (
            <a href={fileURL(part.digest)} target="_blank" rel="noreferrer">
              <img
                className="capture-image-large"
                src={previewURL(part.digest)}
                alt={part.filename || "Original image"}
              />
            </a>
          )}
          <p className="note-links">
            <a
              className="text-button"
              href={fileURL(part.digest)}
              target="_blank"
              rel="noreferrer"
            >
              <Download size={14} />
              Open original
              {part.mime ? ` (${part.mime})` : ""}
            </a>
          </p>
        </>
      )}
    </article>
  );
}

function LocalPartFile({ part }: { part: LocalRecord["parts"][number] }) {
  const [url, setURL] = useState("");
  useEffect(() => {
    let live = true;
    let objectURL = "";
    localBlob(part.id).then((row) => {
      if (live && row) {
        objectURL = URL.createObjectURL(row.blob);
        setURL(objectURL);
      }
    });
    return () => {
      live = false;
      if (objectURL) URL.revokeObjectURL(objectURL);
    };
  }, [part.id]);
  if (!url) return null;
  return (
    <>
      {part.kind === "image" && (
        <a href={url} target="_blank" rel="noreferrer">
          <img className="capture-image-large" src={url} alt={part.filename || "Original"} />
        </a>
      )}
      <p className="note-links">
        <a className="text-button" href={url} target="_blank" rel="noreferrer">
          <Download size={14} />
          Open original
          {part.mime ? ` (${part.mime})` : ""}
        </a>
      </p>
    </>
  );
}

// Saved in this origin's IndexedDB library but not (yet) synced to a service —
// still fully viewable, including original bytes.
function LocalItemDetail({
  record,
  back,
  refresh,
}: {
  record: LocalRecord;
  back: () => void;
  refresh: () => void;
}) {
  const title = localTimeline(record).summary;
  return (
    <>
      <button className="back" onClick={back}>
        Back to list
      </button>
      <h1>{title.slice(0, 80)}</h1>
      <p className="subtitle">
        {record.source} · {date(record.captured_at)} · Browser library
        {record.parts.length > 1 && ` · ${record.parts.length} parts`}
        {record.status === "queued" && " · Pending sync"}
      </p>
      {isLocal(activeScope()) && <TimelinePanel id={record.id} local={record} refresh={refresh} />}
      {record.parts.map((part) => (
        <article className="paper item-part" key={part.id}>
          <div className="metadata">
            <span className="badge">{{text:"Original text", link:"Link", image:"Image", pdf:"PDF", file:"File"}[part.kind]}</span>
            {part.filename && <span>{part.filename}</span>}
            {part.size != null && <span>{formatSize(part.size)}</span>}
          </div>
          {part.kind === "text" && <p className="verbatim">{part.text}</p>}
          {part.kind === "link" && (
            <p>
              <a href={part.url!} target="_blank" rel="noreferrer">
                {part.url}
                <ArrowUpRight size={14} />
              </a>
            </p>
          )}
          {part.digest && <LocalPartFile part={part} />}
        </article>
      ))}
      <details className="item-tools">
        <summary>More actions</summary>
        <ItemActions id={record.id} version={0} local={record} refresh={refresh}/>
        {isLocal(activeScope())
        ? <ItemOrganization id={record.id} version={0} local clue={record.clue} tags={record.tags} refresh={refresh} />
        : (record.clue || record.tags?.length) ? <p>{[record.clue, ...(record.tags || [])].filter(Boolean).join(" · ")}</p> : null}
      </details>
    </>
  );
}

export function ItemDetail({
  id,
  revision,
  refresh,
  back,
  tools,
  identity,
}: {
  id: string;
  revision: number;
  refresh: () => void;
  back: () => void;
  tools?: ReactNode;
  identity?: Identity;
}) {
  const res = useResource<Item>("/api/items/" + id, revision);
  const [local, setLocal] = useState<LocalRecord | null | undefined>();
  useEffect(() => {
    let live = true;
    if (!res.error) return;
    localItem(id)
      .then((record) => live && setLocal(record ?? null))
      .catch(() => live && setLocal(null));
    return () => {
      live = false;
    };
  }, [id, res.error, revision]);
  if (res.error) {
    if (local === undefined) return <p className="dim">Loading…</p>;
    if (local) return <LocalItemDetail record={local} back={back} refresh={refresh} />;
    return (
      <>
        <button className="back" onClick={back}>
          Back to list
        </button>
        <ErrorLine message={res.error} />
      </>
    );
  }
  const item = res.data;
  if (!item) return <p className="dim">Loading…</p>;
  return (
    <>
      <button className="back" onClick={back}>
        Back to list
      </button>
      <h1>{item.timeline?.summary || itemTitle(item)}</h1>
      <p className="subtitle">
        {item.source} · {date(item.captured_at)} · Version {item.version}
        {item.parts.length > 1 && ` · ${item.parts.length} parts`}
        {item.deleted ? " · Deleted" : ""}
      </p>
      {!item.deleted && <TimelinePanel id={item.id} initial={item.timeline} identity={identity} refresh={refresh}/>}
      {item.parts.map((part) => (
        <PartView key={part.id} item={item} part={part} refresh={refresh} />
      ))}
      <details className="item-tools">
        <summary>More actions</summary>
        <ItemActions id={item.id} version={item.version} identity={identity} refresh={refresh}/>
        <ItemOrganization id={item.id} version={item.version} clue={item.clue} tags={recordTags(item.tags)} refresh={refresh} />
        <ItemDistill key={[identity?.libraryId, identity?.serverInstanceId, item.id, item.version].join("/")} id={item.id} version={item.version} parts={item.parts} refresh={refresh} />
        {tools}
      </details>
    </>
  );
}
