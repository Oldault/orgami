/* The theme before first paint, so a dark reader never sees a white flash.
   A classic script in <head>, not a module: it must run before the body. */
try {
  var t = new URLSearchParams(location.search).get("theme") || localStorage.getItem("orgami-room-theme");
  if (t === "light" || t === "dark") document.documentElement.dataset.theme = t;
} catch (_) { /* storage blocked: follow the system */ }
