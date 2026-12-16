import { test } from "node:test";
import assert from "node:assert/strict";
import { visibleTabs, tabFromHash, ageLine, agoText, trunkText, evidenceHref, mapModel, filterNotes, noteTags, noteDate, inline, parseMarkdown } from "../public/js/views/format.js";

const T0 = Date.UTC(2026, 11, 16, 10, 0, 0);
const iso = (ms) => new Date(ms).toISOString();
const when = () => "10:00";
const B = (data, ago, by = "mayao") => ({ generated: iso(T0 - ago), by, at: iso(T0 - ago), data });

test("no board, no tab bar: the floor is the page as before", () => {
  assert.deepEqual(visibleTabs(null), []);
  assert.deepEqual(visibleTabs({ now: null, map: null, notes: null, report: null }), []);
});

test("a null board has no tab, and the floor always leads", () => {
  const tabs = visibleTabs({ now: B({}, 0), map: null, notes: B({ notes: [] }, 0), report: null });
  assert.deepEqual(tabs.map((t) => t.id), ["floor", "now", "notes"]);
  assert.equal(tabFromHash("#notes", tabs), "notes");
  assert.equal(tabFromHash("#map", tabs), "floor", "a linked tab with no board falls back to the floor");
  assert.equal(tabFromHash("#composer-text", tabs), "floor");
  assert.equal(tabFromHash("", tabs), "floor");
});

test("the age line says when, how long ago and from whom", () => {
  const a = ageLine(B({}, 8 * 60e3, "Oldault"), "now", T0, when);
  assert.equal(a.stale, false);
  assert.equal(a.text, "As of 10:00, 8 min ago, from Oldault.");
});

test("in flight is stale after an hour, the weekly ones after eight days", () => {
  const hour = ageLine(B({}, 61 * 60e3), "now", T0, when);
  assert.equal(hour.stale, true);
  assert.match(hour.text, /^Stale: as of 10:00, 1 h ago, from mayao\. It is more than an hour old/);
  assert.equal(ageLine(B({}, 61 * 60e3), "map", T0, when).stale, false);
  assert.equal(ageLine(B({}, 7 * 86400e3), "report", T0, when).stale, false, "last Friday's report is this week's");
  const week = ageLine(B({}, 9 * 86400e3), "notes", T0, when);
  assert.equal(week.stale, true);
  assert.match(week.text, /9 days ago.*more than a week old\.$/);
  assert.equal(agoText(3 * 86400e3), "3 days ago");
  assert.equal(agoText(-5000), "under a minute ago", "a clock ahead of ours is not a negative age");
});

test("a board with no generation time says its age cannot be told", () => {
  const a = ageLine({ by: "mayao", data: {} }, "map", T0, when);
  assert.equal(a.stale, true);
  assert.match(a.text, /cannot be told/);
});

test("the trunk line is worded as orgami now words it", () => {
  assert.equal(trunkText({ state: "green", head: { sha: "1d6a0fcce279" } }), "green at 1d6a0fc");
  assert.match(trunkText({ state: "no-ci", read: 43 }), /^no CI reported on GitHub: none of the 43 commits read/);
  assert.equal(trunkText({ state: "red", head: { sha: "aaaaaaa1" }, first_red: { sha: "bbbbbbb2", pr: 12 }, merged_by_name: "Maya",
    last_green: { sha: "ccccccc3" }, unchecked_between: 1, failing: ["test"], read: 20 }),
    "red: first red bbbbbbb (#12, merged by Maya) after last green ccccccc, 1 unchecked commit between · failing: test");
  assert.equal(trunkText({ state: "red", read: 5, failing: [] }), "red for all 5 first-parent commits read");
  assert.match(trunkText({ state: "weird", head: { sha: "1234567890" }, read: 3 }), /^unknown at 1234567: no settled check in the 3 commits read$/);
});

test("evidence becomes a link only from the graph's own GitHub URL or a web URL", () => {
  const repo = "https://github.com/lanternhq/lantern";
  assert.equal(evidenceHref("backend/.env.example:29", repo), "https://github.com/lanternhq/lantern/blob/HEAD/backend/.env.example#L29");
  assert.equal(evidenceHref("docker-compose.yml", repo), "https://github.com/lanternhq/lantern/blob/HEAD/docker-compose.yml");
  assert.equal(evidenceHref("a b/c.ts:3", repo), null, "a path with a space is not one the scan writes");
  assert.equal(evidenceHref("../etc/passwd:1", repo), null);
  assert.equal(evidenceHref("src/x.ts:4", null), null, "no repository URL, no link");
  assert.equal(evidenceHref("src/x.ts:4", "https://evil.example/x/y"), null);
  assert.equal(evidenceHref("https://github.com/lanternhq/lantern/pull/3", null), "https://github.com/lanternhq/lantern/pull/3");
  assert.equal(evidenceHref("javascript:alert(1)", repo), null);
  assert.equal(evidenceHref("http://plain.example/x", repo), null);
  assert.equal(evidenceHref("", repo), null);
});

test("the map reads as repositories, then edges by kind, each with its evidence", () => {
  const groups = mapModel({
    graph: {
      nodes: [
        { id: "repo:lantern", kind: "repo", name: "lantern", meta: { url: "https://github.com/lanternhq/lantern" } },
        { id: "repo:website", kind: "repo", name: "website", meta: {} },
        { id: "vendor:stripe", kind: "vendor", name: "Stripe", meta: {} },
        { id: "service:postgres", kind: "service", name: "postgres", meta: {} },
      ],
      edges: [
        { from: "repo:lantern", to: "vendor:stripe", kind: "uses", evidence: "src/billing.ts:13" },
        { from: "repo:lantern", to: "service:postgres", kind: "depends-on", evidence: "docker-compose.yml:7" },
        { from: "repo:lantern", to: "lang:TypeScript", kind: "written-in", evidence: "" },
      ],
    },
    repos: [{ name: "lantern", meta: { description: "Routes" }, frameworks: ["Hono"] }],
  });
  assert.deepEqual(groups.map((g) => g.name), ["lantern", "website"], "a repository with no edge is still listed");
  const [l] = groups;
  assert.equal(l.description, "Routes");
  assert.deepEqual(l.frameworks, ["Hono"]);
  assert.deepEqual(l.kinds.map((k) => k.kind), ["depends-on", "uses", "written-in"]);
  assert.equal(l.kinds[0].edges[0].href, "https://github.com/lanternhq/lantern/blob/HEAD/docker-compose.yml#L7");
  assert.equal(l.kinds[2].edges[0].to, "TypeScript", "a node the graph does not list is named from its id");
  assert.equal(l.kinds[2].edges[0].href, null);
  assert.deepEqual(mapModel({}), []);
});

test("notes filter by every word and by tag", () => {
  const notes = [
    { id: "1", author: "mayao", date: "2026-12-14T16:28:54Z", repo: "lantern", topic: "router-cache", tags: ["pattern"], body: "Clear the route cache on deploy." },
    { id: "2", author: "tbrandt", date: "2026-12-15T09:00:00Z", repo: "website", topic: "og-images", tags: ["gotcha", "pattern"], body: "OG images are built at deploy." },
  ];
  assert.deepEqual(filterNotes(notes, "", null).map((n) => n.id), ["1", "2"]);
  assert.deepEqual(filterNotes(notes, "DEPLOY cache", null).map((n) => n.id), ["1"]);
  assert.deepEqual(filterNotes(notes, "website", null).map((n) => n.id), ["2"]);
  assert.deepEqual(filterNotes(notes, "", "gotcha").map((n) => n.id), ["2"]);
  assert.deepEqual(filterNotes(notes, "cache", "gotcha"), []);
  assert.deepEqual(noteTags(notes), [{ tag: "pattern", count: 2 }, { tag: "gotcha", count: 1 }]);
  assert.equal(noteDate("2026-12-14T16:28:54Z"), "2026-12-14");
});

test("markdown: only https links keep an href, the words of the rest stay", () => {
  assert.deepEqual(inline("see [#12](https://github.com/a/b/pull/12) now"), [
    { t: "text", v: "see " }, { t: "link", href: "https://github.com/a/b/pull/12", kids: [{ t: "text", v: "#12" }] }, { t: "text", v: " now" }]);
  assert.deepEqual(inline("[click](javascript:alert(1))")[0], { t: "link", href: null, kids: [{ t: "text", v: "click" }] });
  assert.equal(inline("[x](http://a.example)")[0].href, null);
  assert.deepEqual(inline("**bold** and *it* and `a*b*c`"), [
    { t: "strong", kids: [{ t: "text", v: "bold" }] }, { t: "text", v: " and " }, { t: "em", kids: [{ t: "text", v: "it" }] },
    { t: "text", v: " and " }, { t: "code", v: "a*b*c" }]);
  assert.deepEqual(inline("<b>hi</b>"), [{ t: "text", v: "<b>hi</b>" }], "HTML stays text");
  assert.equal(inline("snake_case_name")[0].v, "snake_case_name", "underscores inside a word are not emphasis");
  assert.equal(inline("at https://example.com/x.").find((t) => t.t === "link").href, "https://example.com/x");
});

test("markdown blocks: headings, paragraphs, lists, quotes, code", () => {
  const b = parseMarkdown("# Week 50\n\nTwo lines\nof one paragraph.\n\n- one\n- two\n  continued\n1. first\n\n> quoted\n\n```\n<script>x</script>\n```\n---");
  assert.deepEqual(b.map((x) => x.type), ["h", "p", "ul", "ol", "quote", "code", "hr"]);
  assert.equal(b[0].level, 1);
  assert.equal(b[1].kids[0].v, "Two lines of one paragraph.");
  assert.equal(b[2].items[1][0].v, "two continued");
  assert.equal(b[5].text, "<script>x</script>");
  assert.deepEqual(parseMarkdown(""), []);
});
