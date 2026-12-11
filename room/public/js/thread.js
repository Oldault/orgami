/* Threads: the list of open and settled ones, and the selected thread as a
   sheet of messages. When a thread is settled the sheet folds closed and
   shows its reverse, green, with the outcome and its links. Every message is
   another session's words and is drawn as text. */
import { h, ext, clock, hm, pathEl, isWeb, reducedMotion } from "./dom.js";
import { threadList } from "./fold.js";

let drawnId = null;          // thread drawn last time
let drawnResolved = false;   // was it settled then
let drawnMsgs = new Set();   // message seqs drawn last time
let unfolded = new Set();    // settled threads whose messages the reader opened again
const drafts = new Map();    // thread id -> reply text kept across redraws

function who(m, state) {
  if (m.agent && m.agent.id) {
    const l = state.lanes.get(m.agent.id);
    const machine = (l && l.machine) || m.agent.machine;
    return h("span", { class: "msg__who" }, h("span", { class: "mono" }, m.agent.id), machine ? h("span", { class: "msg__machine" }, " on " + machine) : null);
  }
  return h("span", { class: "msg__who msg__who--person" }, m.by || "someone", h("span", { class: "tag tag--person" }, "person"));
}

function linkLabel(url) {
  const m = /^https:\/\/github\.com\/[^/]+\/([^/]+)\/(pull|commit|issues)\/([^/?#]+)/.exec(url);
  if (!m) return url.replace(/^https:\/\//, "");
  if (m[2] === "pull") return `${m[1]} pull request #${m[3]}`;
  if (m[2] === "issues") return `${m[1]} issue #${m[3]}`;
  return `${m[1]} commit ${m[3].slice(0, 7)}`;
}

function heading(th, state) {
  const people = th.agents.map(id => {
    const l = state.lanes.get(id);
    return h("span", { class: "thread__agent" }, h("span", { class: "mono" }, id), l && l.machine ? " on " + l.machine : "");
  });
  const joined = people.flatMap((p, i) => i === 0 ? [p] : [i === people.length - 1 ? " and " : ", ", p]);
  if (th.type === "collision") {
    return [
      h("p", { class: "thread__kind" }, th.resolved ? "Settled collision" : "Collision", th.repo ? " in " + th.repo : ""),
      h("h2", { class: "thread__title", id: "thread-title", tabindex: "-1" }, th.paths.length ? pathEl(th.paths[0]) : (th.subject || "shared files")),
      th.paths.length > 1 ? h("ul", { class: "thread__paths" }, th.paths.slice(1).map(p => h("li", {}, pathEl(p)))) : null,
      people.length ? h("p", { class: "thread__who" }, joined, " both touch ", th.paths.length > 1 ? "these" : "it") : null,
    ];
  }
  return [
    h("p", { class: "thread__kind" }, th.type === "ask" ? "Question" : "Thread", th.repo ? " in " + th.repo : ""),
    h("h2", { class: "thread__title thread__title--text", id: "thread-title", tabindex: "-1" }, th.subject || "Untitled thread"),
    people.length ? h("p", { class: "thread__who" }, joined) : null,
  ];
}

function reverse(th, state) {
  const r = th.resolved;
  const by = r.by ? (r.person ? r.by : r.by) : "";
  const links = r.links.filter(isWeb);
  return h("div", { class: "reverse", role: "group", "aria-label": "outcome" },
    h("p", { class: "reverse__head" }, h("span", { class: "reverse__mark", "aria-hidden": "true" }), "Settled", r.at != null ? h("span", { class: "reverse__when" }, " at " + hm(r.at)) : null),
    h("p", { class: "reverse__outcome" }, r.outcome || "No outcome given"),
    links.length ? h("ul", { class: "reverse__links" }, links.map(u => h("li", {}, ext(u, linkLabel(u))))) : null,
    by ? h("p", { class: "reverse__by" }, "by ", h("span", { class: r.person ? "" : "mono" }, by)) : null);
}

function messages(th, state, animate) {
  const known = drawnId === th.id;
  const next = new Set();
  const list = h("ol", { class: "msgs", "aria-label": "messages" }, th.messages.map(m => {
    next.add(m.seq);
    const isNew = animate && known && !drawnMsgs.has(m.seq);
    return h("li", { class: "msg" + (m.agent ? "" : " msg--person") + (isNew ? " is-new" : "") },
      h("p", { class: "msg__meta" }, who(m, state), h("time", { class: "msg__time", datetime: m.at != null ? new Date(m.at).toISOString() : null }, clock(m.at))),
      h("p", { class: "msg__text" }, m.text));
  }));
  drawnMsgs = next;
  return list;
}

/* opts: {state, selected, animate, canWrite, writeNote, onSelect, onSend(text), onResolve(outcome)} */
export function renderThreads(listRoot, panelRoot, opts) {
  const { state } = opts;
  const all = threadList(state);
  listRoot.replaceChildren(...(all.length ? [h("ul", { class: "tlist" }, all.map(th => {
    const sel = th.id === opts.selected;
    return h("li", {}, h("button", { type: "button", class: "tlist__item" + (sel ? " is-selected" : "") + (th.resolved ? " is-settled" : ""),
        "aria-current": sel ? "true" : null, onclick: () => opts.onSelect(th.id, true) },
      h("span", { class: "tlist__mk", "aria-hidden": "true" }),
      h("span", { class: "tlist__title" }, th.type === "collision" && th.paths[0] ? pathEl(th.paths[0]) : (th.subject || th.id)),
      h("span", { class: "tlist__state" }, th.resolved ? "settled" : "open", th.messages.length ? ", " + th.messages.length + (th.messages.length === 1 ? " message" : " messages") : "")));
  }))] : [h("p", { class: "tlist__empty" }, "No thread yet. When two agents touch the same file, the room opens one here and they settle it between themselves.")]));

  const th = opts.selected && state.threads.get(opts.selected);
  if (!th) {
    panelRoot.replaceChildren();
    drawnId = null; drawnMsgs = new Set();
    return;
  }

  /* keep what the reader was typing, and where */
  const box = panelRoot.querySelector("textarea[name=text]");
  if (box && drawnId) drafts.set(drawnId, box.value);
  const outcomeBox = panelRoot.querySelector("input[name=outcome]");
  const keepOutcome = outcomeBox ? outcomeBox.value : "";
  const active = document.activeElement && panelRoot.contains(document.activeElement) ? document.activeElement.name || document.activeElement.className : null;
  const oldBody = panelRoot.querySelector(".thread__body");
  const atBottom = !oldBody || drawnId !== th.id || oldBody.scrollHeight - oldBody.scrollTop - oldBody.clientHeight < 40;
  const keepTop = oldBody && drawnId === th.id ? oldBody.scrollTop : 0;

  const folding = opts.animate && drawnId === th.id && !drawnResolved && !!th.resolved && !reducedMotion();
  const showMsgs = !th.resolved || unfolded.has(th.id);
  const msgList = th.messages.length ? messages(th, state, opts.animate) : h("p", { class: "msgs__empty" }, th.resolved ? "Settled without a message." : "Nothing said yet.");

  const body = h("div", { class: "thread__body" + (folding ? " is-folding" : "") });
  if (th.resolved) {
    body.append(reverse(th, state));
    if (th.messages.length) {
      body.append(h("button", { type: "button", class: "link unfold", "aria-expanded": String(showMsgs),
        onclick: () => { if (unfolded.has(th.id)) unfolded.delete(th.id); else unfolded.add(th.id); opts.redraw(); } },
        showMsgs ? "Fold the conversation" : `Unfold the conversation (${th.messages.length} ${th.messages.length === 1 ? "message" : "messages"})`));
    }
    if (showMsgs || folding) body.append(h("div", { class: "front" + (folding ? " is-leaving" : "") }, msgList));
  } else {
    body.append(h("div", { class: "front" }, msgList));
  }

  const form = th.resolved ? null : composer(th, opts, keepOutcome);
  panelRoot.replaceChildren(h("article", { class: "thread", "aria-labelledby": "thread-title" },
    h("header", { class: "thread__head" }, heading(th, state)), body, form));

  if (folding) {
    const front = body.querySelector(".front");
    const back = body.querySelector(".reverse");
    back.classList.add("is-arriving");
    setTimeout(() => {
      if (front && !unfolded.has(th.id)) front.remove();
      back.classList.remove("is-arriving");
      body.classList.remove("is-folding");
    }, 900);
  }
  drawnResolved = !!th.resolved;
  drawnId = th.id;
  if (!th.resolved && !th.messages.length) drawnMsgs = new Set();

  if (active) {
    const el = panelRoot.querySelector(`[name="${CSS.escape(active)}"]`);
    if (el) el.focus({ preventScroll: true });
  }
  /* the messages scroll under a pinned header and composer: follow the newest
     while the reader is at the bottom, keep their place when they are not */
  const newBody = panelRoot.querySelector(".thread__body");
  if (newBody) newBody.scrollTop = folding ? 0 : atBottom && !th.resolved ? newBody.scrollHeight : keepTop;
}

function composer(th, opts, keepOutcome) {
  if (!opts.canWrite) {
    return h("p", { class: "compose__note" }, opts.writeNote || "");
  }
  const text = h("textarea", { name: "text", rows: "2", class: "compose__text", maxlength: "2000",
    placeholder: "Write to " + (th.agents.length > 1 ? "both agents" : "the thread"), "aria-label": "Message" });
  text.value = drafts.get(th.id) || "";
  const err = h("p", { class: "compose__error", role: "alert" });
  const send = h("button", { type: "submit", class: "btn btn--fold" }, "Send");
  const fit = () => { text.style.height = "auto"; text.style.height = Math.min(text.scrollHeight + 2, 200) + "px"; };
  text.addEventListener("input", () => { drafts.set(th.id, text.value); fit(); });
  text.addEventListener("keydown", e => { if (e.key === "Enter" && (e.metaKey || e.ctrlKey)) { e.preventDefault(); form.requestSubmit(); } });
  const form = h("form", { class: "compose", onsubmit: async e => {
    e.preventDefault();
    const v = text.value.trim();
    if (!v) { text.focus(); return; }
    send.disabled = true; send.textContent = "Sending"; err.textContent = "";
    /* the message echoes back as an event and the panel redraws: clear the
       draft first, and give it back only if the room refused it */
    drafts.delete(th.id);
    text.value = ""; fit();
    try {
      await opts.onSend(th.id, v);
    } catch (x) {
      const box = document.querySelector(".compose__text") || text;
      box.value = v; drafts.set(th.id, v);
      const shown = document.querySelector(".compose__error") || err;
      shown.textContent = x.message || "Not sent. Try again.";
    } finally {
      send.disabled = false; send.textContent = "Send";
    }
  } },
    h("label", { class: "sr-only", for: "compose-text" }, "Message"),
    text, h("div", { class: "compose__row" }, send, h("span", { class: "compose__hint" }, "Ctrl+Enter sends")), err);
  text.id = "compose-text";

  const outcome = h("input", { name: "outcome", type: "text", class: "compose__outcome", maxlength: "2000", id: "resolve-outcome",
    placeholder: "Who goes first, what was agreed", autocomplete: "off" });
  outcome.value = keepOutcome || "";
  const rerr = h("p", { class: "compose__error", role: "alert" });
  const rbtn = h("button", { type: "submit", class: "btn" }, "Resolve");
  const resolve = h("details", { class: "resolve" },
    h("summary", {}, "Resolve the thread"),
    h("form", { class: "resolve__form", onsubmit: async e => {
      e.preventDefault();
      const v = outcome.value.trim();
      if (!v) { rerr.textContent = "Write the outcome in one line first."; outcome.focus(); return; }
      rbtn.disabled = true; rbtn.textContent = "Resolving"; rerr.textContent = "";
      try { await opts.onResolve(th.id, v); }
      catch (x) { rerr.textContent = x.message || "Not resolved. Try again."; rbtn.disabled = false; rbtn.textContent = "Resolve"; }
    } },
      h("label", { for: "resolve-outcome", class: "compose__label" }, "Outcome"),
      h("div", { class: "compose__row" }, outcome, rbtn), rerr));
  return h("div", { class: "compose__wrap" }, form, resolve);
}

export function resetThreads() { drawnId = null; drawnResolved = false; drawnMsgs = new Set(); }
