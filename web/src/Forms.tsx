import { isWebURL } from "./timeline";
import { activeScope, workspaceSession } from "./libraryScope";
import { mutate, saveItem, type NewItemPart } from "./operations";
import {
  useEffect,
  useRef,
  useState,
  type FormEvent,
  type ReactNode,
} from "react";
import { ImagePlus, Paperclip, ArrowUp, X } from "lucide-react";
import {
  api,
  captureTitle,
  json,
  mime,
  newID,
  type Library,
  type Material,
  type Thought,
} from "./data";

export function Dialog({
  title,
  children,
  close,
}: {
  title: string;
  children: ReactNode;
  close: () => void;
}) {
  const ref = useRef<HTMLDialogElement>(null);
  const composing = useRef(false);
  useEffect(() => {
    const dialog = ref.current;
    if (!dialog) return;
    if (typeof dialog.showModal === "function") {
      dialog.showModal();
      return () => dialog.close();
    }
    const previous = document.activeElement;
    dialog.classList.add("work-template-fallback");
    dialog.setAttribute("open", "");
    dialog.querySelector<HTMLElement>("button")?.focus();
    return () => {
      dialog.removeAttribute("open");
      if (previous instanceof HTMLElement && previous.isConnected) previous.focus();
    };
  }, []);
  return (
    <dialog
      ref={ref}
      role="dialog"
      aria-modal="true"
      onCompositionStart={() => { composing.current = true; }}
      onCompositionEnd={() => { composing.current = false; }}
      onKeyDown={(e) => {
        if (composing.current || e.nativeEvent.isComposing || e.nativeEvent.keyCode === 229) return;
        if (!ref.current?.classList.contains("work-template-fallback")) return;
        if (e.key === "Escape") { e.preventDefault(); close(); }
        if (e.key !== "Tab") return;
        const controls = [...ref.current.querySelectorAll<HTMLElement>("button:not(:disabled),a[href],input,select,textarea")];
        const wrap = e.shiftKey ? controls[0] : controls[controls.length-1];
        if (document.activeElement === wrap) {
          e.preventDefault();
          (e.shiftKey ? controls[controls.length-1] : controls[0])?.focus();
        }
      }}
      onCancel={(e) => {
        e.preventDefault();
        if (!composing.current) close();
      }}
      aria-label={title}
    >
      <div className="dialog-heading">
        <h2>{title}</h2>
        <button className="icon-btn" aria-label="Close" onClick={close}>
          <X size={19} />
        </button>
      </div>
      {children}
    </dialog>
  );
}
export function ErrorLine({ message }: { message?: string }) {
  return message ? (
    <p role="alert" className="error">
      {message}
    </p>
  ) : null;
}
export function useSubmit() {
  const [busy, setBusy] = useState(false),
    [error, setError] = useState("");
  const running = useRef(false);
  async function run(action: () => Promise<void>) {
    if (running.current) return;
    running.current = true;
    setBusy(true);
    setError("");
    try {
      await action();
    } catch (e) {
      setError(e instanceof Error ? e.message : "Cannot connect to the service");
    } finally {
      running.current = false;
      setBusy(false);
    }
  }
  return { busy, error, run };
}

export function CaptureForm({saved, visible}: {saved: (id:string) => void; visible:boolean}) {
  const storage = workspaceSession();
  const draftKey = "jx-quick-draft";
  const [text,setText] = useState(() => storage.getItem(draftKey) || "");
  const [files,setFiles] = useState<File[]>([]);
  const [notice,setNotice] = useState("");
  const [extras,setExtras] = useState(false);
  const [url,setURL] = useState("");
  const [clue,setClue] = useState("");
  const field = useRef<HTMLTextAreaElement>(null);
  const picker = useRef<HTMLInputElement>(null);
  const composing = useRef(false);
  const {run,busy,error} = useSubmit();
  const ready = !!(text.trim() || url.trim() || files.length);
  useEffect(() => {
    if (!notice) return;
    const timer = setTimeout(() => setNotice(""),3000);
    return () => clearTimeout(timer);
  }, [notice]);
  useEffect(() => {
    const el = field.current;
    if (!el || !visible) return;
    el.style.height = "auto";
    el.style.height = Math.min(210,el.scrollHeight) + "px";
  }, [text,visible]);
  function change(value:string) {
    setText(value);
    setNotice("");
    if (value) storage.setItem(draftKey,value);
    else storage.removeItem(draftKey);
  }
  function submit(e: FormEvent) {
    e.preventDefault();
    if (!ready || composing.current || busy) return;
    void run(async () => {
      const parts: NewItemPart[] = [];
      const plainURL = !url.trim() && isWebURL(text);
      if (text.trim()) parts.push(plainURL ? {kind:"link",url:text} : {kind:"text",text});
      if (url.trim()) parts.push({kind:"link",url:url.trim()});
      for (const file of files) {
        const m = mime(file);
        parts.push({
          kind: m.startsWith("image/") ? "image" : m === "application/pdf" ? "pdf" : "file",
          file, filename: file.name, mime: m,
        });
      }
      const receipt = await saveItem({
        id:newID(), source:"Web Capture", captured_at:new Date().toISOString(), parts,
        name:text.trim() || url.trim() || files[0]?.name, clue:clue.trim() || undefined,
      });
      change("");
      setURL("");
      setClue("");
      setFiles([]);
      setExtras(false);
      setNotice("Saved");
      saved(receipt.id);
      requestAnimationFrame(() => {
        const editor = field.current;
        const active = document.activeElement;
        if (editor && !editor.form?.hidden && (active === document.body || editor.form?.contains(active))) {
          editor.focus({preventScroll:true});
        }
      });
    });
  }
  return <form className="quick-capture" hidden={!visible} onSubmit={submit}
    onDragOver={e => e.preventDefault()}
    onDrop={e => {
      e.preventDefault();
      const added = Array.from(e.dataTransfer.files);
      if (!busy) setFiles(old => [...old,...added]);
    }}>
    <textarea ref={field} rows={1} autoFocus={visible} readOnly={busy} value={text}
      aria-label="Quick Capture" placeholder="Write a thought or paste a link…"
      onCompositionStart={() => { composing.current = true; }}
      onCompositionEnd={() => { composing.current = false; }}
      onChange={e => change(e.target.value)}
      onPaste={e => {
        const added = Array.from(e.clipboardData.files);
        if (!busy && added.length) {
          e.preventDefault();
          setFiles(old => [...old,...added]);
        }
      }}
      onKeyDown={e => {
        if (composing.current || e.nativeEvent.isComposing || e.nativeEvent.keyCode === 229) return;
        if (e.key === "Enter" && !e.shiftKey) {
          e.preventDefault();
          if (!e.repeat) e.currentTarget.form?.requestSubmit();
        } else if (e.key === "Escape") {
          e.preventDefault();
          e.currentTarget.blur();
          if (ready) setNotice("Draft kept");
        }
      }}/>
    {files.length > 0 && <div className="quick-files">{files.map((file,i) =>
      <button key={i} type="button" disabled={busy} onClick={() => setFiles(old => old.filter((_,j) => j !== i))}
        aria-label={"Remove attachment " + file.name}>{file.name}<X size={14}/></button>)}</div>}
    <div id="extra-content" className="quick-options" hidden={!extras}>
      <label>Source URL (optional)<input type="url" onInvalid={() => setExtras(true)} disabled={busy} placeholder="https://" value={url} onChange={e => setURL(e.target.value)}/></label>
      <label>Personal hint (optional)<input value={clue} disabled={busy} onChange={e => setClue(e.target.value)}/></label>
    </div>
    <div className="quick-actions">
      <input hidden ref={picker} type="file" multiple aria-label="Attachments" onChange={e => {
        const added = Array.from(e.target.files || []);
        setFiles(old => [...old,...added]);
        e.target.value = "";
      }}/>
      <button className="quick-attach" type="button" disabled={busy} onClick={() => picker.current?.click()}
        aria-label="Add attachment" title="Add attachment"><Paperclip size={18}/></button>
      <button type="button" aria-expanded={extras} aria-controls="extra-content" onClick={() => setExtras(!extras)}>Link & hint</button>
      <span role="status">{notice}</span>
      <small>Shift ↵ for a new line</small>
      <button className="primary" type="submit" disabled={!ready || busy}>
        {busy ? "Saving…" : "Save"} <ArrowUp size={15}/>
      </button>
    </div>
    <ErrorLine message={error}/>
  </form>;
}

export function ThoughtForm({ saved }: { saved: () => void }) {
  const scope=activeScope();
  const key="jx-note-draft/"+(scope.libraryId||"unpaired")+"/"+(scope.serverInstanceId||"");
  const [initial]=useState<{text:string;id:string;at:string}>(()=> JSON.parse(localStorage.getItem(key)||"null")||{text:"",id:newID(),at:new Date().toISOString()});
  const [text,setText]=useState(initial.text);
  const {id,at}=initial;
  useEffect(()=>{localStorage.setItem(key,JSON.stringify({id,at,text}))},[key,id,at,text]);
  const { busy, run, error } = useSubmit();
  return (
    <form
      onSubmit={(e) => {
        e.preventDefault();
        void run(async () => {
          await api(
            "/api/thoughts/" + id,
            json("PUT", { text, captured_at: at, source: "Web Thought" }),
          );
          localStorage.removeItem(key);
          saved();
        });
      }}
    >
      <label>
        My words
        <textarea
          autoFocus
          rows={5}
          value={text}
          onChange={(e) => setText(e.target.value)}
          placeholder="What’s on your mind?"
          required
        />
      </label>
      <ErrorLine message={error} />
      <div className="actions">
        <button className="primary" disabled={busy || !text.trim()}>
          Save thought
        </button>
      </div>
    </form>
  );
}

export function AssociationForm({
  note,
  library,
  saved,
}: {
  note: Thought;
  library: Library;
  saved: () => void;
}) {
  const [target, setTarget] = useState(
    note.card_id
      ? "card/" + note.card_id
      : note.capture_id
        ? "capture/" + note.capture_id
        : "",
  );
  const { busy, error, run } = useSubmit();
  return (
    <form
      onSubmit={(e) => {
        e.preventDefault();
        void run(async () => {
          const [kind, id] = target.split("/");
          await mutate({kind:"thoughts",id:note.id},note.version,{card_id:kind==="card"?id:null,capture_id:kind==="capture"?id:null});
          saved();
        });
      }}
    >
      <blockquote>{note.text}</blockquote>
      <label>
        Link to
        <select value={target} onChange={(e) => setTarget(e.target.value)}>
          <option value="">Unlinked thought</option>
          <optgroup label="Books and cards">
            {library.cards.map((c) => (
              <option key={c.id} value={"card/" + c.id}>
                {c.title}
              </option>
            ))}
          </optgroup>
          <optgroup label="Saved item">
            {library.captures.map((c) => (
              <option key={c.id} value={"capture/" + c.id}>
                {captureTitle(c)}
              </option>
            ))}
          </optgroup>
        </select>
      </label>
      <ErrorLine message={error} />
      <div className="actions">
        <button className="primary" disabled={busy}>
          Save link
        </button>
      </div>
    </form>
  );
}

export function Supplement({ id, stored, saved }: {
  id: string;
  stored: (material: Material) => void;
  saved: (kinds: string[]) => void;
}) {
  const [text, setText] = useState("");
  const [file, setFile] = useState<File>();
  const [showFile, setShowFile] = useState(false);
  const [textSaved, setTextSaved] = useState(false);
  const textID = useRef("");
  const fileID = useRef("");
  const { busy, error, run } = useSubmit();
  return (
    <form
      onSubmit={(e) => {
        e.preventDefault();
        void run(async () => {
          const endpoint = "/api/captures/" + id + "/materials/";
          const kinds: string[] = [];
          if (text.trim()) {
            if (!textSaved) {
              textID.current ||= newID();
              const material = await api<Material>(endpoint + textID.current, {
                method: "PUT", headers: { "Content-Type": "text/plain; charset=utf-8" }, body: text,
              });
              setTextSaved(true);
              stored(material);
            }
            kinds.push("Text");
          }
          if (file) {
            fileID.current ||= newID();
            const query = new URLSearchParams({ filename: file.name });
            const material = await api<Material>(endpoint + fileID.current + "?" + query, {
              method: "PUT", headers: { "Content-Type": mime(file) }, body: file,
            });
            stored(material);
            kinds.push(material.kind === "video" ? "Video" : "Image");
          }
          if (kinds.length) saved(kinds);
        });
      }}
    >
      <label>
        Additional text
        <textarea
          rows={4} autoFocus value={text} disabled={busy || textSaved}
          onChange={(e) => { textID.current = ""; setText(e.target.value); }}
        />
      </label>
      <button type="button" className="text-button attachment-toggle"
        aria-expanded={showFile} onClick={() => setShowFile(true)} disabled={busy || showFile}>
        <ImagePlus size={16} /> Screenshot or video
      </button>
      {showFile && (
        <label>
          Additional file
          <input
            type="file"
            disabled={busy}
            accept="image/*,video/*"
            onChange={(e) => { fileID.current = ""; setFile(e.target.files?.[0]); }}
          />
        </label>
      )}
      {textSaved && error && <p role="status">Text saved. You can upload the file again.</p>}
      <ErrorLine message={error} />
      <div className="actions">
        <button className="primary" disabled={busy || (!text.trim() && !file)}>
          {busy ? "Saving…" : "Save material"}
        </button>
      </div>
    </form>
  );
}

export function PairForm({ saved }: { saved: () => void }) {
  const [key, setKey] = useState("");
  const { busy, error, run } = useSubmit();
  return (
    <form
      onSubmit={(e) => {
        e.preventDefault();
        void run(async () => {
          await api("/api/pair", json("POST", { key: key.trim() }));
          saved();
        });
      }}
    >
      <label>
        Pairing code shown in the terminal
        <input
          autoFocus
          type="password"
          value={key}
          required
          onChange={(e) => setKey(e.target.value)}
        />
      </label>
      <ErrorLine message={error} />
      <div className="actions">
        <button className="primary" disabled={busy}>
          Connect library
        </button>
      </div>
    </form>
  );
}
