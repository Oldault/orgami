/* Connect a machine: create an agent token (shown once), copy the command
   that hands it to orgami on that machine, list and revoke the tokens the
   signed-in person made. */
import { h, ms, dayOf, hm } from "./dom.js";
import { api } from "./live.js";

/* The one place the CLI's command line is written. */
// The token is pasted at the prompt, never put on the command line, where it
// would land in the shell's history.
export const connectCommand = () => `orgami room connect --url ${location.origin}`;

export function createConnect(dialog, { demo }) {
  const list = h("ul", { class: "tokens" });
  const status = h("p", { class: "sheet-dlg__status", role: "status" });
  const made = h("div", { class: "made", hidden: true });
  const create = h("button", { type: "button", class: "btn btn--fold" }, "Create a token");
  const close = h("button", { type: "button", class: "btn btn--quiet sheet-dlg__close" }, "Close");

  dialog.replaceChildren(h("div", { class: "sheet-dlg" },
    h("header", { class: "sheet-dlg__head" },
      h("h2", { id: "connect-title" }, "Connect a machine"), close),
    h("p", { class: "sheet-dlg__lede" },
      "Each machine that runs Claude Code needs its own agent token. It is shown once; orgami keeps it in ",
      h("code", {}, "~/.orgami/<company>/room-token"), " on that machine and never in a config."),
    demo ? h("p", { class: "sheet-dlg__note" }, "This is the demo: there is no room behind it, so no token can be made here.") : null,
    h("div", { class: "sheet-dlg__row" }, create),
    made,
    h("h3", { class: "sheet-dlg__sub" }, "Your tokens"),
    list, status));
  dialog.setAttribute("aria-labelledby", "connect-title");
  if (demo) create.disabled = true;

  close.addEventListener("click", () => dialog.close());
  dialog.addEventListener("click", e => { if (e.target === dialog) dialog.close(); });
  dialog.addEventListener("close", () => { made.hidden = true; made.replaceChildren(); });

  function copyRow(label, value) {
    const btn = h("button", { type: "button", class: "copy" }, "Copy");
    btn.addEventListener("click", async () => {
      try {
        await navigator.clipboard.writeText(value);
        btn.textContent = "Copied"; btn.dataset.copied = "";
        setTimeout(() => { btn.textContent = "Copy"; delete btn.dataset.copied; }, 1600);
      } catch (_) {
        btn.textContent = "Select and copy";
      }
    });
    return h("div", { class: "bar" }, h("span", { class: "bar__label" }, label), h("code", { class: "bar__code", tabindex: "0" }, value), btn);
  }

  create.addEventListener("click", async () => {
    create.disabled = true; create.textContent = "Creating";
    status.textContent = "";
    try {
      const t = await api("POST", "/api/tokens", {});
      if (!t || !t.token) throw new Error("The room answered without a token.");
      made.replaceChildren(
        h("p", { class: "made__line" }, "Run this on the machine. The token is not shown again."),
        copyRow("command", connectCommand()),
        copyRow("token", t.token));
      made.hidden = false;
      await refresh();
    } catch (x) {
      status.textContent = x.message || "No token was made. Try again.";
    } finally {
      create.disabled = !!demo; create.textContent = "Create a token";
    }
  });

  async function refresh() {
    if (demo) { list.replaceChildren(h("li", { class: "tokens__empty" }, "No tokens in the demo.")); return; }
    try {
      const r = await api("GET", "/api/tokens");
      const items = Array.isArray(r) ? r : (r && Array.isArray(r.tokens) ? r.tokens : []);
      if (!items.length) { list.replaceChildren(h("li", { class: "tokens__empty" }, "None yet.")); return; }
      list.replaceChildren(...items.map(tok => {
        const created = ms(tok.created || tok.created_at);
        const used = ms(tok.last_used || tok.last_used_at || tok.used_at);
        const revoke = h("button", { type: "button", class: "btn btn--quiet" }, "Revoke");
        let armed = 0;
        revoke.addEventListener("click", async () => {
          if (!armed) {
            revoke.textContent = "Revoke for good"; revoke.classList.add("is-armed");
            armed = setTimeout(() => { armed = 0; revoke.textContent = "Revoke"; revoke.classList.remove("is-armed"); }, 4000);
            return;
          }
          clearTimeout(armed);
          revoke.disabled = true; revoke.textContent = "Revoking";
          try { await api("DELETE", "/api/tokens/" + encodeURIComponent(tok.id)); await refresh(); status.textContent = "Revoked. That machine can no longer post to the room."; }
          catch (x) { status.textContent = x.message; revoke.disabled = false; revoke.textContent = "Revoke"; armed = 0; }
        });
        return h("li", { class: "tokens__item" },
          h("span", { class: "tokens__id mono" }, tok.name || tok.label || tok.id),
          h("span", { class: "tokens__meta" },
            created ? "made " + dayOf(created) + " " + hm(created) : "",
            used ? ", last used " + dayOf(used) : created ? ", not used yet" : ""),
          revoke);
      }));
    } catch (x) {
      list.replaceChildren();
      status.textContent = x.message || "Could not read your tokens.";
    }
  }

  return {
    open() { dialog.showModal(); refresh(); create.focus(); },
  };
}
