import { useEffect, useMemo, useRef, useState } from "react";
import { api, json, newID, type ItemPart } from "./data";
import { ErrorLine, useSubmit } from "./Forms";

type Scope = {
  related_thoughts: boolean;
  ocr: boolean;
  personal_clues: boolean;
  supplements: boolean;
};
type Preview = {
  inputs: {
    item: { kind: string; id: string; name: string };
    sources: { id: string; name: string }[];
    thought_count: number;
    materials: unknown[];
  }[];
  limits: Record<string, string>;
  material_scope: Scope;
  input_hash: string;
  library: { libraryId: string; serverInstanceId: string };
  destination: { mode: string; model: string | null; host: string | null };
  snapshot: unknown;
};
type Draft = {
  id: string;
  status: string;
  body: string;
  reason: string;
  stale: boolean;
  revision: number;
};

const states: Record<string, string> = {
  queued: "Queued",
  running: "Generating",
  review: "Ready to review",
  failed: "Generation failed",
  adopted: "Accepted",
  ignored: "Dismissed",
  cancelled: "Canceled",
};
const partLabel = (p: ItemPart) =>
  p.kind === "text"
    ? (p.text ?? "").trim().slice(0, 48) || "Text part"
    : p.kind === "link"
      ? p.url ?? "Link"
      : (p.filename ?? "Original");

/** Light context panel for one unified record's detail page. Collapsed by
 * default; nothing is fetched or sent until the user opens it, previews the
 * exact text, and presses the explicit generate button. The model only ever
 * receives the frozen preview text — original bytes stay in the library. */
export function ItemDistill(props: {
  id: string;
  version: number;
  parts: ItemPart[];
  clue?: string;
  tags?: string[];
  refresh?: () => void;
  open?: boolean;
}) {
  const [open, setOpen] = useState(!!props.open);
  const readable = useMemo(
    () => props.parts.filter((p) => p.kind === "text" || p.kind === "link"),
    [props.parts],
  );
  const files = useMemo(
    () => props.parts.filter((p) => p.kind !== "text" && p.kind !== "link"),
    [props.parts],
  );
  const [picked, setPicked] = useState<Set<string>>(() => new Set(readable.map(part => part.id)));
  const [ocr, setOcr] = useState(false);
  const [clues, setClues] = useState(false);
  const [boundPreview, setPreview] = useState<(Preview & {sourceKey: string})>();
  const [previewError, setPreviewError] = useState<string>();
  const [draft, setDraft] = useState<Draft>();
  const submit = useSubmit();
  const poll = useRef<ReturnType<typeof setTimeout> | undefined>(undefined);

  useEffect(() => () => clearTimeout(poll.current), []);

  const scope: Scope = {
    related_thoughts: false,
    ocr,
    personal_clues: clues,
    supplements: false,
  };
  const chosen = props.parts.filter((p) => picked.has(p.id)).map((p) => p.id);
  const choiceKey = JSON.stringify([props.id, props.version, chosen.slice().sort(), ocr, clues]);
  const preview = open && boundPreview?.sourceKey === choiceKey ? boundPreview : undefined;

  useEffect(() => {
    if (!open || !chosen.length) {
      setPreview(undefined);
      setPreviewError(undefined);
      return;
    }
    const controller = new AbortController();
    api<Preview>("/api/draft-inputs/preview", {
      ...json("POST", {
        selection: [{ kind: "items", id: props.id, parts: chosen }],
        material_scope: scope,
      }),
      signal: controller.signal,
    }).then(
      (data) => {
        if (!controller.signal.aborted) {
          setPreview({...data, sourceKey:choiceKey});
          setPreviewError(undefined);
        }
      },
      (e) => {
        if (!controller.signal.aborted) {
          setPreview(undefined);
          setPreviewError(e.message);
        }
      },
    );
    return () => controller.abort();
    // eslint-disable-next-line react-hooks/exhaustive-deps
  }, [open, choiceKey, ocr, clues, props.id, props.version]);

  const toggle = (id: string) =>
    setPicked((old) => {
      const next = new Set(old);
      if (next.has(id)) next.delete(id);
      else next.add(id);
      return next;
    });

  const generate = () =>
    void submit.run(async () => {
      if (!preview) return;
      const key = "jx-distill/"+preview.library.libraryId+"/"+preview.library.serverInstanceId+"/"+preview.input_hash;
      const id = localStorage.getItem(key) || newID();
      localStorage.setItem(key, id);
      const created = await api<Draft>(
        "/api/drafts",
        json("POST", {
          id,
          selection: [{ kind: "items", id: props.id, parts: chosen }],
          kind: "Summary",
          material_scope: preview.material_scope,
          preview_hash: preview.input_hash,
          library: preview.library,
        }),
      );
      setDraft(created);
      const tick = async () => {
        try {
          const current = await api<Draft>("/api/drafts/" + created.id);
          setDraft(current);
          if (current.status === "queued" || current.status === "running") {
            poll.current = setTimeout(() => void tick(), 1500);
          } else props.refresh?.();
        } catch {
          /* keep the last known state; the workbench still lists it */
        }
      };
      poll.current = setTimeout(() => void tick(), 1500);
    });

  if (!open)
    return (
      <section className="item-distill">
        <button type="button" className="link" onClick={() => setOpen(true)}>
          Create a draft…
        </button>
      </section>
    );

  const offline = preview?.destination.mode === "off";
  return (
    <section className="item-distill">
      <h3>Generate draft</h3>
      <fieldset className="draft-sharing">
        <legend>What the model receives</legend>
        {readable.map((p) => (
          <label key={p.id}>
            <input
              type="checkbox"
              checked={picked.has(p.id)}
              onChange={() => toggle(p.id)}
            />
            {partLabel(p)}
          </label>
        ))}
        {files.map((p) => (
          <label key={p.id}>
            <input
              type="checkbox"
              checked={picked.has(p.id)}
              onChange={() => toggle(p.id)}
            />
            {partLabel(p)} · Sends filenames and recognized text only. Files stay private.
          </label>
        ))}
        <label>
          <input
            type="checkbox"
            checked={ocr}
            onChange={(e) => setOcr(e.target.checked)}
          />
          Text and book titles recognized in images
        </label>
        <label>
          <input
            type="checkbox"
            checked={clues}
            onChange={(e) => setClues(e.target.checked)}
          />
          Personal hints and tags
        </label>
        <small>This selection applies to one draft. Images, PDFs, and attachments stay in your library.</small>
      </fieldset>
      {preview ? (
        <section className="draft-inputs" aria-label="Selected content">
          <p>
            {preview.destination.mode === "http"
              ? `Model ${preview.destination.model ?? ""} · Service ${preview.destination.host ?? ""}`
              : preview.destination.mode === "mock"
                ? `Local mock model ${preview.destination.model ?? ""}`
                : "Model service is off. You can still organize items manually."}
          </p>
          <ul>
            {preview.inputs[0]?.sources.map((s) => (
              <li key={s.id}>
                {s.name}
                {preview.limits[s.id] ? <small> · {preview.limits[s.id]}</small> : null}
              </li>
            ))}
          </ul>
          <details>
            <summary>Preview all text to be sent</summary>
            <pre>{JSON.stringify(preview.snapshot, null, 2)}</pre>
          </details>
        </section>
      ) : null}
      <ErrorLine message={previewError || submit.error} />
      <div>
        <button
          type="button"
          disabled={submit.busy || !preview || offline || !chosen.length}
          onClick={generate}
        >
          Generate summary draft
        </button>
        <button type="button" className="link" onClick={() => setOpen(false)}>
          Collapse
        </button>
      </div>
      {draft ? (
        <section aria-label="Draft results">
          <p>
            Draft · {states[draft.status] ?? draft.status}
            {draft.stale ? " · Item changed. Generate again for the latest version." : ""}
            {draft.status === "failed" && draft.reason ? " · " + draft.reason : ""}
          </p>
          {draft.body ? <blockquote>{draft.body}</blockquote> : null}
        </section>
      ) : null}
    </section>
  );
}
