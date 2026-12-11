/* Replay: a scrubber over the event log, drawn as a strip of contribution
   cells (how busy the room was), with a mark where each thread opened and
   settled. Scrubbing re-folds the floor to that point; play runs the log
   forward at 1x, 4x or 16x on the events' own clock, with long silences cut
   short so a quiet hour does not take an hour. */
import { h, clock, ms, dayOf } from "./dom.js";

const MAX_WAIT = 2500;   // longest silence played, in room time at 1x

export function createReplay(root, { onSeek, onLive, onPlayState, liveText = "Back to live", endText = "live", quietPlay = false }) {
  let events = [];
  let index = 0;          // events applied
  let atLive = true;      // following the end
  let playing = false;
  let speed = 1;
  let t = null;           // replay clock (room time, ms)
  let raf = 0, lastFrame = 0;
  let canLive = true;

  const play = h("button", { type: "button", class: "rp__play", "aria-label": "Play" }, h("span", { class: "rp__icon", "aria-hidden": "true" }));
  const speeds = h("div", { class: "rp__speeds", role: "radiogroup", "aria-label": "Speed" },
    [1, 4, 16].map(x => h("button", { type: "button", role: "radio", class: "rp__speed", "aria-checked": String(x === 1), dataset: { speed: x }, tabindex: x === 1 ? "0" : "-1" }, x + "x")));
  const cells = h("div", { class: "rp__cells", "aria-hidden": "true" });
  const marks = h("div", { class: "rp__marks", "aria-hidden": "true" });
  const head = h("div", { class: "rp__head", "aria-hidden": "true" });
  const range = h("input", { type: "range", class: "rp__range", min: "0", max: "0", value: "0", step: "1", "aria-label": "Point in the room's history" });
  const track = h("div", { class: "rp__track" }, marks, cells, head, range);
  const time = h("p", { class: "rp__time" }, h("span", { class: "rp__clock" }), h("span", { class: "rp__count" }));
  const live = h("button", { type: "button", class: "rp__live" }, liveText);
  root.replaceChildren(h("div", { class: "rp" }, play, speeds, track, time, live));

  play.addEventListener("click", () => playing ? pause() : start());
  speeds.addEventListener("click", e => { const b = e.target.closest("[data-speed]"); if (b) setSpeed(Number(b.dataset.speed)); });
  speeds.addEventListener("keydown", e => {
    const opts = [1, 4, 16];
    let i = opts.indexOf(speed);
    if (e.key === "ArrowRight" || e.key === "ArrowDown") i = Math.min(2, i + 1);
    else if (e.key === "ArrowLeft" || e.key === "ArrowUp") i = Math.max(0, i - 1);
    else return;
    e.preventDefault();
    setSpeed(opts[i]);
    speeds.querySelector(`[data-speed="${opts[i]}"]`).focus();
  });
  let seekFrame = 0;
  range.addEventListener("input", () => {
    pause();
    const v = Number(range.value);
    cancelAnimationFrame(seekFrame);
    seekFrame = requestAnimationFrame(() => seek(v, false));
  });
  live.addEventListener("click", () => { pause(); toLive(); });

  function setSpeed(x) {
    speed = x;
    for (const b of speeds.children) {
      const on = Number(b.dataset.speed) === x;
      b.setAttribute("aria-checked", String(on));
      b.tabIndex = on ? 0 : -1;
    }
  }
  const atOf = i => i > 0 ? ms(events[i - 1].at) : (events.length ? ms(events[0].at) : null);

  function seek(i, animate) {
    if (i >= events.length && canLive && !playing) return toLive();
    index = Math.max(0, Math.min(events.length, i));
    atLive = false;
    t = atOf(index);
    onSeek(index, animate, t);
    draw();
  }
  function toLive() {
    index = events.length; atLive = true; t = null;
    onLive();
    draw();
  }
  function start() {
    if (!events.length) return;
    if (atLive || index >= events.length) { index = 0; t = atOf(0) - 600; onSeek(0, false, t); }
    atLive = false;
    if (t == null || index === 0) t = atOf(index) - (index === 0 ? 1200 : 0);
    playing = true;
    lastFrame = performance.now();
    onPlayState && onPlayState(true);
    draw();
    raf = requestAnimationFrame(tick);
  }
  function pause() {
    if (!playing) return;
    playing = false;
    cancelAnimationFrame(raf);
    onPlayState && onPlayState(false);
    draw();
  }
  function tick(now) {
    if (!playing) return;
    const dt = Math.min(250, now - lastFrame);
    lastFrame = now;
    if (index >= events.length) {
      playing = false;
      onPlayState && onPlayState(false);
      if (canLive) toLive(); else draw();
      return;
    }
    const next = ms(events[index].at);
    if (next - t > MAX_WAIT) t = next - MAX_WAIT;
    t += dt * speed;
    let moved = false;
    while (index < events.length && ms(events[index].at) <= t) { index++; moved = true; }
    if (moved) onSeek(index, true, t);
    else onSeek(index, null, t);   // the clock moved, nothing new: ages only
    draw();
    raf = requestAnimationFrame(tick);
  }

  /* --- drawing ---------------------------------------------------------- */
  let binsOf = [];
  function layoutCells() {
    const w = track.clientWidth || 600;
    const n = Math.max(12, Math.floor((w + 3) / 11));
    const t0 = events.length ? ms(events[0].at) : 0, t1 = events.length ? ms(events[events.length - 1].at) : 1;
    const span = Math.max(1, t1 - t0);
    const counts = new Array(n).fill(0);
    binsOf = events.map(e => Math.min(n - 1, Math.floor(((ms(e.at) - t0) / span) * n)));
    for (const b of binsOf) counts[b]++;
    const max = Math.max(1, ...counts);
    cells.replaceChildren(...counts.map(c => h("span", { class: "rp__cell", dataset: { l: c === 0 ? 0 : Math.min(4, Math.ceil((c / max) * 4)) } })));
    const xOf = e => events.length > 1 ? ((ms(e.at) - t0) / span) * 100 : 0;
    marks.replaceChildren(...events.filter(e => e.kind === "thread.open" || e.kind === "thread.resolve").map(e =>
      h("span", { class: "rp__mark rp__mark--" + (e.kind === "thread.open" ? "open" : "settled"), style: { left: xOf(e) + "%" } })));
    cells.style.setProperty("--n", n);
  }
  function draw() {
    const n = cells.children.length;
    const t0 = events.length ? ms(events[0].at) : 0, t1 = events.length ? ms(events[events.length - 1].at) : 1;
    const cur = atLive ? t1 : (t ?? atOf(index));
    const frac = events.length > 1 ? Math.max(0, Math.min(1, (cur - t0) / Math.max(1, t1 - t0))) : 1;
    const upto = Math.floor(frac * n);
    for (let i = 0; i < n; i++) cells.children[i].classList.toggle("is-ahead", !atLive && i > upto);
    head.style.left = (frac * 100) + "%";
    range.max = String(events.length);
    range.value = String(atLive ? events.length : index);
    const when = cur != null ? clock(cur) : "";
    range.setAttribute("aria-valuetext", events.length ? `${when}, event ${atLive ? events.length : index} of ${events.length}` : "no events yet");
    time.firstChild.textContent = atLive ? (canLive ? endText : when) : when;
    time.lastChild.textContent = events.length ? ` ${dayOf(cur)}, ${atLive ? events.length : index} of ${events.length}` : "";
    play.setAttribute("aria-label", playing ? "Pause" : "Play from " + (atLive || index >= events.length ? "the start" : "here"));
    play.classList.toggle("is-playing", playing);
    play.disabled = !events.length;
    root.classList.toggle("is-replaying", !atLive);
    live.hidden = atLive || !canLive || (quietPlay && playing);
  }

  const ro = new ResizeObserver(() => { layoutCells(); draw(); });
  ro.observe(track);

  return {
    setEvents(list, { follow } = {}) {
      events = list;
      layoutCells();
      if (atLive && follow !== false) index = events.length;
      draw();
    },
    append(ev) {
      events.push(ev);
      layoutCells();
      if (atLive) index = events.length;
      draw();
    },
    get atLive() { return atLive; },
    get index() { return index; },
    get playing() { return playing; },
    get clock() { return t; },
    setCanLive(v) { canLive = v; draw(); },
    seek, start, pause, setSpeed, toLive,
    toggle() { playing ? pause() : start(); },
  };
}
