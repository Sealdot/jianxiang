import { useEffect, useState } from "react";
import { api } from "./data";
import { ErrorLine, useSubmit } from "./Forms";
import { mutate } from "./operations";
import { setLocalMetadata } from "./localstore";
import { hitRoute, type RecordKind } from "./webapi";

// Per-item organize section for the unified detail page. Collapsed by default
// and lazily reads /api/items/{id}/assist only when expanded — everything it
// suggests is explainable from data already in this library (existing tags,
// link domains, filenames, OCR book candidates); accepting a suggestion still
// requires an explicit save, and nothing is sent anywhere else.

export interface AssistResult {
  clue: string;
  tags: string[];
  suggestions: { tag: string; reason: string }[];
  related: { kind: RecordKind; id: string; title: string; reason: string; label: string }[];
}

export function ItemOrganization({
  id,
  version,
  clue = "",
  tags = [],
  local = false,
  refresh,
  open = false,
}: {
  /** Stable item id (uuid). */
  id: string;
  /** Current committed version — used as baseVersion for the paired mutate. */
  version: number;
  /** Saved memory clue (items.clue). */
  clue?: string;
  /** Saved tags, already parsed from items.tags. */
  tags?: string[];
  /** true when the record lives in the unpaired browser library and saves go
   *  through setLocalMetadata in the local library. */
  local?: boolean;
  /** Reloads the parent detail after a successful save. */
  refresh: () => void;
  /** Initial expanded state; the section stays collapsed by default. */
  open?: boolean;
}) {
  const [expanded, setExpanded] = useState(open);
  const [clueDraft, setClueDraft] = useState(clue);
  const [tagDraft, setTagDraft] = useState<string[]>(tags);
  const [newTag, setNewTag] = useState("");
  const [assist, setAssist] = useState<{ data?: AssistResult; error?: string }>();
  const [savedAt, setSavedAt] = useState("");
  const submit = useSubmit();

  useEffect(() => {
    setClueDraft(clue);
    setTagDraft(tags);
  }, [clue, JSON.stringify(tags)]);

  // Re-read after an edit or when the user next opens this section.
  useEffect(() => {
    if (!expanded || local) return;
    setAssist(undefined);
    const controller = new AbortController();
    void api<AssistResult>(`/api/items/${id}/assist`, {
      signal: controller.signal,
    })
      .then((data) => !controller.signal.aborted && setAssist({ data }))
      .catch((e) => {
        if (!controller.signal.aborted)
          setAssist({ error: e.message || "Could not load suggestions" });
      });
    return () => controller.abort();
  }, [expanded, local, id, version]);

  function addTag(tag: string) {
    const value = tag.trim();
    if (value && !tagDraft.includes(value) && tagDraft.length < 60)
      setTagDraft([...tagDraft, value]);
  }

  async function persist() {
    const changes = { clue: clueDraft.trim(), tags: tagDraft };
    if (local) {
      await setLocalMetadata(id, changes);
    } else {
      await mutate({ kind: "items", id }, version, changes);
    }
    setSavedAt(new Date().toLocaleTimeString());
    refresh();
  }

  const dirty = clueDraft.trim() !== clue.trim() ||
    JSON.stringify(tagDraft) !== JSON.stringify(tags);
  const suggestions = assist?.data?.suggestions.filter(
    (s) => !tagDraft.includes(s.tag),
  );

  return (
    <section className="paper" aria-label="Organize">
      <button
        className="text-button"
        aria-expanded={expanded}
        onClick={() => setExpanded(!expanded)}
      >
        {expanded ? "Hide organization tools" : "Organize this item (hint, tags, related items)"}
      </button>
      {expanded && (
        <>
          <label>
            Personal hint
            <textarea
              rows={2}
              value={clueDraft}
              onChange={(e) => setClueDraft(e.target.value)}
              placeholder="A reminder for yourself"
            />
          </label>
          <label>
            Tags
            <span className="tag-row">
              {tagDraft.map((tag) => (
                <span className="badge" key={tag}>
                  {tag}
                  <button
                    className="text-button"
                    aria-label={"Remove tag " + tag}
                    onClick={() => setTagDraft(tagDraft.filter((t) => t !== tag))}
                  >
                    ×
                  </button>
                </span>
              ))}
              <input
                value={newTag}
                placeholder="Type a tag and press Enter"
                onChange={(e) => setNewTag(e.target.value)}
                onKeyDown={(e) => {
                  if (e.key === "Enter" && !e.nativeEvent.isComposing && e.nativeEvent.keyCode !== 229) {
                    e.preventDefault();
                    addTag(newTag);
                    setNewTag("");
                  }
                }}
              />
            </span>
          </label>
          {suggestions && suggestions.length > 0 && (
            <div className="tag-suggestions">
              <p className="dim">Suggested from existing tags, domains, and filenames. Save to apply.</p>
              {suggestions.map((s) => (
                <button
                  className="text-button"
                  key={s.tag}
                  title={s.reason}
                  onClick={() => addTag(s.tag)}
                >
                  + {s.tag}
                  <small> · {s.reason}</small>
                </button>
              ))}
            </div>
          )}
          {local && (
            <p className="dim">Saved in this browser. No data leaves your device.</p>
          )}
          <ErrorLine message={assist?.error || submit.error} />
          <div className="jx-actions">
            <button
              className="primary"
              disabled={!dirty || submit.busy}
              onClick={() => void submit.run(persist)}
            >
              {submit.busy ? "Saving…" : "Save changes"}
            </button>
            {savedAt && !dirty && <small role="status">Saved {savedAt}</small>}
          </div>
          {!local && assist?.data && (
            <div className="related-list">
              <p className="dim">Related in this library</p>
              {assist.data.related.length === 0 && (
                <p className="dim">No other items share a tag, domain, or suggested book title.</p>
              )}
              {assist.data.related.map((r) => (
                <p key={r.kind + r.id}>
                  <a href={"#" + hitRoute({ kind: r.kind, id: r.id })}>
                    {r.label} · {r.title}
                  </a>
                  <small className="dim"> · {r.reason}</small>
                </p>
              ))}
            </div>
          )}
        </>
      )}
    </section>
  );
}
