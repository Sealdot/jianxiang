import { useEffect, useRef, useState, type ReactNode } from "react";
import {
  ArrowLeft,
  ArrowUpRight,
  BookOpen,
  FileText,
  Image as ImageIcon,
  Link2,
  Pencil,
  Plus,
} from "lucide-react";
import {
  api,
  captureTitle,
  date,
  fileURL,
  previewURL,
  json,
  kinds,
  purchases,
  readings,
  status,
  useResource,
  type Card,
  type FullCapture,
  type FullCard,
  type Library,
  type Material,
  type Thought,
} from "./data";
import { Dialog, ErrorLine, Supplement, useSubmit } from "./Forms";
import { Badge, ThoughtList } from "./Lists";
import { CaptureImage } from "./CaptureImage";
import "./Capture.css";

import { mutate } from "./operations";
type DetailProps = {
  back:()=>void;
  id: string;
  revision: number;
  refresh: () => void;
  open: (r: string) => void;
  associate: (t: Thought) => void;
};
function captureHeading(c: FullCapture) {
  if (c.kind !== "link" || c.caption || c.card_title || !c.url) return captureTitle(c);
  try {
    const address = new URL(c.url);
    const last = address.pathname.split("/").filter(Boolean).pop();
    const label = last && decodeURIComponent(last).replace(/[-_]+/g, " ").slice(0, 64);
    return label ? address.hostname + " / " + label : address.hostname;
  } catch {
    return c.url;
  }
}

export function CaptureDetail({
  id, revision, refresh, open, associate, back, tools,
}: DetailProps & { tools?: ReactNode }) {
  const { data: c, error } = useResource<FullCapture>("/api/captures/" + id, revision);
  const [title, setTitle] = useState("");
  const [dirty, setDirty] = useState(false);
  const [kind, setKind] = useState("");
  const [adding, setAdding] = useState(false);
  const [receipt, setReceipt] = useState("");
  const [received, setReceived] = useState<Material[]>([]);
  const toolsSection = useRef<HTMLDivElement>(null);
  const submit = useSubmit();
  useEffect(() => {
    if (!dirty && kind === "book" && c?.candidate) setTitle(c.candidate);
  }, [kind, c?.candidate, dirty]);
  if (!c) return <p role="status">{error || "Loading original…"}</p>;
  const materials = [...c.materials, ...received.filter(m => !c.materials.some(saved => saved.id === m.id))];
  const processing = ["pending", "processing"].includes(c.kind === "image" ? c.ocr_status : c.content_status);
  function continueOrganizing() {
    toolsSection.current?.focus({ preventScroll: true });
    toolsSection.current?.scrollIntoView({ block: "start" });
  }

  return (
    <>
      <button className="back" onClick={back}><ArrowLeft size={15} />Back to list</button>
      <header className="capture-header">
        <div className="detail-title">
          <h1>{captureHeading(c)}</h1>
          <Badge value={c.kind === "link" && c.content_status === "available" ? "Full text received" : status(c)} />
        </div>
        <div className="metadata">
          {c.source}<i /><time dateTime={c.captured_at} title={c.captured_at}>{date(c.captured_at)}</time>
        </div>
        <p className="capture-clue"><strong>Personal hint</strong><span>{c.clue || "Empty"}</span></p>
      </header>
      <ErrorLine message={error || submit.error} />
      <div className="capture-columns">
        <div className="detail-primary">
          <section className="paper">
            <div className="section-title">
              <h2>Original item</h2>
              {c.kind === "text" && c.digest && <a href={fileURL(c.digest)} target="_blank" rel="noreferrer">
                Download text <ArrowUpRight size={14} />
              </a>}
            </div>
            {c.kind === "image" && c.digest && <CaptureImage digest={c.digest} name={c.filename || "Original image"} primary />}
            {c.url && <a className="source-url" href={c.url} target="_blank" rel="noreferrer">
              <Link2 size={17} /><span>{c.url}</span><ArrowUpRight size={15} />
            </a>}
            {c.content_message && <p className="dim">{c.content_message}</p>}
            {c.original_text && <details>
              <summary>{c.kind === "link" ? "Retrieved text" : "Shared text"}</summary>
              <p className="verbatim">{c.original_text}</p>
            </details>}
            {c.kind === "image" && <details>
              <summary>Recognized text</summary>
              <p className="verbatim">{c.ocr_text || (processing ? "Recognizing on this device…" : "No text found")}</p>
            </details>}
            {c.kind !== "text" && <button type="button" className="text-button capture-retry"
              disabled={submit.busy} onClick={() => void submit.run(async () => {
                await api("/api/captures/" + id + "/processing/" + (processing ? "cancel" : "retry"), { method: "POST" });
                refresh();
              })}>{processing ? "Cancel processing" : "Try again"}</button>}
            {c.summary && <><h3>Generated summary</h3><p>{c.summary}</p></>}
          </section>
          <section className="paper capture-materials" aria-label="Additional material">
            <div className="section-title">
              <h2>Additional material</h2>
              <button type="button" className="text-button" onClick={() => { setAdding(true); setReceipt(""); }}>
                <Plus size={15} />Add material
              </button>
            </div>
            {receipt && <div className="capture-material-receipt">
              <p role="status">{receipt}</p>
              {tools && <button type="button" className="text-button" onClick={continueOrganizing}>Continue organizing</button>}
            </div>}
            {materials.length === 0 ? <p className="dim">Add text, screenshots, or video.</p> :
              materials.map(m => <div className="material" key={m.id}>
                <small className="dim">{m.source} · {date(m.created_at)}</small>
                {m.kind === "text" ? <p className="verbatim"><FileText size={15} /> {m.text}</p>
                  : m.kind === "video" ? <video controls preload="metadata" src={fileURL(m.digest!)} />
                  : <CaptureImage digest={m.digest!} name={m.filename || "Additional screenshot"} />}
              </div>)}
          </section>
          {c.thoughts.length > 0 && <section>
            <h2>Related thoughts</h2><ThoughtList items={c.thoughts} associate={associate} open={open} />
          </section>}
        </div>
        <div className="capture-tools" ref={toolsSection} tabIndex={-1} aria-label="Personal notes">
          {tools}
          {c.card_id ? <section className="paper organize">
            <h2>Saved to</h2>
            <button className="text-button" onClick={() => open("card/" + c.card_id)}>
              <BookOpen size={16} />{c.card_title}<ArrowUpRight size={14} />
            </button>
          </section> : <details className="paper organize capture-organizer">
            <summary>Create card</summary>
            <form onSubmit={(e) => {
              e.preventDefault();
              void submit.run(async () => {
                const card = await api<Card>("/api/captures/" + id + "/confirm", json("PUT", { title, kind }));
                refresh();
                open("card/" + card.id);
              });
            }}>
              <label>Type
                <select value={kind} onChange={e => setKind(e.target.value)} required>
                  <option value="">Choose a card type</option>
                  {Object.entries(kinds).map(([key, label]) => <option key={key} value={key}>{label}</option>)}
                </select>
              </label>
              {kind && <>
                <label>{kind === "book" ? "Book title" : "Title"}
                  <input value={title} maxLength={240}
                    placeholder={kind === "book" ? "Add or edit the book title" : "Enter a title"}
                    onChange={e => { setDirty(true); setTitle(e.target.value); }} required />
                </label>
                {kind === "book" && c.candidate && <p className="dim small">Suggested title from image · {c.candidate}</p>}
                {kind === "book" && c.ocr_status === "failed" && <p className="dim small">No text found. Enter the book title manually.</p>}
                <ErrorLine message={submit.error} />
                <button className="primary" disabled={submit.busy || !title.trim()}>
                  {kind === "book" ? "Confirm book title" : "Confirm title"}
                </button>
              </>}
            </form>
          </details>}
        </div>
      </div>
      {adding && <Dialog title="Additional material" close={() => setAdding(false)}>
        <Supplement id={id} stored={material => {
          setReceived(previous => [...previous.filter(p => p.id !== material.id && !c.materials.some(m => p.id === m.id)), material]);
          refresh();
        }} saved={labels => {
          setReceipt("Saved " + labels.join(" and ").toLowerCase() + ".");
          setAdding(false);
        }} />
      </Dialog>}
    </>
  );
}

export function CardDetail({
  id,
  revision,
  refresh,
  open,
  associate, back,
  library,
}: DetailProps & { library: Library }) {
  const { data: c, error } = useResource<FullCard>(
    "/api/cards/" + id,
    revision,
  );
  const [editVersion,setEditVersion]=useState(1);
  const [rename, setRename] = useState(false),
    [draft, setDraft] = useState(""),
    [linking, setLinking] = useState(false),
    [note, setNote] = useState("");
  const change = useSubmit();
  if (!c) return <p role="status">{error || "Loading card…"}</p>;
  const standalone = library.thoughts.filter(
    (t) => !t.card_id && !t.capture_id,
  );
  const patch = (update: object) =>
    change.run(async () => {
      await mutate({kind:"cards",id},c.version,update);
      refresh();
    });
  return (
    <>
      <button className="back" onClick={back}>
        <ArrowLeft size={15} />
        Back to list
      </button>
      <div className="detail-title">
        <h1>{c.title}</h1>
        <button
          className="icon-btn"
          aria-label="Edit title"
          onClick={() => {
            setEditVersion(c.version);setDraft(c.title);
            setRename(true);
          }}
        >
          <Pencil size={16} />
        </button>
      </div>
      <div className="metadata">
        <BookOpen size={15} />
        {kinds[c.kind]}
        <i />
        Added {date(c.created_at)}
      </div>
      <ErrorLine message={error || change.error} />
      {c.kind === "book" && (
        <section className="status-strip">
          <label>
            Reading status
            <select
              value={c.reading}
              disabled={change.busy}
              onChange={(e) => void patch({ reading: e.target.value })}
            >
              {Object.entries(readings).map(([k, v]) => (
                <option key={k} value={k}>
                  {v}
                </option>
              ))}
            </select>
          </label>
          <label>
            Purchase status
            <select
              value={c.purchase}
              disabled={change.busy}
              onChange={(e) => void patch({ purchase: e.target.value })}
            >
              {Object.entries(purchases).map(([k, v]) => (
                <option key={k} value={k}>
                  {v}
                </option>
              ))}
            </select>
          </label>
        </section>
      )}
      {c.summary && (
        <section className="paper">
          <h2>Generated summary</h2>
          <p>{c.summary}</p>
        </section>
      )}
      <div className="book-columns">
        <section>
          <div className="section-title">
            <h2>
              Original item <small>{c.captures.length}</small>
            </h2>
          </div>
          {c.captures.map((source) => (
            <article className="paper source-card" key={source.id}>
              {source.kind==="image" && source.digest && (
                <a
                  className="original-preview"
                  href={fileURL(source.digest)}
                  target="_blank"
                  rel="noreferrer"
                >
                  <img
                    src={previewURL(source.digest)}
                    alt={"“" + c.title + "” original image"}
                  />
                </a>
              )}
              {source.url && (
                <a
                  className="source-url"
                  href={source.url}
                  target="_blank"
                  rel="noreferrer"
                >
                  <Link2 size={16} />
                  {source.url}
                </a>
              )}
              <div className="metadata">
                {source.digest ? <ImageIcon size={14} /> : <Link2 size={14} />}{" "}
                {source.source}
                <i />
                {date(source.captured_at)}
              </div>
              <button
                className="text-button"
                onClick={() => open("capture/" + source.id)}
              >
                View saved item
                <ArrowUpRight size={14} />
              </button>
            </article>
          ))}
        </section>
        <section>
          <div className="section-title">
            <h2>
              My thoughts <small>{c.thoughts.length}</small>
            </h2>
            <button
              className="text-button"
              onClick={() => {
                setNote(standalone[0]?.id || "");
                setLinking(true);
              }}
            >
              <Plus size={15} />
              Related thoughts
            </button>
          </div>
          {c.thoughts.length ? (
            <ThoughtList items={c.thoughts} associate={associate} open={open} />
          ) : (
            <div className="paper">
              <p className="dim">You can link an earlier thought here.</p>
            </div>
          )}
        </section>
      </div>
      {rename && (
        <Dialog title="Edit title" close={() => setRename(false)}>
          <form
            onSubmit={(e) => {
              e.preventDefault();
              void change.run(async () => {
                await mutate({kind:"cards",id},editVersion,{title:draft});
                refresh();
                setRename(false);
              });
            }}
          >
            <label>
              Title
              <input
                autoFocus
                value={draft}
                onChange={(e) => setDraft(e.target.value)}
                maxLength={240}
                required
              />
            </label>
            <ErrorLine message={change.error} />
            <div className="actions">
              <button className="primary" disabled={change.busy}>
                Save title
              </button>
            </div>
          </form>
        </Dialog>
      )}
      {linking && (
        <Dialog title="Related thoughts" close={() => setLinking(false)}>
          {standalone.length ? (
            <form
              onSubmit={(e) => {
                e.preventDefault();
                void change.run(async () => {
                  const target=standalone.find(t=>t.id===note);if(!target)throw new Error("This thought has changed.");
                  await mutate({kind:"thoughts",id:note},target.version,{card_id:id,capture_id:null});
                  refresh();
                  setLinking(false);
                });
              }}
            >
              <label>
                Choose an unlinked thought
                <select value={note} onChange={(e) => setNote(e.target.value)}>
                  {standalone.map((t) => (
                    <option value={t.id} key={t.id}>
                      {t.text}
                    </option>
                  ))}
                </select>
              </label>
              <ErrorLine message={change.error} />
              <div className="actions">
                <button className="primary" disabled={change.busy}>
                  Save link
                </button>
              </div>
            </form>
          ) : (
            <p className="dim">
              No unlinked thoughts yet. Capture one here or use the Mac shortcut.
            </p>
          )}
        </Dialog>
      )}
    </>
  );
}
