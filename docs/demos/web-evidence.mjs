// The evidence clip: click a repo on the Map, follow an edge's evidence link to
// the cited line on GitHub. Recorded with Playwright, like web-scene.mjs.
//
//   PLAYWRIGHT=~/.bun/install/global/node_modules/playwright \
//     ORGAMI_HOME=~/orgami-demo node docs/demos/web-evidence.mjs
//
// Writes docs/demos/web-evidence.mp4 and web-evidence-still.png. The demo home
// is the one web-scene.mjs describes (public org honojs). Never run publish or
// sync for this.
//
// Legibility: the clip is shown about 600px wide, so the page is rendered at an
// 800x480 viewport with a 3x pixel ratio and scaled to 1200x720. Everything
// is 1.5x larger than the 1200px take. The helpers and the cursor dot are copied
// from web-scene.mjs. Screencast frames are held for the real time to the next
// one and resampled to 25 fps, so the file is constant frame rate.
import { createRequire } from "node:module";
import { mkdtemp, writeFile, rm } from "node:fs/promises";
import { tmpdir } from "node:os";
import { join, dirname } from "node:path";
import { fileURLToPath } from "node:url";
import { execFileSync } from "node:child_process";

const { chromium } = createRequire(import.meta.url)(process.env.PLAYWRIGHT || "playwright");
const here = dirname(fileURLToPath(import.meta.url));
const home = process.env.ORGAMI_HOME;
if (!home) throw new Error("orgami: set ORGAMI_HOME to the demo home — see web-scene.mjs");
const page_url = "file://" + join(home, "demo", "map", "orgami.html");
const out = join(here, "web-evidence.mp4"), still = join(here, "web-evidence-still.png");

const sleep = ms => new Promise(r => setTimeout(r, ms));
const dir = await mkdtemp(join(tmpdir(), "orgami-evidence-"));
const browser = await chromium.launch();
const shots = [];            // [frame index, what]
const frames = [];
const mark = what => shots.push([frames.length, what]);

try {
  const ctx = await browser.newContext({ viewport: { width: 800, height: 480 }, deviceScaleFactor: 3, colorScheme: "dark" });
  const page = await ctx.newPage();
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
    P.arc = function (x, y, r, ...a) { arcs.push([x, y, r]); return arc.call(this, x, y, r, ...a); };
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
        html{scroll-behavior:auto!important}
        /* The page lays the panel under the map below 900px. Keep them side by side
           at this narrow width, so the clip can be shot at 800px and shown at 1.5x. */
        [data-view=map] .map-wrap:has(.map-panel:not([hidden])){grid-template-columns:minmax(0,1fr) 290px!important}
        [data-view=map] .map-stage{height:330px!important}
        [data-view=map] .map-panel{max-height:330px!important}`;
      document.head.append(css);
      const cur = document.createElement("div"); cur.id = "__cur"; document.body.append(cur);
      addEventListener("mousemove", e => { cur.style.transform = `translate(${e.clientX}px,${e.clientY}px)`; }, true);
      addEventListener("mousedown", () => { cur.classList.remove("down"); void cur.offsetWidth; cur.classList.add("down"); }, true);
    });
  });

  page.on("pageerror", e => { throw e; });

  await page.goto(page_url + "#/map");
  await page.waitForSelector("#nav a");
  await page.waitForSelector("canvas");
  // Off camera: let the layout stop moving and put the map under the header.
  await page.evaluate(() => window.dispatchEvent(new Event("resize")));
  await sleep(1500);
  await page.evaluate(() => scrollTo(0, document.querySelector(".map-stage").getBoundingClientRect().top + scrollY - 70));
  // Zoom the map in a notch so the labels read at half size.
  const cb = await page.locator("canvas").boundingBox();
  await page.mouse.move(cb.x + cb.width / 2, cb.y + cb.height / 2);
  for (let i = 0; i < 3; i++) { await page.mouse.wheel(0, -200); await sleep(150); }
  await sleep(2500);

  let cx = 400, cy = 300;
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
      // The label sits at one of four fixed offsets from its dot, so the dot is
      // the one arc whose offset lands on the text — nearest-arc picks a neighbour.
      let best = null, bd = Infinity;
      for (const [x, y, rad] of f.arcs) {
        for (const [dx, dy] of [[0, -rad - 10], [0, rad + 14], [rad + 6, 4], [-rad - 6, 4]]) {
          const d = (x + dx - t[1]) ** 2 + (y + dy - t[2]) ** 2;
          if (d < bd) { bd = d; best = [x, y]; }
        }
      }
      return [best[0] + r.left, best[1] + r.top];
    }, name);
    if (!p) throw new Error("no node labelled " + name + " on the map");
    return p;
  }

  // --- record --------------------------------------------------------------
  // A navigation to another origin can swap the renderer, so the screencast is
  // started again on a fresh session after it.
  let cdp;
  async function cast() {
    cdp = await ctx.newCDPSession(page);
    cdp.on("Page.screencastFrame", async f => {
      const i = frames.length;
      frames.push({ w: Date.now() / 1000, t: f.metadata.timestamp, file: join(dir, String(i).padStart(6, "0") + ".jpg") });
      await writeFile(frames[i].file, Buffer.from(f.data, "base64"));
      cdp.send("Page.screencastFrameAck", { sessionId: f.sessionId }).catch(() => {});
    });
    await cdp.send("Page.startScreencast", { format: "jpeg", quality: 92, maxWidth: 2400, maxHeight: 1440, everyNthFrame: 1 });
  }
  await cast();
  await sleep(300);

  mark("map, settled");
  await sleep(1000);
  await glide(...(await node("honox")), 900);
  await sleep(400);
  await page.mouse.down(); await sleep(70); await page.mouse.up();
  mark("click honox: neighbours light up, the rest dim, panel opens");
  await sleep(600);
  const head = await page.locator(".map-panel h4").innerText();
  if (head.trim() !== "honox") throw new Error("clicked " + head + ", not honox");
  await sleep(2400);
  await page.screenshot({ path: join(dir, "still.png") });

  // The panel scrolls only as far as the row needs.
  const ev = page.locator(".map-panel a", { hasText: "package.json:23" }).first();
  const href = await ev.getAttribute("href");
  await scrollTo(".map-panel", await page.evaluate(() => {
    const p = document.querySelector(".map-panel"), a = [...p.querySelectorAll("a")].find(a => a.textContent.includes("package.json:23"));
    return p.scrollTop + a.getBoundingClientRect().top - p.getBoundingClientRect().top - 150;
  }), 1000);
  await sleep(300);
  mark("panel scrolls to: references honox-website, package.json:23");
  const b = await ev.boundingBox();
  await glide(b.x + b.width / 2, b.y + b.height / 2, 800);
  mark("cursor on package.json:23");
  await sleep(1000);
  // The link opens a new tab; follow it in this one so the same capture sees it.
  await ev.evaluate(a => a.removeAttribute("target"));
  mark("click package.json:23");
  await page.mouse.down(); await sleep(70); await page.mouse.up();
  await cdp.send("Page.stopScreencast").catch(() => {});
  await page.waitForURL(u => u.href.startsWith("https://github.com/"), { timeout: 30000 });
  await page.waitForLoadState("load");
  // GitHub, logged out: take down any cookie or sign-in notice, then enlarge.
  for (const name of [/^Reject$/i, /^Accept$/i, /^Dismiss$/i]) {
    const btn = page.getByRole("button", { name }).first();
    if (await btn.isVisible().catch(() => false)) await btn.click().catch(() => {});
  }
  await page.addStyleTag({ content: "html{zoom:1.35} .cookie-banner,#cookie-consent-banner,[data-testid=cookie-banner]{display:none!important}" });
  await page.waitForSelector("#LC23, [id=LC23], .react-code-line-contents", { timeout: 30000 });
  await sleep(1500);
  await page.evaluate(() => { const l = document.querySelector("#LC23, [id=LC23]"); if (l) l.scrollIntoView({ block: "center" }); });
  await sleep(1200);
  if (process.env.DEBUG_SHOT) await page.screenshot({ path: process.env.DEBUG_SHOT });
  const line23 = await page.evaluate(() => (document.querySelector("#LC23, [id=LC23]") || {}).innerText);
  console.log("line 23:", JSON.stringify(line23), href);
  await cast();
  await page.mouse.move(cx + 1, cy + 1);
  mark("github: line 23 in view");
  await sleep(4500);
  const stopped = Date.now() / 1000;
  await cdp.send("Page.stopScreencast");
  await sleep(200);

  // --- assemble ------------------------------------------------------------
  // Each frame is held for the real time to the next. The wait for GitHub to
  // load (no frames) is capped so the cut is quick, and the last frame holds.
  const lines = ["ffconcat version 1.0"], at = [];
  let acc = 0;
  const cut = shots.find(s => s[1] === "github: line 23 in view")[0];
  frames.forEach((f, i) => {
    at.push(acc);
    let d = i + 1 < frames.length ? frames[i + 1].t - f.t : stopped - f.w + 0.3;   // a static page sends no frames, so the last one holds until the stop
    if (i + 1 === cut) d = Math.min(d, 0.5);
    acc += Math.max(d, 0.001);
    lines.push(`file '${f.file}'`, `duration ${Math.max(d, 0.001).toFixed(4)}`);
  });
  lines.push(`file '${frames.at(-1).file}'`, "duration 0.04");
  await writeFile(join(dir, "list.txt"), lines.join("\n"));
  execFileSync("ffmpeg", ["-y", "-v", "error", "-f", "concat", "-safe", "0", "-i", join(dir, "list.txt"),
    "-vf", "fps=25,scale=1200:720:flags=lanczos,scale=out_range=tv,format=yuv420p", "-r", "25", "-fps_mode", "cfr", "-t", acc.toFixed(2),
    "-c:v", "libx264", "-crf", "18", "-preset", "slow", "-movflags", "+faststart", out], { stdio: "inherit" });
  execFileSync("ffmpeg", ["-y", "-v", "error", "-i", join(dir, "still.png"), "-vf", "scale=1200:720:flags=lanczos", still], { stdio: "inherit" });
  console.log(shots.map(([i, w]) => (at[Math.min(i, at.length - 1)]).toFixed(1) + "s  " + w).join("\n"));
  console.log(`total ${acc.toFixed(1)}s, ${frames.length} frames -> ${out}`);
} catch (e) { if (process.env.DEBUG_SHOT) 0; throw e;
} finally {
  await browser.close();
  await rm(dir, { recursive: true, force: true });
}
