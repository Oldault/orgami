"use strict";
/* Now: who works where, from the present-tense reading — the trunks, the work
   in flight by zone with the overlaps marked, the registries, what was
   declared and matched nothing, and the rest as counts. It is the live view a
   team gets without opening Slack.

   Everything here is laid out, not computed: the kinds, zones, overlaps,
   counts and ages are lib/web/80-now.jq's, which runs the defs `orgami now`
   prints with. Ages in the payload are counted back from when the reading was
   taken, so the file is the same bytes tomorrow; how old the reading is now is
   the reader's clock, drawn by web.freshness().

   The reading is in the payload only when `orgami web` asked for it
   (WEB_WITH_NOW=1). Otherwise the view is `off` and no tab is registered. */
if (!(web.data.views.now && web.data.views.now.off)) web.register({
  id: "now",
  title: "Now",
  needs: ["cache/now/now.json"],
  render(el, view) {
    const h = web.h;
    const plural = (n, one, many) => n + " " + (n === 1 ? one : many);
    /* Only a web link becomes a link. web.h already drops any other href, but
       that leaves an anchor that looks clickable and goes nowhere; a reading
       carrying a javascript: or data: URL is drawn as plain text instead. */
    const isWeb = url => typeof url === "string" && /^https?:\/\//i.test(url.trim());
    const ext = (url, text, cls) => isWeb(url)
      ? h("a", { href: url, target: "_blank", rel: "noopener", class: cls || null }, text)
      : h("span", { class: cls || null }, text);
    const code = (url, text) => ext(url, text, "mono");
    const tag = (text, cls) => h("span", { class: "tag " + (cls || "") }, text);

    /* People's words: a pull request title, a declaration. Drawn as a quote
       with who said it, never as a fact, and only ever as text. */
    const quoted = (text, by, when, url, urlText) => h("span", { class: "quoted" },
      h("q", {}, text),
      " ", h("span", { class: "faint" }, [by, when].filter(Boolean).join(", ")),
      isWeb(url) ? [" ", ext(url, urlText || "source")] : null,
      " ", tag("quoted", "human"));

    el.append(h("h2", {}, "Now"));
    el.append(h("p", { class: "muted lede" },
      "Who works where, from one reading of ", (view.sources || []).join(" and ") || "GitHub",
      ": the open pull requests, the branches pushed with no pull request, and each trunk's CI. ",
      "A reading is a snapshot of a few minutes, not the map."));

    /* --- the reading's age and limits ------------------------------------ */
    const fresh = web.freshness(view);
    const taken = Date.parse(view.generated);
    if (!Number.isNaN(taken) && view.max_age_minutes &&
        (Date.now() - taken) / 60000 > view.max_age_minutes) {
      fresh.append(h("span", { class: "overdue over" }, "older than " + view.max_age_minutes + " min"));
    }
    el.append(fresh);

    const since = view.window && view.window.since_text ? "since " + view.window.since_text : "in the window";
    el.append(h("ul", { class: "plain counts" }, (view.repos || []).map(r => h("li", {},
      h("a", { href: "#/repos/" + encodeURIComponent(r.repo) }, r.repo), ": ",
      plural(r.prs, "open PR", "open PRs"), ", ",
      plural(r.branches, "branch", "branches"), " pushed " + since + " with no PR",
      view.generated_text ? h("span", { class: "faint" }, " · reading taken " + view.generated_text) : null))));
    if ((view.limits || []).length) {
      el.append(h("ul", { class: "plain limits faint" }, view.limits.map(l => h("li", {}, l))));
    }
    if ((view.errors || []).length) {
      el.append(h("div", { class: "panel warn" },
        h("strong", {}, "not read this time"),
        h("ul", { class: "plain" }, view.errors.map(e => h("li", {}, h("code", {}, e.source), " — ", e.message))),
        h("span", { class: "faint" }, "the rest of the reading stands; ", h("code", {}, "orgami now --refresh"), " tries again")));
    }

    /* --- trunks ------------------------------------------------------------ */
    if ((view.trunks || []).length) {
      el.append(h("h3", {}, "Trunks"));
      const label = t => view.multi_repo ? t.repo + "/" + t.branch : t.branch;
      const detail = t => {
        const failing = (t.failing || []).length ? [" · failing: ", t.failing.join(", ")] : null;
        const head = code(t.head && t.head.url, t.head && t.head.sha);
        let line;
        if (t.state === "green") line = ["green at ", head];
        else if (t.state === "running") line = ["running at ", head];
        else if (t.state === "red" && t.deploy) {
          const at = t.first_red || t.head || {};
          line = ["deploy red at ", code(at.url, at.sha), failing];
        } else if (t.state === "red" && !t.last_green) {
          line = ["red for all " + t.read + " first-parent commits read", failing];
        } else if (t.state === "red") {
          const fr = t.first_red || {};
          line = ["first red ", code(fr.url, fr.sha),
            fr.pr ? [" (", ext(fr.pr_url, "#" + fr.pr), fr.merged_by ? ", merged by " + fr.merged_by : null, ")"] : null,
            fr.when ? h("span", { class: "faint" }, " " + fr.when) : null,
            " after last green ", code(t.last_green.url, t.last_green.sha),
            t.unchecked_between ? ", " + plural(t.unchecked_between, "unchecked commit", "unchecked commits") + " between" : null,
            failing];
        } else if (t.state === "no-ci") {
          line = ["no CI reported on GitHub: none of the " + t.read + " commits read carries a check or a status, so trunk health cannot be read"];
        } else {
          line = ["unknown at ", head, ": no settled check in the " + t.read + " commits read"];
        }
        if (t.flips >= 2) line.push(h("span", { class: "faint" }, " · changed state " + t.flips + " times in the last " + t.read + " commits read"));
        return line;
      };
      const state = t => t.state === "red" && t.deploy ? "deploy red" : t.state;
      el.append(h("div", { class: "trunks" }, view.trunks.map(t =>
        h("div", { class: "trunk " + (["green", "red", "running"].includes(t.state) ? t.state : "unknown") + (t.deploy ? " deploy" : "") },
          h("div", { class: "head" }, h("span", { class: "dot", "aria-hidden": "true" }), h("strong", {}, label(t)), " ", tag(state(t), "state")),
          h("div", { class: "detail" }, detail(t))))));
    }

    /* --- zones ------------------------------------------------------------- */
    const zones = view.zones || [];
    if (zones.length) {
      el.append(h("h3", {}, "In flight, by zone"));
      el.append(h("p", { class: "muted small" },
        "A zone is read from the branch name, else from the paths changed. Two pieces of work overlap when they aim at the same base and change a file that is not a registry. ",
        "Ages are counted back from when the reading was taken."));
      for (const z of zones) {
        el.append(h("h4", {}, z.zone, " ",
          h("span", { class: "faint" }, plural(z.count, "in flight", "in flight") + (z.sharing ? " · " + z.sharing + " share files" : ""))));
        const rows = z.work.map(w => {
          const files = w.files_truncated ? "first " + w.files_listed + " of " + w.files_total : plural(w.files_total, "file", "files");
          const notes = [];
          if (w.title) notes.push(h("div", {}, quoted(w.title, w.title_by, null)));
          for (const s of w.same_files || []) {
            notes.push(h("div", { class: "same" }, tag("overlap", "warn"), " same files as ", ext(s.url, s.ref), ": ",
              s.files.map((f, i) => [i ? ", " : null, h("code", {}, f)])));
          }
          for (const d of w.declarations || []) {
            notes.push(h("div", {}, "declared: ", quoted(d.text, d.author, d.when, d.url, "Slack"),
              d.status && d.status !== "open" ? [" ", tag(d.status)] : null));
          }
          if ((w.extra_zones || []).length) notes.push(h("div", { class: "faint" }, "also in " + w.extra_zones.join(", ")));
          if (w.unrelated) notes.push(h("div", { class: "faint" }, "compared against no trunk"));
          return h("tr", { class: (w.same_files || []).length ? "overlap" : null },
            h("td", {}, w.author),
            h("td", {}, ext(w.url, w.type === "pr" ? w.ref : w.branch, w.type === "pr" ? null : "mono"),
              h("div", { class: "faint mono" }, w.type === "pr" ? w.branch : null, w.base ? " → " + w.base : null)),
            h("td", {}, w.kind),
            h("td", { class: "num age", "data-label": "age at reading" }, w.age || ""),
            h("td", { class: "num" }, files),
            h("td", { class: "notes" }, notes));
        });
        el.append(h("div", { class: "scroll" }, h("table", { class: "t work", "aria-label": "work in " + z.zone },
          h("thead", {}, h("tr", {},
            h("th", { scope: "col" }, "who"), h("th", { scope: "col" }, "work"), h("th", { scope: "col" }, "kind"),
            h("th", { scope: "col", class: "num" }, "age at reading"), h("th", { scope: "col", class: "num" }, "files"),
            h("th", { scope: "col" }, "overlaps and words"))),
          h("tbody", {}, rows))));
        if ((z.overlaps || []).length) {
          el.append(h("ul", { class: "plain overlaps" }, z.overlaps.map(o => h("li", {},
            ext(o.a.url, o.a.ref), " and ", ext(o.b.url, o.b.ref),
            o.base ? ", both on " + o.base + "," : "", " change ",
            o.files.map((f, i) => [i ? ", " : null, h("code", {}, f)])))));
        }
      }
    } else {
      el.append(h("p", { class: "empty" }, "No peer work found in the reading. Work that was never pushed is not visible."));
    }

    /* --- registries -------------------------------------------------------- */
    const reg = view.registries || {};
    if ((reg.files || []).length) {
      el.append(h("h3", {}, "Registries"));
      el.append(h("p", { class: "muted small" },
        "Hot files, changed by many. Sharing one says nothing about two pieces of work meeting; whichever merges second rebases on it."));
      el.append(h("ul", { class: "plain registries" }, reg.files.map(r => h("li", {},
        h("code", {}, view.multi_repo ? r.repo + "/" + r.path : r.path), " — ",
        plural(r.count, "item", "items") + " in flight: ",
        r.work.map((w, i) => [i ? " " : null, ext(w.url, w.ref)])))));
      if (reg.more) el.append(h("p", { class: "faint small" }, "and " + plural(reg.more, "more hot file", "more hot files")));
    }

    /* --- declared, not matched --------------------------------------------- */
    if ((view.unmatched || []).length) {
      el.append(h("h3", {}, "Declared, not matched to any work"));
      el.append(h("p", { class: "muted small" },
        "Declarations that named no pull request or branch in the reading, newest first. No zone match is claimed."));
      el.append(h("ul", { class: "plain declared" }, view.unmatched.map(d => h("li", {},
        quoted(d.text, d.author, d.when, d.url, "Slack"),
        d.status && d.status !== "open" ? [" ", tag(d.status)] : null))));
    }

    /* --- the rest, as counts ----------------------------------------------- */
    const o = view.others || {};
    const lines = [
      ["promotions", "promotion", "promotions", w => [ext(w.url, w.ref), " ", h("span", { class: "faint mono" }, w.branch + " → " + w.base)]],
      ["ports", "port", "ports", w => [ext(w.url, w.ref), w.base ? h("span", { class: "faint" }, " to " + w.base) : null]],
      ["stacks", "stacked on a feature branch", "stacked on feature branches", w => [ext(w.url, w.ref), h("span", { class: "faint mono" }, " on " + w.base)]],
      ["idle", "idle", "idle", w => [ext(w.url, w.ref), w.age ? h("span", { class: "faint" }, " updated " + w.age + " before the reading") : null]],
    ].filter(([k]) => o[k] && o[k].count);
    if (lines.length) {
      el.append(h("h3", {}, "Also open"));
      el.append(h("ul", { class: "plain others" }, lines.map(([k, one, many, draw]) => h("li", {},
        h("strong", {}, k === "idle" ? o[k].count + " idle for over " + plural(view.idle_days, "day", "days") : plural(o[k].count, one, many)),
        ": ",
        o[k].work.map((w, i) => [i ? ", " : null, draw(w)])))));
    }
  },
});
