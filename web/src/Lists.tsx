import {
  ArrowUpRight,
  BookOpen,
  ChevronRight,
  FileText,
  Image as ImageIcon,
  Inbox,
  Link2,
  MessageSquare,
  NotebookPen,
  Paperclip,
} from "lucide-react";
import { type ReactNode } from "react";
import {
  captureTitle,
  date,
  itemTitle,
  previewURL,
  go,
  kinds,
  readings,
  status,
  type Capture,
  type Card,
  type Item,
  type Thought,
} from "./data";

export function Empty({
  type,
  title,
  children,
}: {
  type: "inbox" | "thoughts" | "shelf";
  title: string;
  children?: ReactNode;
}) {
  const Icon =
    type === "inbox" ? Inbox : type === "thoughts" ? NotebookPen : BookOpen;
  return (
    <div className="empty">
      <span className="empty-icon">
        <Icon size={28} strokeWidth={1.4} />
      </span>
      <h3>{title}</h3>
      {children && <p>{children}</p>}
    </div>
  );
}
export function Badge({ value }: { value: string }) {
  return (
    <span
      className={
        "badge " +
        (["Needs more detail", "Needs review", "Waiting for recognition"].includes(value)
          ? "ochre"
          : ["Archived", "Material added", "Reading"].includes(value)
            ? "green"
            : "")
      }
    >
      {value}
    </span>
  );
}
export function CaptureList({
  items,
  open,
}: {
  items: Capture[];
  open: (route: string) => void;
}) {
  return (
    <div className="source-list">
      {items.map((c) => (
        <button
          className="source-row"
          key={c.id}
          onClick={() => open("capture/" + c.id)}
        >
          <span className={"thumbnail " + c.kind}>
            {c.kind==="image" && c.digest ? (
              <img src={previewURL(c.digest)} alt="" loading="lazy" />
            ) : c.kind === "link" ? (
              <Link2 />
            ) : (
              <ImageIcon />
            )}
          </span>
          <span className="row-copy">
            <strong>{captureTitle(c)}</strong>
            <small>
              {c.source}
              <i /> {date(c.captured_at)}
            </small>
          </span>
          <Badge value={status(c)} />
          <ChevronRight className="muted" size={17} />
        </button>
      ))}
    </div>
  );
}
export function ItemList({
  items,
  open,
  local,
}: {
  items: Item[];
  open: (route: string) => void;
  local?: Set<string>;
}) {
  return (
    <div className="source-list">
      {items.map((it) => {
        const first = it.parts?.[0];
        return (
          <button
            className="source-row"
            key={it.id}
            onClick={() => open("item/" + it.id)}
          >
            <span className={"thumbnail " + (first?.kind || "file")}>
              {first?.kind === "image" && first.digest ? (
                <img src={previewURL(first.digest)} alt="" loading="lazy" />
              ) : first?.kind === "link" ? (
                <Link2 />
              ) : first?.kind === "text" ? (
                <MessageSquare />
              ) : first?.kind === "pdf" ? (
                <FileText />
              ) : (
                <Paperclip />
              )}
            </span>
            <span className="row-copy">
              <strong>{itemTitle(it)}</strong>
              <small>
                {it.source}
                <i /> {date(it.captured_at)}
                {local?.has(it.id) && (
                  <>
                    <i /> Browser library
                  </>
                )}
                {(it.parts?.length || 0) > 1 && (
                  <>
                    <i /> {it.parts.length} parts
                  </>
                )}
              </small>
            </span>
            <ChevronRight className="muted" size={17} />
          </button>
        );
      })}
    </div>
  );
}
export function ThoughtList({
  items,
  associate,
  open,
}: {
  items: Thought[];
  associate: (t: Thought) => void;
  open: (route: string) => void;
}) {
  return (
    <div className="thought-list">
      {items.map((t) => (
        <article className="thought" key={t.id}>
          <div className="metadata">
            <MessageSquare size={15} />
            <span>{t.source}</span>
            <i />
            {date(t.captured_at)}
          </div>
          <p className="verbatim">{t.text}</p>
          <div className="note-links"><button className="text-button light" onClick={()=>open("thought/"+t.id)}>View thought</button>
            {t.card_title && t.linked_card_id && (
              <button
                className="text-button"
                onClick={() => open("card/" + t.linked_card_id)}
              >
                <BookOpen size={14} />
                {t.card_title}
                <ArrowUpRight size={13} />
              </button>
            )}
            {t.capture_id && (
              <button
                className="text-button"
                onClick={() => open("capture/" + t.capture_id)}
              >
                Saved item
                <ArrowUpRight size={13} />
              </button>
            )}
            <button className="text-button light" onClick={() => associate(t)}>
              <Link2 size={14} />
              {t.card_id || t.capture_id ? "Change link" : "Link item"}
            </button>
          </div>
        </article>
      ))}
    </div>
  );
}
export function CardList({
  items,
  open = go,
}: {
  items: Card[];
  open?: (route: string) => void;
}) {
  return (
    <div className="shelf-grid">
      {items.map((c) => (
        <button
          className="shelf-card"
          key={c.id}
          onClick={() => open("card/" + c.id)}
        >
          <span className="book-spine" />
          <span className="card-kind">
            <BookOpen size={14} />
            {kinds[c.kind]}
          </span>
          <strong>{c.title}</strong>
          <span className="card-bottom">
            <span>{c.source_count} {c.source_count === 1 ? "original" : "originals"}</span>
            {c.kind === "book" && <Badge value={readings[c.reading]} />}
          </span>
        </button>
      ))}
    </div>
  );
}
