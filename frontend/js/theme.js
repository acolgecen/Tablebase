// Runs in the head before styles are painted, including on the welcome screen.
(() => {
  const key = "tablebase.theme";
  const media = window.matchMedia("(prefers-color-scheme: dark)");
  const normalize = (value) => ["light", "dark"].includes(value) ? value : "system";
  let preference = normalize(window.tablebaseTheme);
  let nativeUpdates = Promise.resolve();
  try {
    preference = normalize(window.localStorage.getItem(key) ?? window.tablebaseTheme);
  } catch {
    // Theme selection still works when persistent storage is unavailable.
  }

  function render() {
    document.documentElement.dataset.theme = preference === "system"
      ? (media.matches ? "dark" : "light")
      : preference;
    for (const button of document.querySelectorAll("[data-theme-option]")) {
      button.setAttribute("aria-pressed", String(button.dataset.themeOption === preference));
    }
  }

  function apply(value) {
    preference = normalize(value);
    render();
    const invoke = window.tablebaseInvoke;
    if (invoke) {
      const theme = preference === "system" ? null : preference;
      // Keep the native title bar/dialog appearance in sync, and ensure rapid
      // selections finish in order. On macOS this setting is application-wide.
      nativeUpdates = nativeUpdates
        .then(() => invoke("set_theme", { theme }))
        .catch((error) => console.warn("Could not update native appearance", error));
    }
  }

  media.addEventListener("change", render);
  window.addEventListener("tablebase:appearance", (event) => {
    preference = normalize(event.detail);
    render();
  });
  window.addEventListener("storage", (event) => {
    if (event.key === key || event.key === null) apply(event.newValue);
  });
  document.addEventListener("DOMContentLoaded", () => {
    for (const button of document.querySelectorAll("[data-theme-option]")) {
      button.addEventListener("click", () => {
        const value = normalize(button.dataset.themeOption);
        try {
          window.localStorage.setItem(key, value);
        } catch {
          // Retain the selection for this window even if it cannot be saved.
        }
        apply(value);
      });
    }
    render();
  });
  apply(preference);
})();
