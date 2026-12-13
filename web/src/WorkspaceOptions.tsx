import { useResource } from "./data";
import type { Identity } from "./operations";
import "./workspace.css";

export type WorkspaceOptions = { density: "standard" | "compact"; start: string };
export const standardOptions: WorkspaceOptions = { density: "standard", start: "inbox" };
export function workspaceKey(i: Identity) {
  return "jx-workspace/" + i.libraryId + "/" + i.serverInstanceId;
}
export function savedOptions(key: string): WorkspaceOptions {
  try {
    const prior = JSON.parse(localStorage.getItem(key) || "{}");
    return {
      density: prior?.density === "compact" ? "compact" : "standard",
      start: typeof prior?.start === "string" ? prior.start : "inbox",
    };
  } catch { return standardOptions; }
}
export function WorkspaceSettings({ options, change, revision }: {
  options: WorkspaceOptions; change: (value: WorkspaceOptions) => void; revision: number;
}) {
  const topics = useResource<{id: string; name: string}[]>("/api/topics", revision);
  return <details className="work-settings">
    <summary>List and startup</summary>
    <div className="fields">
      <label>List density
        <select aria-label="List density" value={options.density} onChange={e => change({ ...options, density: e.target.value === "compact" ? "compact" : "standard" })}>
          <option value="standard">Standard</option><option value="compact">Compact</option>
        </select>
      </label>
      <label>When opening the library
        <select aria-label="When opening the library" value={options.start} onChange={e => change({ ...options, start: e.target.value })}>
          <option value="inbox">Timeline</option><option value="last">Resume where I left off</option>
          {topics.data?.map(t => <option key={t.id} value={"topics/" + t.id}>Topic · {t.name}</option>)}
        </select>
      </label>
      <button type="button" onClick={() => change(standardOptions)}>Reset list and startup settings</button>
    </div>
  </details>;
}
