// The reel's title card, end card and captions, rendered as PNGs with Playwright.
//
//   PLAYWRIGHT=~/.bun/install/global/node_modules/playwright node docs/demos/cards.mjs
//
// Writes docs/demos/cards/*.png; docs/demos/reel.sh lays them over the clips.
// Typography is HTML rather than ffmpeg drawtext because drawtext has no
// kerning control and no font fallback, and the cards should read like the
// landing page they sit on (DESIGN.md: GitHub dark ground, green only on dark).
//
// Captions are sized for the page, not the file: the landing page shows the
// video at about half its width, so 30px here lands near 15px there — the
// smallest a caption can be and still be read without pausing.
import { createRequire } from "node:module";
import { mkdir, readFile } from "node:fs/promises";
import { join, dirname } from "node:path";
import { fileURLToPath } from "node:url";

const { chromium } = createRequire(import.meta.url)(process.env.PLAYWRIGHT || "playwright");
const here = dirname(fileURLToPath(import.meta.url));
const out = join(here, "cards");
const logo = "data:image/png;base64," + (await readFile(join(here, "..", "brand", "logo-440.png"))).toString("base64");

const css = `
  * { margin: 0; box-sizing: border-box; }
  html, body { width: 1200px; height: 720px; background: transparent; }
  body { font-family: Geist, "Inter", system-ui, sans-serif; color: #e6edf3; -webkit-font-smoothing: antialiased; }
  .mono { font-family: "JetBrains Mono", ui-monospace, monospace; }
  .card { width: 1200px; height: 720px; background: #0d1117; padding: 0 96px; display: flex; flex-direction: column; justify-content: center; }
  .eyebrow { color: #3fb950; font-size: 24px; letter-spacing: .02em; margin-bottom: 28px; display: flex; align-items: center; gap: 16px; }
  .eyebrow img { width: 56px; height: 56px; border-radius: 10px; background: #f7f5ef; padding: 6px; }
  h1 { font-size: 54px; line-height: 1.14; font-weight: 600; letter-spacing: -.015em; max-width: 960px; }
  h1 em { font-style: normal; color: #3fb950; }
  .sub { margin-top: 28px; font-size: 28px; line-height: 1.4; color: #8b949e; max-width: 900px; }
  .foot { position: absolute; left: 96px; bottom: 56px; font-size: 18px; color: #6e7681; }
  .cmd { align-self: flex-start; margin-top: 40px; font-size: 30px; color: #e6edf3; background: #161b22; border: 1px solid #30363d; border-radius: 8px; padding: 18px 22px; display: inline-block; }
  .cmd b { color: #3fb950; font-weight: 400; }
  .cap { position: absolute; left: 32px; bottom: 32px; max-width: 1136px; background: rgb(13 17 23 / .92); border: 1px solid #30363d;
         border-left: 4px solid #3fb950; border-radius: 8px; padding: 14px 22px; font-size: 30px; line-height: 1.3; font-weight: 500; }
  .cap.top { top: 32px; bottom: auto; }
`;

const cards = {
  title: `<div class="card">
    <div class="eyebrow mono"><img src="${logo}" alt="">orgami</div>
    <h1>A map of every repo in your GitHub org, with <em>the line behind every link</em>.</h1>
    <p class="sub">Your coding agent gets it before the first prompt.</p>
    <p class="foot mono">Recorded on the public honojs organization.</p>
  </div>`,
  end: `<div class="card">
    <div class="eyebrow mono"><img src="${logo}" alt="">orgami</div>
    <h1>Bash, gh and jq. No server, nothing hosted.</h1>
    <div class="cmd mono"><b>$</b> orgami init &nbsp;·&nbsp; github.com/Oldault/orgami</div>
  </div>`,
};

// Captions: name -> [text, position]. Kept short enough to read in under
// two seconds; each stays up for the whole beat it describes.
const captions = {
  "cap-ask": ["Ask your agent something that spans repos.", "bottom"],
  "cap-answer": ["It answers from the org map, and cites the line.", "bottom"],
  "cap-map": ["The same map, as one page. Click a repo.", "bottom"],
  "cap-evidence": ["Every link opens the line it came from.", "bottom"],
  "cap-note": ["Learn something the hard way? Write it down once.", "bottom"],
  "cap-recall": ["The next session reads it before the first prompt.", "bottom"],
};

await mkdir(out, { recursive: true });
const browser = await chromium.launch();
try {
  // 2x then scaled down by ffmpeg in reel.sh is not needed: these are flat
  // shapes and text at their final size, so render 1x for exact pixels.
  const page = await browser.newPage({ viewport: { width: 1200, height: 720 } });
  for (const [name, html] of Object.entries(cards)) {
    await page.setContent(`<style>${css}</style>${html}`);
    await page.evaluate(() => document.fonts.ready);
    await page.screenshot({ path: join(out, name + ".png") });
  }
  for (const [name, [text, pos]] of Object.entries(captions)) {
    await page.setContent(`<style>${css}</style><div class="cap ${pos === "top" ? "top" : ""}">${text}</div>`);
    await page.evaluate(() => document.fonts.ready);
    await page.screenshot({ path: join(out, name + ".png"), omitBackground: true });
  }
} finally {
  await browser.close();
}
console.log(out);
