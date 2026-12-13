export interface Identity { libraryId: string; serverInstanceId: string; profile: string; provider: string }
export const LOCAL: Identity = {libraryId:"web-local", serverInstanceId:"web-local", profile:"local", provider:"indexeddb"};
export const scopeKey = (s: Identity) => JSON.stringify([s.profile,s.libraryId,s.serverInstanceId]);
export const sameScope = (a: Identity, b: Identity) => scopeKey(a) === scopeKey(b);
export const isLocal = (s?: Identity) => !!s && sameScope(s,LOCAL);
// Each page starts in the independent library until the service confirms this session.
let active = LOCAL;
export const activeScope = () => active;
export function confirmScope(next: Identity) {
  if (!next?.libraryId || !next.serverInstanceId || !next.profile || sameScope(active,next)) return;
  active = next;
  if (isLocal(next)) sessionStorage.removeItem("jx-current-library");
  else sessionStorage.setItem("jx-current-library", JSON.stringify(next));
  window.dispatchEvent(new Event("jx-scope"));
  window.dispatchEvent(new Event("jx-local-change"));
}

export function watchScope(update: () => void) {
  window.addEventListener("jx-scope", update);
  return () => window.removeEventListener("jx-scope", update);
}
export const scopeSnapshot = () => scopeKey(activeScope());
export function workspaceSession() {
  const prefix = "jx-workspace/" + scopeSnapshot() + "/";
  return {
    getItem: (key: string) => sessionStorage.getItem(prefix + key),
    setItem: (key: string, value: string) => sessionStorage.setItem(prefix + key, value),
    removeItem: (key: string) => sessionStorage.removeItem(prefix + key),
  };
}
