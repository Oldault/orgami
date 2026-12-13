// The `orgami web` demo clip, recorded with Playwright — https://playwright.dev
//
//   node docs/demos/web-scene.mjs      # writes docs/demos/web.mp4 and web-still.png
//
// Needs node, ffmpeg, and Playwright with a chromium build. If `playwright` is
// not resolvable from here, point PLAYWRIGHT at it:
//
//   PLAYWRIGHT=~/.bun/install/global/node_modules/playwright node docs/demos/web-scene.mjs
//
// It records a rendered copy of a public organization, so nothing in the clip
// belongs to a client. Reproduce that first — it takes about a minute:
//
//   export ORGAMI_HOME=~/orgami-demo
//   orgami init demo --org honojs --no-docs
//   orgami scan --jobs 8 && orgami doc && orgami pull --last 2
//   orgami note --repo honox "Island components cannot access the Context object. Read the value in the page and pass it to the island as a prop."
//   orgami web
//
// Never record against a client's organization. Repository names, hostnames and
// note authors end up in every frame, and the page's own screening does not
// cover a video. Never run publish or sync for this either; the clip needs
// nothing pushed.
//
// Why screencast and not recordVideo: Playwright's built-in video is encoded at
// a low bitrate and smears small text. CDP screencast hands over each frame as
// a 2x JPEG, which is scaled down to 1200x720 at the end, so the 13px page text
// stays sharp. Frames arrive only when the page paints, so each one is held in
// ffmpeg for the real time until the next, and the take plays at the speed it
// was performed.
import { createRequire } from "node:module";
import { mkdtemp, writeFile, rm } from "node:fs/promises";
import { tmpdir } from "node:os";
import { join, dirname } from "node:path";
import { fileURLToPath } from "node:url";
import { execFileSync } from "node:child_process";

const { chromium } = createRequire(import.meta.url)(process.env.PLAYWRIGHT || "playwright");
const here = dirname(fileURLToPath(import.meta.url));
const home = process.env.ORGAMI_HOME;
if (!home) throw new Error("orgami: set ORGAMI_HOME to the demo home — see the header of this file");
const page_url = "file://" + join(home, "demo", "map", "orgami.html");
const out = join(here, "web.mp4"), still = join(here, "web-still.png");

const sleep = ms => new Promise(r => setTimeout(r, ms));
// Dwell times below are written for a relaxed read; DWELL scales them all at once.
const dwell = ms => sleep(ms * (Number(process.env.DWELL) || 0.55));
const dir = await mkdtemp(join(tmpdir(), "orgami-web-"));
const browser = await chromium.launch();
const shots = [];            // the shot list, printed at the end
let t0 = 0;
const mark = what => shots.push(((Date.now() - t0) / 1000).toFixed(1) + "s  " + what);

try {
  const ctx = await browser.newContext({
    viewport: { width: 1200, height: 720 }, deviceScaleFactor: 2,
    // Dark, to sit beside the terminal clip.
    colorScheme: "dark",
  });
  const page = await ctx.newPage(); globalThis.__page = page;

  // A headless browser draws no pointer, so the viewer could not tell what was
  // clicked. This dot follows the mouse and pulses on press; hover gets an
  // outline so the thing under it reads as the target.
  await page.addInitScript(() => {
    // The map is a canvas with no DOM node per repo. Recording where each label
    // and dot was last drawn is how the script finds a node to click.
    const P = CanvasRenderingContext2D.prototype;
    let arcs = [], texts = [];
    window.__frame = { arcs, texts };
    const clear = P.clearRect, arc = P.arc, text = P.fillText;
    P.clearRect = function (...a) { window.__frame = { arcs, texts }; arcs = []; texts = []; return clear.apply(this, a); };
    P.arc = function (x, y, r, ...a) { arcs.push([x, y]); return arc.call(this, x, y, r, ...a); };
    P.fillText = function (t, x, y, ...a) { texts.push([t, x, y]); return text.call(this, t, x, y, ...a); };

    addEventListener("DOMContentLoaded", () => {
      const css = document.createElement("style");
      css.textContent = `
        #__cur{position:fixed;left:0;top:0;width:18px;height:18px;margin:-9px 0 0 -9px;border-radius:50%;
          background:rgba(255,255,255,.92);box-shadow:0 0 0 2px rgba(0,0,0,.55),0 2px 8px rgba(0,0,0,.5);
          pointer-events:none;z-index:2147483647;transform:translate(-50px,-50px)}
        #__cur.down{animation:__pulse .45s ease-out}
        @keyframes __pulse{0%{box-shadow:0 0 0 2px rgba(0,0,0,.55),0 0 0 0 rgba(110,168,255,.9)}
          100%{box-shadow:0 0 0 2px rgba(0,0,0,.55),0 0 0 26px rgba(110,168,255,0)}}
        a:hover,button:hover{outline:2px solid rgba(110,168,255,.75);outline-offset:2px;border-radius:4px}
        html{scroll-behavior:auto!important}`;
      document.head.append(css);
      const cur = document.createElement("div"); cur.id = "__cur"; document.body.append(cur);
      addEventListener("mousemove", e => { cur.style.transform = `translate(${e.clientX}px,${e.clientY}px)`; }, true);
      addEventListener("mousedown", () => { cur.classList.remove("down"); void cur.offsetWidth; cur.classList.add("down"); }, true);
    });
  });
  page.on("pageerror", e => { throw e; });

  await page.goto(page_url + "#/overview");
  await page.waitForSelector("#nav a");
  await page.waitForFunction(() => document.querySelector("main, #view, body").innerText.includes("COUNTS"));

  // --- helpers -------------------------------------------------------------
  let cx = 640, cy = 380;
  await page.mouse.move(cx, cy);
  const ease = t => t < .5 ? 2 * t * t : 1 - Math.pow(-2 * t + 2, 2) / 2;
  async function glide(x, y, ms = 700) {
    const x0 = cx, y0 = cy, n = Math.max(2, Math.round(ms / 16));
    for (let i = 1; i <= n; i++) {
      const k = ease(i / n);
      await page.mouse.move(x0 + (x - x0) * k, y0 + (y - y0) * k);
      await sleep(ms / n);
    }
    cx = x; cy = y;
  }
  async function centre(loc) {
    await loc.evaluate(e => e.scrollIntoView({ block: "nearest" }));
    await sleep(150);
    const b = await loc.boundingBox();
    return [b.x + Math.min(b.width / 2, 40), b.y + b.height / 2];
  }
  async function hover(loc, ms = 700) { await glide(...(await centre(loc)), ms); }
  async function click(loc, ms = 700) {
    await hover(loc, ms); await sleep(180);
    await page.mouse.down(); await sleep(70); await page.mouse.up();
  }
  // Scroll by animating scrollTop, because a wheel notch jumps and reads as a cut.
  async function scrollTo(sel, y, ms = 1200) {
    await page.evaluate(([sel, y, ms]) => new Promise(done => {
      const el = sel ? document.querySelector(sel) : document.scrollingElement;
      const y0 = el.scrollTop, t0 = performance.now();
      const step = now => {
        const t = Math.min(1, (now - t0) / ms), k = t < .5 ? 2 * t * t : 1 - Math.pow(-2 * t + 2, 2) / 2;
        el.scrollTop = y0 + (y - y0) * k;
        t < 1 ? requestAnimationFrame(step) : done();
      };
      requestAnimationFrame(step);
    }), [sel, y, ms]);
  }
  async function node(name) {
    const p = await page.evaluate(name => {
      const r = document.querySelector("canvas").getBoundingClientRect(), f = window.__frame;
      const t = f.texts.find(t => t[0] === name); if (!t) return null;
      let best = null, bd = Infinity;
      for (const [x, y] of f.arcs) { const d = (x - t[1]) ** 2 + (y - t[2]) ** 2; if (d < bd) { bd = d; best = [x, y]; } }
      return [best[0] + r.left, best[1] + r.top];
    }, name);
    if (!p) throw new Error("no node labelled " + name + " on the map");
    return p;
  }
  const nav = name => page.locator("#nav a", { hasText: new RegExp("^" + name + "$") });

  // --- record --------------------------------------------------------------
  const cdp = await ctx.newCDPSession(page);
  const frames = [];
  cdp.on("Page.screencastFrame", async f => {
    const i = frames.length;
    frames.push({ t: f.metadata.timestamp, file: join(dir, String(i).padStart(6, "0") + ".jpg") });
    await writeFile(frames[i].file, Buffer.from(f.data, "base64"));
    cdp.send("Page.screencastFrameAck", { sessionId: f.sessionId }).catch(() => {});
  });
  await cdp.send("Page.startScreencast", { format: "jpeg", quality: 92, maxWidth: 2400, maxHeight: 1440, everyNthFrame: 1 });
  t0 = Date.now();

  // 1. Overview: what was read, how old it is, what refreshes it.
  mark("overview: readings, their age and the command that refreshes each");
  await glide(300, 250, 600);
  await sleep(900);
  await scrollTo(null, 330, 1300);
  mark("overview: counts, each from a file");
  await dwell(1700);
  await scrollTo(null, 0, 900);

  // 2. Map: pick a repo, see who depends on it.
  await click(nav("Map"));
  mark("map opens");
  await dwell(2200);
  await glide(...(await node("honox")), 900);
  await sleep(500);
  await page.mouse.down(); await sleep(70); await page.mouse.up();
  mark("click honox: its neighbours light up, the rest dim");
  await dwell(2600);
  await scrollTo(".map-panel", 99999, 1500);
  mark("panel scrolls to what points at honox");
  await sleep(700);
  const evidence = page.locator(".map-panel a", { hasText: "package.json:23" }).first();
  await hover(evidence, 800);
  mark("hover honox-website's evidence: package.json:23");
  await dwell(2200);

  // 3. Follow the edge to the other repo and back.
  const peer = page.locator(".map-panel button.peer", { hasText: /^honox-website$/ });
  await click(peer, 700);
  mark("click honox-website: the map recentres on it");
  await dwell(2400);
  await click(page.locator(".map-panel button.peer", { hasText: /^honox$/ }).first(), 800);
  await dwell(1300);
  await scrollTo(".map-panel", 0, 600);
  await page.screenshot({ path: join(dir, "still.png") });
  await click(page.locator(".map-panel a", { hasText: "open in Repos" }), 800);
  await page.waitForSelector("h1, h2", { state: "attached" });

  // 4. Repos: the card an agent or a new hire reads first.
  mark("repos: honox card, what it is and how to run it");
  await dwell(2600);
  await scrollTo(null, 330, 1300);
  mark("how to test it: the commands, read from the repo");
  await dwell(1900);
  await scrollTo(null, 560, 1300);
  mark("what it talks to, every row with its file:line");
  await hover(page.locator("a", { hasText: "package.json:113" }).first(), 800);
  await dwell(2200);
  // The runbook sits below the note, so the bottom of the page is the wrong stop.
  const noteY = await page.evaluate(() => {
    const el = [...document.querySelectorAll("p, div")].find(e => e.children.length < 4 && e.textContent.trim().startsWith("Island components"));
    return el.getBoundingClientRect().top + scrollY - 260;
  });
  await scrollTo(null, noteY, 1100);
  mark("the human note, with author and date");
  await dwell(2000);

  // 5. Memory: the same note in the place the team writes to.
  await scrollTo(null, 0, 500);
  await click(nav("Memory"), 900);
  mark("memory: the note, and the command that writes the next one");
  await dwell(5000);

  await cdp.send("Page.stopScreencast");
  await sleep(200);

  // --- assemble ------------------------------------------------------------
  // ffconcat holds each frame for the time to the next; the last frame is held
  // briefly so the clip does not end on the instant of the final paint.
  const lines = ["ffconcat version 1.0"];
  frames.forEach((f, i) => {
    const d = i + 1 < frames.length ? frames[i + 1].t - f.t : 0.4;
    lines.push(`file '${f.file}'`, `duration ${Math.max(d, 0.001).toFixed(4)}`);
  });
  lines.push(`file '${frames.at(-1).file}'`);
  await writeFile(join(dir, "list.txt"), lines.join("\n"));
  const mp4 = ["-y", "-v", "error", "-f", "concat", "-safe", "0", "-i", join(dir, "list.txt"),
    "-vf", "fps=25,scale=1200:720:flags=lanczos,format=yuv420p",
    "-c:v", "libx264", "-crf", "19", "-preset", "slow", "-movflags", "+faststart", out];
  execFileSync("ffmpeg", mp4, { stdio: "inherit" });
  execFileSync("ffmpeg", ["-y", "-v", "error", "-i", join(dir, "still.png"),
    "-vf", "scale=1200:720:flags=lanczos", still], { stdio: "inherit" });
  console.log(shots.join("\n"));
  console.log(`${frames.length} frames -> ${out}`);
} catch (e) { if (process.env.DEBUG_SHOT) await globalThis.__page?.screenshot({ path: process.env.DEBUG_SHOT }); throw e;
} finally {
  await browser.close();
  await rm(dir, { recursive: true, force: true });
}
