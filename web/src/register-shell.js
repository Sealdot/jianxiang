// Local records can be reopened after the service goes offline or the browser restarts.
if (import.meta.env.PROD && "serviceWorker" in navigator) {
  window.addEventListener("load", () => {
    navigator.serviceWorker.register("/offline-shell.js").catch(() => {
      // A browser may disable the offline shell. Capture still checks its own storage.
    });
  }, { once: true });
}
