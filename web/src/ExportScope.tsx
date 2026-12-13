import { useEffect, useRef, useState } from "react";
import { api, json } from "./data";
import { Dialog, ErrorLine, useSubmit } from "./Forms";
import { downloadExport, type Ref } from "./operations";
import "./ExportScope.css";

type Source = Ref & {
  name: string;
  textKinds: string[];
  sources: { name: string; origin: string | null; url: string | null }[];
  files: { name: string; kind: string; digest: string }[];
};
type Preview = {
  selected: Ref[];
  base: Source[];
  options: Source[];
  includedDraftCount: number;
  omittedDraftCount: number;
  previewHash: string;
};
const same = (a: Ref, b: Ref) => a.kind === b.kind && a.id === b.id;

function SourceContents({ source }: { source: Source }) {
  return <div className="export-contents">
    <p>Text and notes · {source.textKinds.join(", ") || "No saved text"}</p>
    <p>Source details · {source.sources.length ? source.sources.map(s =>
      [s.origin, s.name, s.url && s.url !== s.name ? s.url : ""].filter(Boolean).join(" · ")
    ).join(" · ") : "IDs, timestamps, and versions of selected items"}</p>
    <p>Images and other originals · {source.files.length ?
      source.files.map(f => f.kind + " “" + f.name + "”").join(", ") : "No original files"}</p>
  </div>;
}

export function ExportActions({ items, revision }: { items: Ref[]; revision: number }) {
  const [editing, setEditing] = useState(false);
  const [additional, setAdditional] = useState<Ref[]>([]);
  const [confirmed, setConfirmed] = useState<Ref[]>([]);
  const [file, setFile] = useState<(Awaited<ReturnType<typeof downloadExport>> & { names: string[] }) | null>(null);
  const [result, setResult] = useState<{ query: string; data?: Preview; error?: string }>();
  const [refresh, setRefresh] = useState(0);
  const submit = useSubmit();
  const query = JSON.stringify({ items, additional });
  const stamp = query + "@" + revision + "/" + refresh;
  const preview = result?.query === stamp ? result : undefined;
  const displayed = preview?.data ?? result?.data;
  const mounted = useRef(false);
  useEffect(() => {
    mounted.current = true;
    return () => { mounted.current = false; };
  }, []);
  useEffect(() => () => { if (file) URL.revokeObjectURL(file.url); }, [file]);
  useEffect(() => {
    if (!editing) return;
    const controller = new AbortController();
    void api<Preview>("/api/export/preview", {
      ...json("POST", JSON.parse(query)), signal: controller.signal,
    }).then(data => {
      if (!controller.signal.aborted) setResult({ query: stamp, data });
    }).catch(error => {
      if (!controller.signal.aborted) setResult({ query: stamp, error: error.message || "Could not load export details" });
    });
    return () => controller.abort();
  }, [editing, query, stamp]);

  function generate(data?: Preview) {
    setFile(null);
    void submit.run(async () => {
      const archive = await downloadExport(data?.selected ?? items, data?.previewHash);
      if (!mounted.current) { URL.revokeObjectURL(archive.url); return; }
      const extras = data ? additional : [];
      const names = data ? [...data.base, ...data.options.filter(s => extras.some(r => same(r, s)))].map(s => s.name) : [];
      setFile({ ...archive, names });
      setConfirmed(extras);
      setEditing(false);
    });
  }
  function edit() {
    setFile(null);
    setResult(undefined);
    setAdditional(confirmed);
    setEditing(true);
  }
  return <>
    <button disabled={!items.length || submit.busy} onClick={() => generate()}>
      {submit.busy && !editing ? "Preparing…" : "Export Markdown and originals"}
    </button>
    <button disabled={!items.length || submit.busy} onClick={edit}>Edit selection</button>
    {file && <section className="paper" aria-label="Review export before downloading">
      <strong>This ZIP is unencrypted. Anyone with the file can read its contents.</strong>
      <p>{file.names.length > 0 ? "Selected items · " + file.names.join(", ") + "." : "Selected items · " + items.length + "."}
         The export includes linked originals, source text, thoughts, recognized text, and additional material. A complete draft is included only when you select all its sources.</p>
      {file.omittedDrafts > 0 && <p role="status">Drafts excluded because some sources were left out · {file.omittedDrafts}</p>}
      <p>The export excludes system pairing codes, device tokens, and model API keys. It keeps any secrets you wrote in your items. Save the ZIP in a private folder and place it in an encrypted disk image before sharing it.</p>
      <a download="Jianxiang.zip" href={file.url}>Download ZIP</a>
    </section>}
    {file && <small role="status">Export ready</small>}
    {!editing && <ErrorLine message={submit.error} />}
    {editing && <Dialog title="Choose what to export" close={() => { if (!submit.busy) setEditing(false); }}>
      {displayed && <>
        <p><strong>Selected</strong> · {displayed.base.map(s => s.name).join(", ")}</p>
        {displayed.options.length > 0 ? <>
          <p>Selecting extra sources adds the content below. A shared draft is included in full only when you select all its sources.</p>
          {displayed.options.map(s => <div className="export-option" key={s.kind + s.id}>
            <label><input type="checkbox" aria-label={"Add source " + s.name}
              checked={additional.some(r => same(r, s))} disabled={submit.busy}
              onChange={e => setAdditional(e.target.checked ? [...additional, { kind: s.kind, id: s.id }] : additional.filter(r => !same(r, s)))} />
              Add source {s.name}</label>
            <SourceContents source={s} />
          </div>)}
        </> : <p>No additional sources available.</p>}
      </>}
      {preview?.data ?
        <p role="status">Items to export · {preview.data.selected.length} · Drafts included · {preview.data.includedDraftCount} · Drafts with missing sources skipped · {preview.data.omittedDraftCount}</p>
      : !preview?.error && <p role="status">Checking items, drafts, and files…</p>}
      <ErrorLine message={preview?.error || submit.error} />
      {(preview?.error || submit.error) && <button disabled={submit.busy} onClick={() => setRefresh(n => n + 1)}>Refresh preview</button>}
      <div className="jx-actions">
        <button className="primary" disabled={!preview?.data || submit.busy} onClick={() => generate(preview?.data)}>Confirm and create ZIP</button>
        <button disabled={submit.busy} onClick={() => setEditing(false)}>Cancel</button>
      </div>
    </Dialog>}
  </>;
}
