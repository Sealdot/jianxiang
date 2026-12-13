import { useEffect, useRef, useState } from "react";
import { api, formatSize, json } from "./data";
import { Dialog, ErrorLine, useSubmit } from "./Forms";

// Mixed unified-item export: one item from its detail page or an explicitly
// checked batch. The server seals the preview with a hash; the export refuses
// to run on a stale seal so changed content is never exported silently.

export type MixedRef = { kind: "items"; id: string };

export interface MixedPart {
  id: string;
  kind: string;
  position: number;
  text: string | null;
  url: string | null;
  digest: string | null;
  filename: string | null;
  mime: string | null;
  size: number | null;
  ocr_text: string | null;
  candidate: string | null;
  available: boolean;
}

export interface MixedItem {
  id: string;
  version: number;
  source: string;
  captured_at: string;
  manifest_hash: string;
  title: string;
  parts: MixedPart[];
}

export interface MixedPreview {
  selected: MixedRef[];
  items: MixedItem[];
  previewHash: string;
  libraryId?: string;
  serverInstanceId?: string;
}

const PART_LABEL: Record<string, string> = {
  text: "Text",
  link: "Link",
  image: "Image",
  pdf: "PDF",
  file: "File",
};

export function mixedPreview(items: string[]) {
  return api<MixedPreview>(
    "/api/items/export/preview",
    json("POST", { items: items.map((id) => ({ kind: "items", id })) }),
  );
}

export async function downloadMixed(
  items: string[],
  previewHash: string,
  originals: string[],
  scope: Pick<MixedPreview,"libraryId"|"serverInstanceId">,
) {
  const r = await fetch(
    "/api/items/export",
    {...json("POST", {items:items.map(id=>({kind:"items",id})),originals,previewHash}),
      headers:{"Content-Type":"application/json","X-JX-Library":scope.libraryId || "","X-JX-Instance":scope.serverInstanceId || ""}},
  );
  if (!r.ok) {
    const detail = (await r.json().catch(() => ({}))).detail;
    throw new Error(
      typeof detail === "string" ? detail : "Export failed. Check the original files and device authorization.",
    );
  }
  return { url: URL.createObjectURL(await r.blob()) };
}

export function MixedExport({ items }: { items: string[] }) {
  const [editing, setEditing] = useState(false);
  const [chosen, setChosen] = useState<Set<string>>(new Set());
  const [file, setFile] = useState<{ url: string } | null>(null);
  const [result, setResult] = useState<{ data?: MixedPreview; error?: string }>();
  const [refresh, setRefresh] = useState(0);
  const submit = useSubmit();
  const mounted = useRef(false);
  const query = JSON.stringify(items);
  useEffect(() => {
    mounted.current = true;
    return () => {
      mounted.current = false;
    };
  }, []);
  useEffect(
    () => () => {
      if (file) URL.revokeObjectURL(file.url);
    },
    [file],
  );
  useEffect(() => {
    if (!editing) return;
    const controller = new AbortController();
    void mixedPreview(items)
      .then((data) => {
        if (controller.signal.aborted) return;
        setChosen(new Set(data.items.flatMap((i) => i.parts.filter((p) => p.digest && p.available).map((p) => p.id))));
        setResult({ data });
      })
      .catch((error) => {
        if (!controller.signal.aborted)
          setResult({ error: error.message || "Could not load export details" });
      });
    return () => controller.abort();
  }, [editing, query, refresh]);

  function toggle(part: string, on: boolean) {
    setChosen((old) => {
      const next = new Set(old);
      if (on) next.add(part);
      else next.delete(part);
      return next;
    });
  }

  function generate(preview: MixedPreview, originals: string[]) {
    setFile(null);
    void submit.run(async () => {
      const archive = await downloadMixed(items, preview.previewHash, originals,preview);
      if (!mounted.current) {
        URL.revokeObjectURL(archive.url);
        return;
      }
      setFile(archive);
      setEditing(false);
    });
  }

  const preview = result?.data;
  const total = preview
    ? preview.items.flatMap((i) => i.parts).filter((p) => p.digest).length
    : 0;
  return (
    <>
      <button disabled={!items.length || submit.busy} onClick={() => setEditing(true)}>
        Export selected items
      </button>
      {file && (
        <section className="paper" aria-label="Review export before downloading">
          <strong>This ZIP is unencrypted. Anyone with the file can read its contents.</strong>
          <p>
            Selected items · {items.length}. The ZIP contains your text, links, source information, a list of parts, and the selected originals with filenames and SHA-256 checksums. Save it in a private folder and place it in an encrypted disk image before sharing it.
          </p>
          <a download="Jianxiang-items.zip" href={file.url}>
            Download ZIP
          </a>
        </section>
      )}
      {!editing && <ErrorLine message={submit.error} />}
      {editing && (
        <Dialog title="Export selected items" close={() => !submit.busy && setEditing(false)}>
          {preview ? (
            <>
              {preview.items.map((item) => (
                <div className="export-option" key={item.id}>
                  <p>
                    <strong>{item.title}</strong> · {item.source} ·{" "}
                    {item.captured_at.slice(0, 10)} · Version {item.version}
                  </p>
                  {item.parts.map((part) => (
                    <p key={part.id} className="export-contents">
                      {PART_LABEL[part.kind] || part.kind} · Part {part.id.slice(0, 8)}
                      {part.text ? ` · ${part.text.slice(0, 40)}` : ""}
                      {part.url ? ` · ${part.url}` : ""}
                      {part.digest && (
                        <label>
                          <input
                            type="checkbox"
                            disabled={!part.available || submit.busy}
                            checked={chosen.has(part.id)}
                            onChange={(e) => toggle(part.id, e.target.checked)}
                          />
                          Original “{part.filename || "Untitled"}
                          {formatSize(part.size) ? " · " + formatSize(part.size) : ""}”
                          {part.available ? "" : " (unavailable and excluded from export)"}
                        </label>
                      )}
                    </p>
                  ))}
                </div>
              ))}
              <p role="status">
                Items to export · {preview.items.length} · Originals · {chosen.size}/{total}.
              </p>
            </>
          ) : (
            !result?.error && <p role="status">Checking selected items and originals…</p>
          )}
          <ErrorLine message={result?.error || submit.error} />
          {result?.error && (
            <button disabled={submit.busy} onClick={() => setRefresh((n) => n + 1)}>
              Refresh preview
            </button>
          )}
          <div className="jx-actions">
            <button
              className="primary"
              disabled={!preview || submit.busy}
              onClick={() => preview && generate(preview, [...chosen])}
            >
              Confirm and create ZIP
            </button>
            <button disabled={submit.busy} onClick={() => setEditing(false)}>
              Cancel
            </button>
          </div>
        </Dialog>
      )}
    </>
  );
}
