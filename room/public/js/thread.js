/* The thread pane, on the right (a full-screen sheet on a phone). It shows
   one of two things:
   - a thread of the room (a collision or a question): its messages, a reply
     box, and "Resolve" while it is open; settled, it ends on the green card
     with the outcome and its links;
   - the replies to one row of the feed: for an agent's row, a box that asks
     that agent about it (the answer comes back as a question thread, which
     the pane then shows); for a person's row, replies in the room's channel.
   Every message is another session's words and is drawn as text. */
import { h, ext, hm, pathEl, isWeb, reducedMotion } from "./dom.js";
import { ROOM } from "./fold.js";
import { nameEl, monogram, authorOf, authorFromId, short, linkLabel } from "./feed.js";

const drafts = new Map();   // pane key -> reply text kept across redraws

const timeEl = t => h("time", { class: "when", datetime: Number.isFinite(t) ? new Date(t).toISOString() : null }, Number.isFinite(t) ? hm(t) : "");

function msgEl(author, at, text, extra) {
  return h("li", { class: "pmsg" + (author && author.kind === "person" ? " is-person" : "") },
    monogram(author),
    h("div", { class: "pmsg__main" },
      h("p", { class: "pmsg__head" }, nameEl(author, { machine: true }), extra || null, timeEl(at)),
      h("p", { class: "pmsg__text" }, text)));
}

function reverse(th) {
  const r = th.resolved;
  const links = r.links.filter(isWeb);
  return h("div", { class: "reverse", role: "group", "aria-label": "Outcome" },
    h("p", { class: "reverse__head" }, h("span", { class: "reverse__mark", "aria-hidden": "true" }), "Settled", r.at != null ? h("span", { class: "reverse__when" }, " at " + hm(r.at)) : null),
    h("p", { class: "reverse__outcome" }, r.outcome || "No outcome given"),
    links.length ? h("ul", { class: "reverse__links" }, links.map(u => h("li", {}, ext(u, linkLabel(u))))) : null,
    r.by ? h("p", { class: "reverse__by" }, "by ", h("span", { class: r.person ? "" : "mono" }, r.person ? r.by : short(r.by))) : null);
}

function joinNames(ids, state) {
  const els = ids.map(id => nameEl(authorFromId(id, state), { tag: false }));
  return els.flatMap((p, i) => i === 0 ? [p] : [i === els.length - 1 ? " and " : ", ", p]);
}

function quote(item) {
  return h("figure", { class: "about" },
    h("figcaption", { class: "about__who" }, item.intent ? "Working on, said by " : "Said by ", nameEl(item.author, { tag: false }), " at " + hm(item.at)),
    h("blockquote", { class: "about__text" }, item.text));
}

/* What the pane shows for a selection: {key, kind, head, body, write} */
function describe(sel, ctx) {
  const { state, model } = ctx;
  if (sel.kind === "thread") {
    const th = state.threads.get(sel.id);
    if (!th) return { key: "t:" + sel.id, head: [h("p", { class: "pane__kind" }, "Thread"), h("h2", { class: "pane__title", id: "pane-title", tabindex: "-1" }, "Not in the loaded history")], body: [], write: null };
    const parent = th.reply_to != null ? model.bySeq.get(th.reply_to) : null;
    const head = th.type === "collision" ? [
      h("p", { class: "pane__kind" }, th.resolved ? "Settled collision" : "Collision", th.repo ? " in " + th.repo : ""),
      h("h2", { class: "pane__title pane__title--path", id: "pane-title", tabindex: "-1" }, th.paths.length ? pathEl(th.paths[0]) : (th.subject || "shared files")),
      th.paths.length > 1 ? h("ul", { class: "pane__paths" }, th.paths.slice(1).map(p => h("li", {}, pathEl(p)))) : null,
      th.agents.length ? h("p", { class: "pane__who" }, joinNames(th.agents, state), " both touch ", th.paths.length > 1 ? "these" : "it") : null,
    ] : [
      h("p", { class: "pane__kind" }, th.resolved ? "Settled question" : th.type === "ask" ? "Question" : "Thread", th.repo ? " in " + th.repo : ""),
      h("h2", { class: "pane__title", id: "pane-title", tabindex: "-1" }, th.subject || "Untitled thread"),
      th.by ? h("p", { class: "pane__who" }, nameEl(authorFromId(th.by, state), { tag: false }), " asked ",
          th.to ? nameEl(authorFromId(th.to, state), { tag: false }) : joinNames(th.agents.filter(a => a !== th.by), state))
        : th.agents.length ? h("p", { class: "pane__who" }, joinNames(th.agents, state)) : null,
    ];
    const opening = th.type === "ask" && th.subject
      ? msgEl(authorFromId(th.by, state), th.opened, th.subject, h("span", { class: "tag" }, "question")) : null;
    const msgs = th.messages.map(m => msgEl(authorOf(m.agent, m.by), m.at, m.text));
    const body = [
      parent ? quote(parent) : null,
      opening || msgs.length ? h("ol", { class: "pmsgs", "aria-label": "Messages" }, opening, msgs)
        : h("p", { class: "pane__empty" }, th.resolved ? "Settled without a message." : "Nothing said yet. The agents answer here."),
      th.resolved ? reverse(th) : null,
    ];
    const write = th.resolved ? { note: "This thread is settled. Write in the room to say more." } : {
      placeholder: "Reply…", label: "Reply in this thread",
      send: text => ctx.onSend(th.id, text, null),
      resolve: th.type === "collision" || th.type === "ask" ? outcome => ctx.onResolve(th.id, outcome) : null,
    };
    return { key: "t:" + th.id + (th.resolved ? ":r" : ""), resolved: !!th.resolved, head, body, write };
  }

  /* replies to a row of the feed */
  const p = model.bySeq.get(sel.seq);
  if (!p) return { key: "r:" + sel.seq, head: [h("p", { class: "pane__kind" }, "Thread"), h("h2", { class: "pane__title", id: "pane-title", tabindex: "-1" }, "Not in the loaded history")], body: [], write: null };
  const r = model.replies.get(p.seq) || { msgs: [], asks: [] };
  const agent = p.author.kind === "agent";
  const asks = r.asks.map(q => {
    const th = state.threads.get(q.thread);
    const n = th ? th.messages.length : 0;
    return h("li", {}, h("button", { type: "button", class: "replies" + (th && !th.resolved ? " is-open" : ""), onclick: () => ctx.onOpenThread(q.thread) },
      monogram(q.author, "mono-gram--xs"),
      h("span", { class: "replies__what" }, q.author.login + " asked: " + q.text),
      h("span", { class: "replies__count" }, n === 1 ? "1 reply" : n + " replies"),
      th && th.resolved ? h("span", { class: "replies__settled" }, "settled") : null));
  });
  const head = agent ? [
    h("p", { class: "pane__kind" }, "Ask an agent"),
    h("h2", { class: "pane__title", id: "pane-title", tabindex: "-1" }, "Ask ", h("span", { class: "mono" }, short(p.author.id)), " about:"),
    h("p", { class: "pane__about" }, p.text),
  ] : [
    h("p", { class: "pane__kind" }, "Thread in the room"),
    h("h2", { class: "pane__title", id: "pane-title", tabindex: "-1" }, "Replies to ", p.author.login),
  ];
  const body = [
    h("ol", { class: "pmsgs", "aria-label": "Messages" },
      msgEl(p.author, p.at, p.text, p.intent ? h("span", { class: "tag tag--intent" }, "working on") : null),
      r.msgs.map(m => msgEl(m.author, m.at, m.text))),
    asks.length ? h("div", { class: "pane__asks" }, h("h3", { class: "pane__sub" }, "Questions about this"), h("ul", { class: "pane__asklist" }, asks)) : null,
  ];
  const write = agent ? {
    placeholder: "Ask " + short(p.author.id) + "…", label: "Question to " + p.author.id,
    note: "It gets this in its watch and answers here.",
    send: async text => { const res = await ctx.onAsk(p.author.id, text, p.seq); if (res && res.thread) ctx.onOpenThread(res.thread); },
  } : {
    placeholder: "Reply…", label: "Reply in the room",
    send: text => ctx.onSend(ROOM, text, p.seq),
  };
  return { key: "r:" + p.seq, head, body, write };
}

function composer(key, w) {
  const text = h("textarea", { name: "text", rows: "2", class: "compose__text", maxlength: "2000", placeholder: w.placeholder, "aria-label": w.label, id: "pane-text" });
  text.value = drafts.get(key) || "";
  const err = h("p", { class: "compose__error", role: "alert" });
  const send = h("button", { type: "submit", class: "btn btn--fold" }, "Send");
  const fit = () => { text.style.height = "auto"; text.style.height = Math.min(text.scrollHeight + 2, 200) + "px"; };
  text.addEventListener("input", () => { drafts.set(key, text.value); err.textContent = ""; fit(); });
  text.addEventListener("keydown", e => { if (e.key === "Enter" && !e.shiftKey && !e.isComposing) { e.preventDefault(); form.requestSubmit(); } });
  let busy = false;
  const form = h("form", { class: "compose", onsubmit: async e => {
    e.preventDefault();
    const v = text.value.trim();
    if (!v || busy) { text.focus(); return; }
    busy = true; send.disabled = true; text.readOnly = true; send.textContent = "Sending"; err.textContent = "";
    try {
      await w.send(v);
      drafts.delete(key);
      text.value = ""; fit();
    } catch (x) {
      err.textContent = x.message || "Not sent. Try again.";
    } finally {
      busy = false; send.disabled = false; text.readOnly = false; send.textContent = "Send";
    }
  } },
    text, h("div", { class: "compose__row" }, send, h("span", { class: "compose__hint" }, w.note || "Enter sends, Shift+Enter for a new line")), err);

  if (!w.resolve) return h("div", { class: "compose__wrap" }, form);
  const outcome = h("input", { name: "outcome", type: "text", class: "compose__outcome", maxlength: "2000", id: "resolve-outcome",
    placeholder: "Who goes first, what was agreed", autocomplete: "off" });
  const rerr = h("p", { class: "compose__error", role: "alert" });
  const rbtn = h("button", { type: "submit", class: "btn" }, "Resolve");
  const resolve = h("details", { class: "resolve" },
    h("summary", {}, "Resolve the thread"),
    h("form", { class: "resolve__form", onsubmit: async e => {
      e.preventDefault();
      const v = outcome.value.trim();
      if (!v) { rerr.textContent = "Write the outcome in one line first."; outcome.focus(); return; }
      rbtn.disabled = true; rbtn.textContent = "Resolving"; rerr.textContent = "";
      try { await w.resolve(v); }
      catch (x) { rerr.textContent = x.message || "Not resolved. Try again."; rbtn.disabled = false; rbtn.textContent = "Resolve"; }
    } },
      h("label", { for: "resolve-outcome", class: "compose__label" }, "Outcome, in one line"),
      h("div", { class: "compose__row" }, outcome, rbtn), rerr));
  return h("div", { class: "compose__wrap" }, form, resolve);
}

/* opts: {onClose, onSend(thread, text, reply_to), onAsk(to, text, reply_to), onResolve(thread, outcome), onOpenThread(id)} */
export function createPane(root, opts) {
  const close = h("button", { type: "button", class: "btn btn--quiet pane__close", onclick: () => opts.onClose() },
    h("span", { class: "pane__back" }, "Back"), h("span", { class: "pane__x" }, "Close"));
  const head = h("header", { class: "pane__head" });
  const body = h("div", { class: "pane__body" });
  const foot = h("div", { class: "pane__foot" });
  root.replaceChildren(h("div", { class: "pane__bar" }, close), head, body, foot);
  let drawnKey = null, footKey = null, wasResolved = false;

  return {
    /* ctx: {state, model, sel, canWrite, writeNote, ...opts} */
    render(ctx) {
      if (!ctx.sel) { root.hidden = true; drawnKey = footKey = null; return; }
      root.hidden = false;
      const d = describe(ctx.sel, { ...opts, ...ctx });
      const same = drawnKey && drawnKey.split(":r")[0] === d.key.split(":r")[0];
      const atBottom = !same || body.scrollHeight - body.scrollTop - body.clientHeight < 40;
      const keepTop = body.scrollTop;
      const hadFocus = document.activeElement && head.contains(document.activeElement);
      head.replaceChildren(...d.head.filter(Boolean));
      body.replaceChildren(...d.body.filter(Boolean));
      if (same && d.resolved && !wasResolved && !reducedMotion()) {
        const rev = body.querySelector(".reverse");
        if (rev) rev.classList.add("is-arriving");
      }
      wasResolved = !!d.resolved;
      const fk = d.key + "|" + (ctx.canWrite ? 1 : 0);
      if (fk !== footKey) {
        const active = document.activeElement && foot.contains(document.activeElement) ? document.activeElement.name : null;
        footKey = fk;
        foot.replaceChildren(!d.write ? h("span")
          : !ctx.canWrite ? h("p", { class: "compose__note" }, ctx.writeNote || "")
          : d.write.note && !d.write.send ? h("p", { class: "compose__note" }, d.write.note)
          : composer(d.key, d.write));
        if (active) { const el = foot.querySelector(`[name="${active}"]`); if (el) el.focus({ preventScroll: true }); }
      }
      body.scrollTop = atBottom ? body.scrollHeight : keepTop;
      if (hadFocus) { const t = head.querySelector("#pane-title"); if (t) t.focus({ preventScroll: true }); }
      drawnKey = d.key;
    },
    focusTitle() { const t = head.querySelector("#pane-title"); if (t) t.focus({ preventScroll: true }); },
    focusText() { const t = foot.querySelector("textarea"); if (t) t.focus(); },
  };
}
