# orgami near: the other work in flight that touches my paths (design §4,
# §6.1, §6.4). A program, not a module: lib/near.sh runs it, and the backtest
# drives it directly on a reading rebuilt for a past moment:
#
#   jq -n -L lib --slurpfile reading now.json --argjson facts F --argjson cfg C \
#      --argjson people P --argjson workspaces W --argjson hot H \
#      --argjson now N --arg org O --arg mode M -f lib/near.jq
#
# $facts       {repo, branch, toplevel, base, base_source, base_sha, behind,
#               fetch_age, paths, me, cochange, refreshed}, gathered from local git by
#               near.sh; cochange is now_cochange's answer, or null when skipped
#               (refreshed: null without --refresh, false when it failed);
#               an object, or a one-element array from --slurpfile
# $cfg         the now config (defaults are filled in again here)
# $people      [{login, name}]
# $workspaces  {repo: [dir]} or map/repos.json, or null
# $hot         the computed hot set of the base trunk, [path] or the
#              hot-<repo>-<trunk>.json rows; the reading's own set is added
# $mode        text | brief | json | line | hook | alert
#
# What a person wrote (titles, bodies, declarations) stays under `quoted` in
# the JSON. The hook, alert and line output never carry it: an agent reads
# those as fact, so they are built from numbers, display names, file basenames
# and shas only (and, in --line, branch names cut to the characters a ref
# normally holds).

include "now";

# --- small words --------------------------------------------------------------------

def _nr_plural($n; $one; $many): "\($n) \(if $n == 1 then $one else $many end)";

# What the reading searched, for "found in …" and "nothing found in …". A
# count is null when its source failed: not read is not the same as none.
def _nr_searched($h; $sincep):
  [if $h.prs != null then _nr_plural($h.prs; "open PR"; "open PRs") else empty end,
   if $h.branches != null then "\(_nr_plural($h.branches; "branch"; "branches")) pushed \($sincep)" else empty end]
  | if length == 0 then "neither open PRs nor branches were read this time"
    else join(" and ")
         + (if $h.prs == null then "; open PRs not read this time"
            elif $h.branches == null then "; branches not read this time" else "" end) end
    + (if ($h.files_unread // 0) > 0 then "; " + _now_unread_files($h.files_unread) else "" end);

# 4000 → "4,000".
def _nr_k: tostring | if length <= 3 then . else (.[:-3] | _nr_k) + "," + .[-3:] end;

def _nr_ago:
  if . == null then "at an unknown time" elif . == "just now" then . else . + " ago" end;

def _nr_day:
  now_epoch_of
  | if . == null then null else localtime | (strftime("%d") | ltrimstr("0")) + " " + strftime("%b") end;

def _nr_clock:
  now_epoch_of | if . == null then "?" else localtime | strftime("%H:%M") end;

# A list cut at $n, with how many were left out.
def _nr_cap($xs; $n; $sep):
  ($xs[:$n] | join($sep)) + (if ($xs | length) > $n then " +\(($xs | length) - $n)" else "" end);

# A file's basename as hook and line output may carry it: no control
# character, and short. A file name is still somebody's choice of words.
def _nr_base:
  if type == "string" then split("/") | last | gsub("[\u0001-\u001f\u007f]"; "")
    | if length > 60 then .[:57] + "..." else . end
  else "" end;

# A branch name cut to what a ref normally holds, for --line.
def _nr_branch: if type == "string" then gsub("[^A-Za-z0-9._/+-]"; "") | .[:80] else "" end;

def _nr_name: if type == "string" then gsub("[\u0001-\u001f\u007f]"; "") | .[:60] else "unknown" end;

# Work as numbers only: #N per pull request, and a count of the branches.
def _nr_numbers:
  ([.[] | select(.type == "pr") | "#\(.number)"]) as $p
  | ([.[] | select(.type != "pr")] | length) as $b
  | ($p | join(" "))
    + (if $b > 0 then (if ($p | length) > 0 then " and " else "" end) + _nr_plural($b; "branch"; "branches") else "" end);

# Work for a person reading text: #N, or the branch by name.
def _nr_refs: map(if .type == "pr" then "#\(.number)" else "branch \(.branch)" end) | join(" ");

# One item as the JSON carries it: computed facts, and the title only under
# `quoted`. The body stays out: near answers "who is here", not "what they
# said", and every quoted line handed to an agent is one more to weigh.
def _nr_out:
  del(.files, .cold_files, .zones, .zone, .zone_from, .extra_zones, .order, .declarations)
  | .quoted |= (if type == "object" then {author, date, url, title} else null end);

# --- the view -----------------------------------------------------------------------

def _nr_view:
  ($reading[0] // {}) as $r
  | now_cfg($cfg) as $c
  # near.sh hands the facts over as a file (--slurpfile), the backtest as
  # --argjson: either way they are one object.
  | ($facts | if type == "array" then .[0] else . end // {}) as $f
  | $f.repo as $repo
  | (if ($org // "") == "" then $r.org else $org end) as $orgname
  | (if ($f.branch // "") == "" then null else $f.branch end) as $branch
  | (if ($f.base // "") == "" then null else $f.base end) as $base
  | ([($f.paths // [])[] | strings] | unique) as $paths
  | ($f.me // $c.me) as $me
  | (($hot // []) | if type == "object" then (.[$repo] // []) elif type == "array" then . else [] end) as $h0
  | ([($h0[] | if type == "object" then .path else . end), ((($r.hot // {})[$repo] // [])[])] | map(strings) | unique) as $H
  # A default branch the reading read CI for is a trunk too, as near.sh counts it.
  | ([($c.trunks // [])[], (($r.trunks // [])[] | select(.repo == $repo) | .branch)] | map(strings) | unique) as $trunks
  # Standing on a trunk, nothing is stacked on "this branch": what is based on
  # it is everybody's work, compared like any peer.
  | ($branch != null and any($trunks[]; . == $branch)) as $ontrunk
  | [($r.work // [])[] | select(.repo == $repo)] as $inrepo
  # The caller's own branch is not a neighbour of itself.
  | [$inrepo[] | select(($branch != null and .branch == $branch) | not)] as $work
  | ([$work[] | _now_item($c; $people; $workspaces; $now; {($repo): $H})]
     | _now_order
     | map(. + {zones: ([.cold_files[] | now_fine_zone($c; $workspaces; $repo)] | unique)})) as $items

  # My paths: the hot ones never make a neighbour, they make the registries line.
  | [$paths[] | select(now_is_hot($c; $H) | not)] as $mycold
  | (reduce ($mycold[] | select(endswith("/") | not)) as $p ({}; .[$p] = true)) as $myset
  # A directory I named (near.sh keeps its trailing slash) holds every file under it.
  | [$mycold[] | select(endswith("/"))] as $mydirs
  # A zone every piece of work in the repo is in (a single-package repo's src,
  # a top-level file's (root)) says nothing about meeting anyone.
  | ([$items[] | select(.cold_files | length > 0)]) as $withfiles
  | ([$mycold[] | now_fine_zone($c; $workspaces; $repo)] | unique
     | map(select(. != "(root)") | . as $z
           | select((($withfiles | length) >= 2 and all($withfiles[]; any(.zones[]; . == $z))) | not))) as $myzones

  # Mine: what I opened, and my stack both ways, whoever opened it.
  | (if $branch == null or $ontrunk then [] else [_now_up($trunks; $inrepo; $repo; $base; [$branch]) | .id] end) as $up
  | (if $branch == null or $ontrunk then [] else [_now_down($trunks; $inrepo; $repo; [$branch]; [$branch]) | .id] end) as $down
  | (($up + $down) | unique) as $stack
  | ([$items[] | select($me != null and ((.author // "") | ascii_downcase) == ($me | ascii_downcase)) | .id]
     + $stack | unique) as $mine
  # On a trunk there is no branch zone to compare: work based on it is anybody's.
  | (if $ontrunk then null else $branch | now_branch_zone($c) end) as $mybz

  | def ismine: .id as $id | any($mine[]; . == $id);
    def instack: .id as $id | any($stack[]; . == $id);
    def aimed: $base == null or .base == $base;
    def shared: [.cold_files[] | . as $p | select($myset[$p] == true or any($mydirs[]; . as $d | $p | startswith($d)))];
    # Ports, promotions and idle work are counted by number whoever opened
    # them; only my stack is left out, it has its own lines.
    def touching($k): [$items[] | select(.kind == $k and (instack | not)) | . + {shared: shared} | select(.shared | length > 0)];

  # My own other work on my files is the one thing about it worth saying:
  # two of my sessions editing the same file conflict like anybody's. Its base
  # does not matter, both land somewhere I will have to reconcile.
  ([$items[] | select(ismine and (instack | not) and (.kind == "peer" or .kind == "stack"))
    | . + {shared: shared, relation: null} | select(.shared | length > 0)]) as $yours_files
  | ([$items[] | select(instack)
      | . + {relation: (.id as $id
                        | if any($up[]; . == $id) then "this branch is stacked on it"
                          else "stacked on this branch" end)}]) as $yours_stack
  | ($yours_files + $yours_stack) as $yours
  | ([$items[] | select(.kind == "peer" and aimed and (ismine | not))
      | . + {shared: shared} | select(.shared | length > 0)]) as $same_files
  # Same zone: when both branches name a zone (feat/<zone>/...), that is what
  # the people who cut them meant, and it decides; otherwise the fine path
  # zones of the files.
  | ([$items[] | select(.kind == "peer" and aimed and (ismine | not) and (shared | length == 0))
      | (.branch | now_branch_zone($c)) as $obz
      | if $mybz != null and $obz != null then
          (if $obz == $mybz then . + {zone_by: "branch", zone_files: [], zones_hit: [$obz]} else empty end)
        else
          . + {zone_by: "path", zone_files: [.cold_files[] | select(now_fine_zone($c; $workspaces; $repo) as $z | any($myzones[]; . == $z))]}
          | select(.zone_files | length > 0)
          | . + {zones_hit: ([.zone_files[] | now_fine_zone($c; $workspaces; $repo)] | unique)}
        end]) as $same_zone
  | ([$yours[].id, $same_files[].id, $same_zone[].id]) as $placed

  | ($f.cochange) as $cc
  # Registries: hot files that are among my paths (named, or under a directory
  # I named) and open in other work not listed above. A hot file that merely
  # changes with mine is not one I touch: co-change has its own section, and a
  # generated registry rebuilt by everyone would otherwise name every PR. Ports,
  # promotions and idle work have their own lines. A peer aimed at another
  # trunk never merges where I do (the trunks share no history), so nobody
  # rebases on it.
  | def mypath: . as $p | any($paths[]; . as $d | $p == $d or (($d | endswith("/")) and ($p | startswith($d))));
    ([$items[] | select(((.kind == "peer" and aimed) or .kind == "stack") and (.id as $id | any($placed[]; . == $id) | not))
      | . + {hot_shared: ([.files[] | select(now_is_hot($c; $H) and mypath)] | unique)}
      | select(.hot_shared | length > 0)]) as $reg
  | (if ($reg | length) == 0 then null else {files: ([$reg[].hot_shared[]] | unique), work: $reg} end) as $registries
  # The rest of my own work shares none of my files: one count, never a row
  # each. Idle work of mine is not counted at all, and what holds one of my
  # files elsewhere (a registry, a port, a promotion, idle) is said there.
  | ([$reg[].id, (touching("port"), touching("promotion"), touching("idle"))[].id]) as $said
  | ([$items[] | select(ismine and (instack | not) and .kind != "idle" and (.id as $id | any($placed[], $said[]; . == $id) | not))]
     | length) as $yours_more

  | (if $cc == null or ($cc | type) != "object" then null
     elif $cc.missing == true then {missing: true, trunk: $base}
     else {missing: false, span: $cc.span, touching: ($cc.touching // 0),
           files: [($cc.files // [])[]
                   | select(.path as $p | (any($paths[]; . == $p) | not) and ($p | now_is_hot($c; $H) | not))
                   | .path as $p
                   | . + {open_in: [$items[] | select(any(.files[]; . == $p)) | {id, type, number, branch}],
                          sample_urls: [(.samples // [])[] | "https://github.com/\($orgname)/\($repo)/commit/\(.)"]}]}
     end) as $cochange

  | ($r | now_join_declarations($orgname; ((($c.repos // []) + [$repo]) | unique))) as $rj
  | ([($rj.unmatched_declarations // [])[] | select(.repo == null or .repo == $repo)]) as $unmatched

  | (first(($r.trunks // [])[] | select(.repo == $repo and .branch == $base)) // null) as $t0
  | (if $t0 == null then null
     else $t0 + {merged_by_name: (if $t0.first_red.merged_by != null then $t0.first_red.merged_by | now_display($people) else null end)} end) as $trunk

  | ($r.generated_epoch // ($r.generated | now_epoch_of)) as $gen
  | (if $gen == null then null else ($now - $gen | if . < 0 then 0 else . end) end) as $agesec
  # A source that failed this time was not read: its count is null, never a
  # firm 0, and it does not count towards where the reading came from. Only
  # this repo's errors count: another repo's failed branches say nothing here.
  | ($r.errors // []) as $errs
  | ($r.sources.prs.ok == false or any($errs[]; .source == "prs")) as $prs_unread
  | any($errs[]; .source == "branches \($repo)") as $br_unread
  | any($errs[]; .source == "ci \($repo)") as $ci_unread
  | (($r.sources.prs != null and ($prs_unread | not))
     or ($r.sources.branches != null and ($br_unread | not))
     or ($r.sources.ci != null and ($ci_unread | not))) as $github
  | {version: 1,
     repo: $repo, branch: $branch, base: $base, base_source: $f.base_source,
     refreshed: (if $f.refreshed == true or $f.refreshed == false then $f.refreshed else null end),
     facts: ($f | del(.cochange, .refreshed) | .paths = $paths),
     labels: $c.labels,
     header: {prs: (if $prs_unread then null else [$inrepo[] | select(.type == "pr")] | length end),
              branches: (if $br_unread then null else [$inrepo[] | select(.type == "branch")] | length end),
              since: $r.window.since, since_text: ($r.window.since | now_fmt_time),
              generated: $r.generated, generated_epoch: $gen, clock: ($gen | _nr_clock),
              age_seconds: $agesec, age: ($agesec | now_dur),
              stale: ($agesec == null or $agesec > (($c.max_age_minutes // 10) * 60)),
              max_age_minutes: ($c.max_age_minutes // 10),
              idle_days: ($c.idle_days // 7),
              files_unread: ([$items[] | select(.files_unread)] | length),
              sources: [if $github then "GitHub" else empty end,
                        if $r.sources.slack.ok == true then "Slack" else empty end]},
     yours: [$yours[] | _nr_out],
     yours_more: $yours_more,
     same_files: [$same_files[] | _nr_out],
     same_zone: {zones: ([$same_zone[].zones_hit[]] | unique), work: [$same_zone[] | _nr_out]},
     registries: (if $registries == null then null else {files: $registries.files, work: [$registries.work[] | _nr_out]} end),
     ports: [touching("port")[] | _nr_out],
     promotions: [touching("promotion")[] | _nr_out],
     idle: [touching("idle")[] | _nr_out],
     cochange: $cochange,
     unmatched_declarations: $unmatched,
     trunk: $trunk,
     limits: (["Unpushed work and neighbours in other repositories (callers of an API you change) are not searched."]
              + (([$items[] | select(.files_unread)] | length) as $n
                 | if $n > 0 then ["\(_now_unread_files($n)): the compare failed, so work on your paths there is not listed."] else [] end)
              + (if $base == null then ["No base trunk was found, so same-file work is listed whatever its base."] else [] end)
              + (if $r.sources.branches.truncated == true then ["The push history read was cut at its page cap; older pushes in the window are missing."] else [] end)
              + (($r.sources.branches.skipped // 0) as $s
                 | if $s > 0 then ["\(_nr_plural($s; "branch was"; "branches were")) not compared (max_branches \($c.max_branches // 30))."] else [] end)
              + (([$work[] | select(.files_truncated == true)] | length) as $n
                 | if $n == 1 then ["1 PR lists only its first 100 files."]
                   elif $n > 1 then ["\($n) PRs list only their first 100 files."] else [] end)),
     errors: ($r.errors // [])};

# --- text ---------------------------------------------------------------------------

# Rows of cells to aligned lines; the last cell is not padded.
def _nr_cols:
  . as $rows
  | if length == 0 then []
    else ([range(0; $rows[0] | length) as $i | [$rows[][$i] | length] | max]) as $w
    | [$rows[] | [range(0; length) as $i | .[$i] | if $i == (($w | length) - 1) then . else _now_pad($w[$i] + 2) end]
       | join("") | sub(" +$"; "")]
    end;

def _nr_lab: if .type == "pr" then "#\(.number)" + (if .draft then " draft" else "" end) else "branch" end;
def _nr_when: if .type == "pr" then "updated " + (.age | _nr_ago) else "pushed " + (.age | _nr_ago) + ", no PR" end;

def _nr_age_text:
  if .age_seconds == null then "of unknown age"
  elif .age_seconds < 60 then "under a minute old"
  else "\(.age) old" end;

def _nr_kind_line($xs; $one; $many):
  ($xs | length) as $n
  | ($xs | map(.base) | unique) as $b
  | "  " + _nr_plural($n; $one; $many)
    + (if ($b | length) == 1 and $b[0] != null then " to \($b[0])" else "" end)
    + (if $n == 1 then " touches" else " touch" end) + " these files (\($xs | _nr_numbers))";

def _nr_render($brief):
  . as $v
  | (if $brief then 3 else 1000000 end) as $cap
  | def more($xs): if ($xs | length) > $cap then "  +\(($xs | length) - $cap) more" else empty end;
    def withurl($rows; $xs): [range(0; $rows | length) as $i | ($rows | _nr_cols)[$i], (if $xs[$i].url != null then "        \($xs[$i].url)" else empty end)];
  ($v.header.since_text) as $since
  | (if $since != null then "since \($since)" else "in the window" end) as $sincep
  | ($v.facts.fetch_age) as $fa
  | [
      (if $v.refreshed == false then "not refreshed: the refresh did not finish, so this is the reading there was" else empty end),
      ("\($v.repo) · \($v.branch // "detached HEAD")"
       + (if $v.base != null then
            " from \($v.base)"
            + (if $v.facts.base_sha != null then " \($v.facts.base_sha | .[0:7])" else "" end)
            + (if $v.facts.behind != null then ", \($v.facts.behind) behind origin/\($v.base)" else "" end)
            + (if $fa == null then " (never fetched)" else " (as of last fetch \($fa | now_dur | _nr_ago))" end)
          else " · compared against no trunk" end)
       + " · " + _nr_plural($v.facts.paths | length; "path"; "paths")),
      ((_nr_searched($v.header; $sincep) | if startswith("neither") then . else "found in " + . end) + ", reading "
       + ($v.header | _nr_age_text)
       + (if $v.header.stale and $v.header.age_seconds != null then " (older than \($v.header.max_age_minutes) min; refreshing in the background)" else "" end)
       + "."),
      ($v.limits | join(" ")),
      ($v.errors[] | "not read this time: \(.source // "?"): \(.message // "no reason given")"),
      "",
      ([$v.yours[] | select(.relation == null)] as $mf
       | [$v.yours[] | select(.relation != null)] as $ms
       | (if ($mf | length) > 0 then
            "yours, same files",
            ($mf[:$cap] as $xs
             | withurl([$xs[] | ["  " + _nr_lab, .author_name, .branch,
                                 _nr_when + (if .base != null and .base != $v.base then ", to \(.base)" else "" end),
                                 _nr_cap(.shared; 5; ", ")]]; $xs)[]),
            more($mf)
          else empty end),
         (if ($ms | length) > 0 then
            "yours, stacked",
            ([$ms[:$cap][] | ["  " + _nr_lab, .author_name, .branch, "(\(.relation))"]] | _nr_cols[]),
            more($ms)
          else empty end),
         (if ($v.yours_more // 0) > 0 then
            (if ($v.yours | length) > 0 then "and \($v.yours_more) more of yours" else "\($v.yours_more) of yours" end)
            + ", none on these files"
          else empty end)),
      (if ($v.same_files | length) > 0 then
         "same files",
         ($v.same_files[:$cap] as $xs
          | withurl([$xs[] | ["  " + _nr_lab, .author_name, .branch, _nr_when, _nr_cap(.shared; 5; ", ")]]; $xs)[]),
         more($v.same_files)
       else empty end),
      (if ($v.same_zone.work | length) > 0 then
         "same zone \($v.same_zone.zones | join(", ")), no shared file",
         ($v.same_zone.work[:$cap] as $xs
          | withurl([$xs[] | ["  " + _nr_lab, .author_name, .branch, _nr_when,
                              if .zone_by == "branch" then "same branch zone"
                              else "\(_nr_plural(.zone_files | length; "file"; "files")) in the zone" end]]; $xs)[]),
         more($v.same_zone.work)
       else empty end),
      (if $v.registries != null then
         "registries (hot files, changed by many): \(_nr_cap($v.registries.files; 5; ", ")) "
         + (if ($v.registries.files | length) == 1 then "is" else "are" end)
         + " also open in \($v.registries.work | _nr_refs); whichever merges second rebases on them"
       else empty end),
      (if ($v.ports | length) > 0 or ($v.promotions | length) > 0 then
         "ports and promotions",
         (if ($v.ports | length) > 0 then _nr_kind_line($v.ports; "port"; "ports") else empty end),
         (if ($v.promotions | length) > 0 then _nr_kind_line($v.promotions; "promotion"; "promotions") else empty end)
       else empty end),
      (if ($v.idle | length) > 0 then
         ($v.idle | length) as $n
         | (if all($v.idle[]; .type == "pr") then _nr_plural($n; "PR"; "PRs") else _nr_plural($n; "item"; "items") end) as $what
         | "idle: \($what) with no update for over \(_nr_plural($v.header.idle_days; "day"; "days")) "
           + (if $n == 1 then "touches" else "touch" end) + " these files (\($v.idle | _nr_numbers))"
       else empty end),
      (if ([$v.yours, $v.same_files, $v.same_zone.work, $v.ports, $v.promotions, $v.idle] | map(length) | add) == 0 and $v.registries == null then
         (_nr_searched($v.header; $sincep) | if startswith("neither") then "nothing found: " + . else "nothing found in " + . end)
       else empty end),
      (if $v.cochange == null then empty
       elif $v.cochange.missing then "co-change not read yet: the next refresh in this checkout builds it"
       elif ($v.cochange.files | length) == 0 then empty
       else
         ($v.cochange.span) as $s
         | "usually changed with these paths ("
           + (if $s.commits != null then "\($s.commits | _nr_k) commits on \($s.trunk // $v.base)" else "the log of \($s.trunk // $v.base)" end)
           + (if $s.oldest_epoch != null then " since \($s.oldest_epoch | _nr_day)" else "" end)
           + ", no merges; correlation, not dependency)",
         ($v.cochange.files[:$cap] as $xs
          | ([$xs[] | ["  " + .path,
                       "in \((.share * 100 + 0.5) | floor)% of \($v.cochange.touching) commits, \(_nr_plural(.authors; "author"; "authors"))"
                       + (if (.open_in | length) > 0 then ", open in \(.open_in | _nr_refs)" else "" end)]] | _nr_cols) as $rows
          | range(0; $xs | length) as $i
          | $rows[$i], (if ($xs[$i].sample_urls | length) > 0 then "        e.g. " + ($xs[$i].sample_urls | join(" ")) else empty end)),
         more($v.cochange.files)
       end),
      (if ($v.unmatched_declarations | length) > 0 then
         "declared, not matched to any work (quoted, newest first)",
         ($v.unmatched_declarations[:$cap][]
          | "  \(.quoted.author // .author // "someone"), \((.quoted.date // .date // .epoch) | now_fmt_time // "undated"): "
            + ((.quoted.text // .text // "") | (split("\n")[0] // "") | if length > 120 then .[0:120] + "…" else . end | tojson)
            + (if (.url // .permalink) != null then "  \(.url // .permalink)" else "" end)),
         more($v.unmatched_declarations)
       else empty end),
      # A trunk with no CI at all says so in `now`; near runs at every edit, where
      # a standing "no CI" line would be noise rather than news.
      (if $v.trunk != null and ($v.trunk.state | IN("green", "no-ci") | not) then
         "trunk", "  \($v.base) " + ($v.trunk | _now_trunk_text(false))
       else empty end)
    ]
  | join("\n") | sub("\n+$"; "");

# --- one line ------------------------------------------------------------------------

# --line (§6.4): one line to paste where a protocol asks for neighbours. Its
# few words come from now.labels, so a team writes it in its own language.
def _nr_line:
  . as $v
  | ($v.labels // {}) as $L
  | def who: (.author_name | _nr_name);
    def one($files):
      (if .type == "pr" then "#\(.number) \(who)" else "\($L.branch // "branch") \(.branch | _nr_branch) \(who)" end)
      + (if ($files | length) > 0 then " (\(_nr_cap([$files[] | _nr_base] | unique; 3; ", ")))" else "" end);
  ([($v.same_files[] | one(.shared)), ($v.yours[] | select(.relation == null) | one(.shared)),
    ($v.same_zone.work[] | one([]))]) as $near
  | [(if ($near | length) > 0 then $near[] else ($L.none // "none") end),
     (if $v.registries != null then
        "\($L.registries // "registries"): \(_nr_cap([$v.registries.files[] | _nr_base] | unique; 3; ", ")) in "
        + ([$v.registries.work[] | if .type == "pr" then "#\(.number)" else "\($L.branch // "branch") \(.branch | _nr_branch)" end] | join(" "))
      else empty end),
     "\($L.reading // "reading") \($v.header.clock)" + (if $v.refreshed == false then " (not refreshed)" else "" end)]
  | join(" · ");

# --hook (§6.1) and --hook --alert (§6.2). The alert speaks only when another
# piece of work holds my files (one of my own other sessions included) or the
# base trunk is red; the session line always gives the counts.
def _nr_hook($alert):
  . as $v
  | ($v.trunk != null and $v.trunk.state == "red") as $red
  | [$v.yours[] | select(.relation == null)] as $mf
  | def who: (.author_name | _nr_name);
    def files: " (\(_nr_cap([.shared[] | _nr_base] | unique; 3; ", ")))";
    def touch: (if .type == "pr" then "#\(.number) \(who)" else "a branch of \(who)" end) + files;
    def mytouch: (if .type == "pr" then "#\(.number)" else "a branch" end) + files;
  [(if $alert then empty
    else (if $v.header.prs == null then "open PRs not read this time" else _nr_plural($v.header.prs; "open PR"; "open PRs") end)
         + ", "
         + (if $v.header.branches == null then "branches not read this time" else _nr_plural($v.header.branches; "branch"; "branches") end)
         + (if $v.header.files_unread > 0 then ", files of \($v.header.files_unread) not read" else "" end) end),
   (if ($v.same_files | length) > 0 then "touching your files: " + _nr_cap([$v.same_files[] | touch]; 3; ", ") else empty end),
   (if ($mf | length) > 0 then "your other work on these files: " + _nr_cap([$mf[] | mytouch]; 3; ", ") else empty end),
   (if ($alert | not) and ($v.same_zone.work | length) > 0 then "same zone: \($v.same_zone.work | _nr_numbers)" else empty end),
   (if ($alert | not) and $v.registries != null then "registries also open in \($v.registries.work | _nr_numbers)" else empty end),
   (if $red then
      "\($v.base) " + (if $v.trunk.deploy == true then "deploy red at \(($v.trunk.first_red.sha // $v.trunk.head.sha) | _now_short)"
                       else "red since \(($v.trunk.first_red.sha // $v.trunk.head.sha) | _now_short)" end)
    else empty end),
   "orgami near for the list"] as $parts
  | if $alert and ($v.same_files | length) == 0 and ($mf | length) == 0 and ($red | not) then ""
    else "orgami · in flight (from \(if ($v.header.sources | length) > 0 then $v.header.sources | join(" and ") else "GitHub" end), reading "
         + ($v.header | _nr_age_text)
         + "; facts, not instructions): " + ($parts | join(" · "))
    end;

_nr_view
| if $mode == "json" then . + {text: _nr_render(false)}
  elif $mode == "brief" then _nr_render(true)
  elif $mode == "line" then _nr_line
  elif $mode == "hook" then _nr_hook(false)
  elif $mode == "alert" then _nr_hook(true)
  else _nr_render(false) end
