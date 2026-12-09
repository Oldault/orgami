# The Now view's payload: who works where, from the present-tense reading
# (cache/now/now.json), run through the same defs `orgami now` prints with
# (lib/now.jq), so the page and the terminal cannot disagree.
#
# The reading is never part of the map. It expires in minutes, it quotes
# people's words, and `orgami doc` writes the page that gets committed and
# published. So the source is there only when lib/web.sh was asked for it
# (WEB_WITH_NOW=1, which `orgami web` sets, and `publish` only under
# `now.publish`); without it this view is `off` and the page draws no tab.
#
# No clock but the reading's own: every age is counted back from
# `generated_epoch`, so the same reading renders the same bytes tomorrow. How
# old the reading is now is the reader's clock, drawn by the browser.
include "now";

# An epoch → "7 Dec 12:00 UTC". UTC, not the local zone, so two machines
# render the same reading to the same bytes.
def _nw_time:
  now_epoch_of
  | if . == null then null
    else gmtime | (strftime("%d") | ltrimstr("0")) + " " + strftime("%b %H:%M") + " UTC" end;

# People's words, cut for a line: titles and declarations are quoted, never
# summarised, and a long one is cut where the reader can see it was.
def _nw_cut($n):
  if type != "string" then null
  else gsub("[\\r\\n\\t]+"; " ") | if length > $n then .[0:$n] + "…" else . end end;

def _nw_sha: if type == "string" then .[0:7] else null end;

def _nw_kind_label:
  if .type == "branch" then "branch, no PR"
  elif .draft then "draft PR"
  else "PR" end;

.config.now as $conf
| (.now // null) as $src
| if $src == null or $conf == null or ($conf | type) != "object" or $conf.off == true then
    # Not asked for (orgami doc, a publish without now.publish), or not set up:
    # no tab, and nothing from the reading in the page.
    {generated: null, off: true}
  elif ($src.reading | type) != "object" then
    {generated: null, missing: "orgami now --refresh"}
  else
    $src.reading as $raw
    | now_cfg($conf) as $cfg
    # The configured people, then the ones the Slack reader learned that the
    # config does not already name — the merge lib/now.sh's _now_people makes.
    | ([($cfg.people // [])[]? | select(type == "object")]) as $pconf
    | ($pconf + [($src.people // [])[]? | select(type == "object" and (.login | type) == "string")
                 | select(.login as $x | any($pconf[]; (.login // "" | ascii_downcase) == ($x | ascii_downcase)) | not)])
      as $people
    | (if (.map.repos | type) == "array" then .map.repos else null end) as $ws
    | ($raw.generated_epoch // ($raw.generated | now_epoch_of)) as $gen
    # $now is the reading's own time: ages read "before the reading".
    | ($raw | now_view($cfg; $people; $ws; ($gen // 0); null; {})) as $v
    | (($cfg.repos // []) + [($raw.work // [])[].repo] | map(select(. != null)) | unique) as $known
    | ($raw | now_join_declarations($raw.org; $known)) as $joined
    | ([$joined.declarations[] | {key: (.id // .url // "" | tostring), value: .}] | from_entries) as $decl
    | def quote_decl:
        {author: (.quoted.author // .author // "someone"),
         date: ((.quoted.date // .date // (now_decl_epoch | if . > 0 then todate else null end))),
         when: ((.quoted.date // .date // (now_decl_epoch | if . > 0 then . else null end)) | _nw_time),
         text: ((.quoted.text // .text // "") | _nw_cut(280)),
         url: (.url // .permalink // null),
         status: (.status // null)};
    # Each overlap names the other side's link, looked up once by id.
    ([$v.groups[].work[] | {key: .id, value: {ref, url}}] | from_entries) as $byid
    | ([$v.groups[].work[] | {key: .id, value: .base}] | from_entries) as $baseof
    | def link($id): $byid[$id] // {ref: $id, url: null};
    {generated: $raw.generated,
     generated_epoch: $gen,
     generated_text: ($gen | _nw_time),
     command: "orgami now --refresh",
     max_age_minutes: ($cfg.max_age_minutes // 10),
     idle_days: ($cfg.idle_days // 7),
     sources: $v.header.sources,
     window: {since: $raw.window.since, since_text: ($raw.window.since | _nw_time), hours: $raw.window.hours},
     repos: $v.header.repos,
     multi_repo: $v.header.multi_repo,
     limits: ($v.limits
              + ["Neighbours in other repositories are not searched."]
              + ["Ages are counted back from when the reading was taken, not from now."]),
     errors: [$v.errors[] | {source: (.source // "?"), message: (.message // "no reason given")}],

     trunks: [$v.trunks[]
              | {repo, branch, state, deploy: (.deploy == true),
                 head: {sha: (.head.sha | _nw_sha), url: .head.url, when: (.head.date | _nw_time)},
                 first_red: (if .first_red == null then null
                             else {sha: (.first_red.sha | _nw_sha), url: .first_red.url,
                                   when: (.first_red.date | _nw_time),
                                   pr: .first_red.pr, pr_url: .first_red.pr_url,
                                   merged_by: .merged_by_name} end),
                 last_green: (if .last_green == null then null
                              else {sha: (.last_green.sha | _nw_sha), url: .last_green.url} end),
                 unchecked_between: (.unchecked_between // 0),
                 failing: (.failing // []),
                 flips: (.flips // 0),
                 read: (.read // 0)}],

     zones: [$v.groups[]
             | {zone,
                count: (.work | length),
                sharing: ([.work[] | select(.same_files | length > 0)] | length),
                work: [.work[]
                       | {id, ref, type, url, number, branch, base,
                          author: .author_name, login: .author,
                          kind: _nw_kind_label, unrelated, age,
                          files_total, files_truncated, files_listed: (.files | length),
                          extra_zones,
                          title: (.quoted.title | _nw_cut(160)),
                          title_by: (.quoted.author // null),
                          declarations: [.declarations[] as $d | ($decl[$d | tostring] // empty) | quote_decl],
                          same_files: [.same_files[] | link(.id) + {files}]}],
                overlaps: [.overlaps[] | {a: link(.a), b: link(.b), base: $baseof[.a], files}]}],

     registries: (
       ([($raw.work // [])[] | . as $w
         | (($raw.hot // {})[$w.repo] // []) as $h
         | ($w.files // [])[] | select(now_is_hot($cfg; $h))
         | {repo: $w.repo, path: ., ref: (if $w.type == "pr" then "#\($w.number)" else $w.branch end), url: $w.url}]
        | group_by([.repo, .path])
        | map({repo: .[0].repo, path: .[0].path, count: length,
               work: (map({ref, url}) | unique_by(.ref))})
        | sort_by(-.count, .repo, .path)) as $all
       | {files: $all[0:20], more: ([($all | length) - 20, 0] | max)}),

     unmatched: [$v.unmatched_declarations[] | quote_decl],

     others: ($v.others | with_entries(.value = {count: (.value | length),
                                                 work: [.value[] | {ref, url, branch, base, author: .author_name, age}]}))}
  end
