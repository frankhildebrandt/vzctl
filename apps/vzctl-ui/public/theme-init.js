// Applies the persisted theme before first paint. External file (not inline)
// so the strict CSP needs no script hashes or unsafe-inline.
try {
  var raw = localStorage.getItem("vzctl.ui.settings.v1");
  var theme = "light";
  var allowed = {
    light: 1,
    dark: 1,
    crt: 1,
    "hot-pink": 1,
    "business-gray": 1,
  };
  if (raw) {
    var parsed = JSON.parse(raw);
    if (parsed && allowed[parsed.theme]) {
      theme = parsed.theme;
    }
  }
  document.documentElement.dataset.theme = theme;
  document.documentElement.style.colorScheme =
    theme === "light" || theme === "business-gray" ? "light" : "dark";
} catch {
  // Storage unavailable (private mode): keep the default theme.
}
