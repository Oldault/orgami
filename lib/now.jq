# What is in flight, computed from one reading (cache/now/now.json) and the
# config. A module: defs only, included by now_text.jq, near.jq and where.jq,
# run with `jq -L lib`.
#
# Kinds and zones are never stored in the reading. They are computed here every
# time, so a config change (a new zone, a promotion pattern) needs no refresh.
#
# Every def that reads time takes $now, the caller's `now_epoch`, so a fixture
# never ages. Nothing here may call jq's own `now`.

# --- config --------------------------------------------------------------------

# The defaults are generic on purpose. A team's own trunks, hot registries,
# people and label words come from its team file (`now --setup --from`), never
# from code: a default that fits one team is a wrong answer for the next.
def now_defaults:
  {repos: [],
   trunks: ["main", "master", "staging", "develop", "dev"],
   window_hours: 48,
   max_age_minutes: 10,
   max_branches: 30,
   max_ahead: 100,
   idle_days: 7,
   zones: [],
   zone_from_branch: "^(?:feat|feature|fix|chore|refactor|support|port/[^/]+)/([^/]+)/",
   hot: ["*.gen.*", "*.generated.*", "package-lock.json", "pnpm-lock.yaml", "yarn.lock"],
   kinds: {promotion: ["^release/"], port: ["^port/", "^backport/"]},
   trunk_checks: [],
   deploy_checks: [],
   aliases: {},
   people: [],
   labels: {none: "none", branch: "branch", registries: "registries", reading: "reading"},
   checkouts: {},
   me: null};

# A null in the company config means "not set", so it must not erase a default:
# `*` would copy the null over it.
def _now_drop_nulls:
  if type == "object" then with_entries(select(.value != null) | .value |= _now_drop_nulls)
  else . end;

# An empty trunk list is never meant: with no trunk every PR's base is a
# feature branch, so everything would read as a stack and nothing as a peer.
def now_cfg($c):
  now_defaults * (if ($c | type) == "object" then $c | _now_drop_nulls else {} end)
  | if (.trunks | type) == "array" and (.trunks | length) > 0 then . else .trunks = now_defaults.trunks end;

# --- time ----------------------------------------------------------------------

# A branch whose compare failed has no file list: its files were not read,
# which is not the same as touching none. Said wherever "nothing found" or a
# count of work in flight could otherwise be taken for the whole picture.
def _now_unread_files($n):
  "\(if $n == 1 then "1 branch's" else "\($n) branches'" end) files not read this time";

# An epoch, or GitHub's ISO time (with or without fractional seconds or an
# offset), as epoch seconds. jq before 1.7 reads only the bare `...Z` form.
def now_epoch_of:
  if type == "number" then .
  elif type == "string" then
    ([capture("(?<sign>[+-])(?<h>[0-9]{2}):(?<m>[0-9]{2})$")] | .[0]) as $off
    | (if $off == null then 0
       else ($off.h | tonumber) * 3600 + ($off.m | tonumber) * 60
            | if $off.sign == "+" then . else -. end end) as $shift
    | (sub("\\.[0-9]+"; "") | sub("[+-][0-9]{2}:[0-9]{2}$"; "Z")) as $iso
    | (try ($iso | fromdateiso8601) catch null) as $e
    | if $e == null then null else $e - $shift end
  else null end;

# Seconds as the short duration every view prints.
def now_dur:
  if . == null then null
  elif . < 60 then "just now"
  elif . < 3600 then "\(. / 60 | floor) min"
  elif . < 86400 then "\(. / 3600 | floor) h"
  else "\(. / 86400 | floor) d" end;

# An epoch (or ISO time) → how long ago, relative to $now. A time in the future
# (a clock ahead of ours) reads as just now rather than a negative age.
def now_age($now):
  now_epoch_of
  | if . == null then null
    else ($now - .) | if . < 0 then 0 else . end | now_dur end;

# An epoch (or ISO time) → "7 Dec 16:02" in the local zone. The day is cut of
# its leading zero by hand: `%-d` is a glibc extension.
def now_fmt_time:
  now_epoch_of
  | if . == null then null
    else localtime | (strftime("%d") | ltrimstr("0")) + " " + strftime("%b %H:%M") end;

# --- paths -----------------------------------------------------------------------

# A glob as an anchored regex: `**/` any directories, `**` anything, `*` and `?`
# never cross a slash.
def _now_glob_re:
  split("**/")
  | map(split("**")
        | map(gsub("(?<c>[.+^$(){}|\\[\\]\\\\])"; "\\\(.c)")
              | gsub("\\*"; "[^/]*") | gsub("\\?"; "[^/]"))
        | join(".*"))
  | "^" + join("(?:.*/)?") + "$";

# A path → whether it matches $pat. A pattern with no slash matches the
# basename, as in .gitignore, so `yarn.lock` is hot in every workspace. A
# pattern ending in a slash is a directory and matches everything under it.
def now_glob($pat):
  ($pat | ltrimstr("/") | if endswith("/") then . + "**" else . end) as $p
  | if $p | contains("/") then test($p | _now_glob_re)
    else split("/") | last | test($p | _now_glob_re) end;

# A path → hot, by a configured pattern or by the computed hot set ($hot, the
# repo's paths from the reading). A hot file is a registry many people touch:
# sharing it says nothing about two pieces of work meeting.
def now_is_hot($cfg; $hot):
  . as $path
  | any(($cfg.hot // [])[]; . as $p | $path | now_glob($p))
    or any(($hot // [])[]; . == $path);

# Is the path at or under $dir (a zone path or a workspace dir)?
def _now_under($dir):
  ($dir | rtrimstr("/")) as $d
  | $d != "" and $d != "." and (. == $d or startswith($d + "/"));

# The workspace dirs of $repo. Takes {repo: [dir | {dir}]} or map/repos.json
# as it is ([{name, workspaces: [{dir}]}]), so a caller passes whichever it has.
def _now_ws_dirs($workspaces; $repo):
  if ($workspaces | type) == "object" then [($workspaces[$repo] // [])[] | if type == "object" then .dir else . end]
  elif ($workspaces | type) == "array" then [$workspaces[] | select(.name == $repo) | (.workspaces // [])[] | if type == "object" then .dir else . end]
  else [] end
  | map(select(type == "string"));

# A path → {zone, from}. First match wins: a configured zone, the longest
# workspace dir, the first two directories, (root) for a file at the top.
def _now_zone_from($cfg; $workspaces; $repo):
  . as $path
  | (first(($cfg.zones // [])[] | select(any((.paths // [])[]; . as $z | $path | _now_under($z))) | .name) // null) as $named
  | if $named != null then {zone: $named, from: "zones"}
    else ([_now_ws_dirs($workspaces; $repo)[] | select(. as $d | $path | _now_under($d)) | rtrimstr("/")]
          | sort_by(length) | last) as $ws
    | if $ws != null then {zone: $ws, from: "workspace"}
      else (split("/") | .[:-1]) as $dirs
      | if ($dirs | length) == 0 then {zone: "(root)", from: "root"} else {zone: ($dirs[:2] | join("/")), from: "default"} end
      end
    end;

def now_path_zone($cfg; $workspaces; $repo): _now_zone_from($cfg; $workspaces; $repo).zone;

# A path → the zone near compares: a workspace or the two-directory default,
# taken two directories deeper where the file sits deeper. On a monorepo the
# workspace is a whole app, and "someone else is in the same app" says
# nothing. Only directories count, never the file's name, so a small package
# whose files sit side by side stays one zone. A configured zone is the
# team's own word for an area and is never cut finer.
def now_fine_zone($cfg; $workspaces; $repo):
  . as $path
  | _now_zone_from($cfg; $workspaces; $repo) as $z
  | if $z.from == "workspace" or $z.from == "default" then
      ($z.zone | split("/") | length) as $n
      | ([$z.zone] + ($path | split("/") | .[:-1] | .[$n:($n + 2)])) | join("/")
    else $z.zone end;

# --- people and branches ---------------------------------------------------------

# A login → the display name the people map gives it, else the login. Logins
# compare without case, as GitHub does.
def now_display($people):
  . as $l
  | if $l == null then "unknown"
    elif ($people | type) == "object" then ($people[$l] // $l)
    else (first((if ($people | type) == "array" then $people[] else empty end)
               | select(type == "object" and (.login // "" | ascii_downcase) == ($l | ascii_downcase) and .name != null)
               | .name) // $l)
    end;

# A branch name → its zone, from capture group 1 of zone_from_branch, or null.
# The branch name is the evidence, which is why it outranks the paths.
def now_branch_zone($cfg):
  if type != "string" then null
  else (try ([match($cfg.zone_from_branch // "").captures[0].string] | .[0]) catch null) end;

def _now_matches_any($res):
  . as $s | type == "string" and any(($res // [])[]; . as $r | $s | try test($r) catch false);

def _now_is_trunk($cfg): . as $b | any(($cfg.trunks // [])[]; . == $b);

# A work item → promotion, port, stack, idle or peer, first match wins (§4.3).
def now_kind($cfg; $now):
  ((.updated // .pushed_at) | now_epoch_of) as $u
  | if (.branch | _now_is_trunk($cfg)) or (.branch | _now_matches_any($cfg.kinds.promotion)) then "promotion"
    elif (.branch | _now_matches_any($cfg.kinds.port)) or .port_marker == true then "port"
    elif .base != null and (.base | _now_is_trunk($cfg) | not) then "stack"
    elif $u != null and ($now - $u) > (($cfg.idle_days // 7) * 86400) then "idle"
    else "peer" end;

# --- stacks ------------------------------------------------------------------------

# Upward: the item whose head is my base, then its base, until a trunk. A trunk
# ends the chain, or a promotion PR (head staging) would join every stack.
def _now_up($trunks; $work; $repo; $base; $seen):
  if $base == null or any($trunks[]; . == $base) or any($seen[]; . == $base) then empty
  else first($work[] | select(.repo == $repo and .branch == $base)) as $it
    | $it, _now_up($trunks; $work; $repo; $it.base; $seen + [$base])
  end;

# Downward: everything based on a branch in $heads, recursively.
def _now_down($trunks; $work; $repo; $heads; $seen):
  [$work[] | select(.repo == $repo and (.base as $b | any($heads[]; . == $b))
                    and (.branch as $h | any($seen[]; . == $h) or any($trunks[]; . == $h) | not))] as $next
  | if ($next | length) == 0 then empty
    else $next[], _now_down($trunks; $work; $repo; [$next[].branch]; $seen + [$next[].branch]) end;

# The items in $branch's stack, both directions, the branch's own item left out.
# The input is the cfg (its trunks end a chain); anything else uses the default
# trunks. $base is the branch's base when the caller knows it (near reads it from
# local git, for a branch with no PR yet); null looks it up in $work.
def now_stack($work; $repo; $branch; $base):
  (if type == "object" and has("trunks") then .trunks else now_defaults.trunks end) as $trunks
  | if $branch == null or any($trunks[]; . == $branch) then []
    else (if $base != null then $base
          else (first($work[] | select(.repo == $repo and .branch == $branch) | .base) // null) end) as $b
    | [_now_up($trunks; $work; $repo; $b; [$branch]),
       _now_down($trunks; $work; $repo; [$branch]; [$branch])]
    | unique_by(.id)
    end;
def now_stack($work; $repo; $branch): now_stack($work; $repo; $branch; null);

# --- declarations (phase 2 data, joined here) --------------------------------------------

# A URL → {repo, number} only when it is a pull request of $org in one of
# $repos. Anything else joins nothing: a pattern that reads the shape alone
# would link an organization nobody has read.
def now_parse_pr_url($org; $repos):
  if type != "string" then null
  else ([capture("^https://github\\.com/(?<o>[A-Za-z0-9-]+)/(?<r>[A-Za-z0-9._-]+)/pull/(?<n>[1-9][0-9]{0,9})(?:/(?:files|commits|checks)?)?(?:[?#][^\\s]*)?$")] | .[0]) as $m
    | if $m == null or $org == null then null
      elif ($m.o | ascii_downcase) != ($org | ascii_downcase) then null
      else (first(($repos // [])[] | select(type == "string" and ascii_downcase == ($m.r | ascii_downcase))) // null) as $r
        | if $r == null then null else {repo: $r, number: ($m.n | tonumber)} end
      end
  end;

# A Slack permalink compared without its query (thread_ts, cid) or anchor.
def _now_link_key:
  if type == "string" then split("?")[0] | split("#")[0] | rtrimstr("/") else null end;

def now_decl_epoch:
  (.epoch | now_epoch_of)
  // (.ts | if type == "string" then (tonumber? // null) elif type == "number" then . else null end)
  // (.date | now_epoch_of)
  // (.quoted.date | now_epoch_of)
  // 0;

# A reading → the same, each work item gaining `declarations` (ids), each
# declaration `joined` (work ids), and `unmatched_declarations` newest first.
# A declaration joins work three ways (§7): the PR body links its permalink; it
# names the PR by a URL parsed strictly; it names the branch.
def now_join_declarations($org; $repos):
  (.work // []) as $work
  | [(.declarations // [])[] | . as $d
     | ((.url // .permalink) | _now_link_key) as $link
     | [(.prs // [])[]
        | if type == "string" then now_parse_pr_url($org; $repos)
          elif type == "object" then {repo: .repo, number: (.number | if type == "string" then (tonumber? // null) else . end)}
          else null end
        | select(. != null and .number != null)] as $prs
     | [(.branches // [])[]
        | if type == "string" then {repo: $d.repo, branch: .}
          elif type == "object" then {repo: (.repo // $d.repo), branch: (.branch // .name)}
          else empty end
        | select(.branch != null)] as $brs
     | . + {joined: [$work[] | . as $w
                     | select(($link != null and any((.slack_links // [])[]; _now_link_key == $link))
                              or ($w.type == "pr" and any($prs[]; .repo == $w.repo and .number == $w.number))
                              or any($brs[]; .branch == $w.branch and (.repo == null or .repo == $w.repo)))
                     | .id]}] as $decls
  | .declarations = $decls
  | .work = [$work[] | .id as $id
             | .declarations = [$decls[] | select(any(.joined[]; . == $id)) | (.id // .url)]]
  | .unmatched_declarations = ([$decls[] | select(.joined | length == 0)] | sort_by(now_decl_epoch) | reverse);

# --- the view ----------------------------------------------------------------------------

def _now_plural($n; $one; $many): "\($n) \(if $n == 1 then $one else $many end)";

def _now_ref($multi):
  if .type == "pr" then (if $multi then "\(.repo)#\(.number)" else "#\(.number)" end)
  else (if $multi then "\(.repo) \(.branch)" else .branch end) end;

# One work item as the view shows it: kind, zone and age computed, the files
# that count (not hot) set apart. People's words stay in `quoted`.
def _now_item($cfg; $people; $workspaces; $now; $hot):
  . as $w
  | ($hot[$w.repo] // []) as $h
  | [(.files // [])[] | select(now_is_hot($cfg; $h) | not)] as $cold
  | (.branch | now_branch_zone($cfg)) as $bz
  | (if $bz != null then {zone: $bz, zone_from: "branch", extra_zones: []}
     else ((if ($cold | length) > 0 then $cold else (.files // []) end)
           | map(now_path_zone($cfg; $workspaces; $w.repo))
           | group_by(.) | map({z: .[0], n: length}) | sort_by(-.n, .z)) as $zs
       | if ($zs | length) == 0 then {zone: "(no files)", zone_from: "none", extra_zones: []}
         else {zone: $zs[0].z, zone_from: "path", extra_zones: [$zs[1:][].z]} end
     end) as $z
  | ((.updated // .pushed_at) | now_epoch_of) as $u
  | {id, type, repo, number, url, branch, base,
     author, author_name: (.author | now_display($people)),
     draft: (.draft == true), unrelated: (.unrelated == true),
     kind: now_kind($cfg; $now),
     updated_epoch: $u, age: ($u | if . == null then null else now_age($now) end),
     files: (.files // []), cold_files: $cold,
     files_total: (.files_total // (.files // [] | length)),
     files_truncated: (.files_truncated == true),
     files_unread: (.compare_error == true),
     declarations: (.declarations // []),
     quoted: .quoted}
    + $z;

def _now_order:
  sort_by(if .type == "pr" then 0 else 1 end,
          if .type == "pr" then (.number // 0) else -(.updated_epoch // 0) end);

# Two peer items meet when they aim at the same base and share a file that is
# not hot. Built from a path index, not by comparing every pair.
def _now_overlaps($peers):
  [$peers[] | select(.base != null) | . as $i | $i.cold_files[]
   | {k: "\($i.repo)\t\($i.base)\t\(.)", id: $i.id, order: $i.order, path: .}]
  | group_by(.k)
  | map(select(length > 1) | sort_by(.order) | . as $g
        | range(0; length) as $x | range($x + 1; $g | length) as $y
        | {a: $g[$x].id, b: $g[$y].id, path: $g[$x].path})
  | group_by(.a, .b)
  | map({a: .[0].a, b: .[0].b, files: (map(.path) | unique)});

# The `now --json` object (§1, §3.6). Input: the reading.
#   $cfg        now_cfg(.now)
#   $people     [{login, name}], configured people and any learned ones
#   $workspaces {repo: [dir]} or map/repos.json, or null
#   $now        epoch seconds
#   $me         the caller's login, or null
#   $filters    {repo, zone, mine, here, branch}; here + branch leave the
#               caller's own branch out, and its stack counts as theirs
def now_view($cfg; $people; $workspaces; $now; $me; $filters):
  ($filters // {}) as $f
  | . as $raw
  | (($cfg.repos // []) + [($raw.work // [])[].repo] | map(select(. != null)) | unique) as $known
  | (now_join_declarations($raw.org; $known)) as $r
  | ([$r.work[] | select($f.repo == null or .repo == $f.repo)]) as $inrepo
  | ([$inrepo[] | select(($f.here != null and $f.branch != null and .repo == $f.here and .branch == $f.branch) | not)]) as $work
  | ([$inrepo[] | .repo] | unique | length > 1) as $multi
  | ([$work[] | _now_item($cfg; $people; $workspaces; $now; ($r.hot // {}))]
     | _now_order | to_entries | map(.value + {order: .key})) as $items
  | ((if $me == null then [] else [$items[] | select((.author // "" | ascii_downcase) == ($me | ascii_downcase))] end)
     | map({repo, branch, base: null})
     + (if $f.here != null and $f.branch != null then [{repo: $f.here, branch: $f.branch, base: null}] else [] end)) as $roots
  | ([$roots[] | .branch as $b | .repo as $rp
      | ([$items[] | select(.repo == $rp and .branch == $b) | .id]
         + [($cfg | now_stack($inrepo; $rp; $b))[] | .id])[]] | unique) as $mine
  | ([$items[] | select(.kind == "peer")]) as $peers
  | _now_overlaps($peers) as $ov
  | ($items | map(.id as $id
        | . + {mine: any($mine[]; . == $id),
               same_files: [$ov[] | select(.a == $id or .b == $id)
                            | (if .a == $id then .b else .a end) as $o
                            | ($items[] | select(.id == $o)) as $p
                            | {id: $o, ref: ($p | _now_ref($multi)), number: $p.number, branch: $p.branch,
                               order: $p.order, files}]})) as $items
  | ($items | map(select(($f.mine != true or .mine)
                         and ($f.zone == null or .zone == $f.zone or any(.extra_zones[]; . == $f.zone))))) as $shown
  | ([$shown[] | select(.kind == "peer")]) as $speers
  | ([$speers[] | .zone] | unique) as $zones
  | ([$zones[] as $z
      | [$speers[] | select(.zone == $z)] as $g
      | {zone: $z,
         work: ($g | map(. + {ref: _now_ref($multi)})),
         overlaps: [$ov[] | select(.a as $a | .b as $b | any($g[]; .id == $a or .id == $b))]}]
     | sort_by(-(.work | length), (.zone | startswith("(")), .zone)) as $groups
  | def other($k): [$shown[] | select(.kind == $k)
                    | {id, repo, number, branch, base, author, author_name, age, url, ref: _now_ref($multi)}];
  ((if $f.repo != null then [$f.repo] else ($known + [($r.trunks // [])[].repo] | map(select(. != null)) | unique) end)) as $repos
  | ($r.generated_epoch // ($r.generated | now_epoch_of)) as $gen
  # A source that failed this time was not read, which is not the same as
  # finding nothing: its counts are null, never a firm 0, and it does not
  # count towards where the reading came from.
  | ($r.errors // []) as $errs
  | ($r.sources.prs.ok == false or any($errs[]; .source == "prs")) as $prs_unread
  # A repository the PR search was refused for is unread on its own.
  | def pr_unread($rp): $prs_unread or any($errs[]; .source == "prs \($rp)");
    def br_unread($rp): any($errs[]; .source == "branches \($rp)");
    def ci_unread($rp): any($errs[]; .source == "ci \($rp)");
    (($r.sources.prs != null and ($prs_unread | not))
     or $r.sources.branches.ok == true or $r.sources.ci.ok == true
     or any($repos[]; (br_unread(.) | not) or (ci_unread(.) | not))
        and ($r.sources.branches != null or $r.sources.ci != null)) as $github
  | (if $gen == null then null else ($now - $gen | if . < 0 then 0 else . end) end) as $agesec
  | {header: {company: $r.company, org: $r.org, generated: $r.generated, generated_epoch: $gen,
              age_seconds: $agesec, age: ($agesec | now_dur),
              stale: ($agesec != null and $agesec > (($cfg.max_age_minutes // 10) * 60)),
              max_age_minutes: ($cfg.max_age_minutes // 10),
              idle_days: ($cfg.idle_days // 7),
              files_unread: ([$items[] | select(.files_unread)] | length),
              window: {since: $r.window.since, since_text: ($r.window.since | now_fmt_time), hours: $r.window.hours},
              sources: [if $github then "GitHub" else empty end,
                        if $r.sources.slack.ok == true then "Slack" else empty end],
              repos: [$repos[] as $rp
                      | {repo: $rp,
                         prs: (if pr_unread($rp) then null
                               else [$inrepo[] | select(.repo == $rp and .type == "pr")] | length end),
                         branches: (if br_unread($rp) then null
                                    else [$inrepo[] | select(.repo == $rp and .type == "branch")] | length end)}],
              filters: {repo: $f.repo, zone: $f.zone, mine: ($f.mine == true)},
              multi_repo: $multi},
     trunks: [($r.trunks // [])[] | select($f.repo == null or .repo == $f.repo)
              | . + {merged_by_name: (if .first_red.merged_by != null then .first_red.merged_by | now_display($people) else null end)}],
     groups: $groups,
     others: {promotions: other("promotion"), ports: other("port"), stacks: other("stack"), idle: other("idle")},
     unmatched_declarations: ($r.unmatched_declarations // []),
     errors: ($r.errors // []),
     limits: (["Work that was never pushed is not visible."]
              + (([$items[] | select(.files_unread)] | length) as $n
                 | if $n > 0 then ["\(_now_unread_files($n)): the compare failed, so work on those files is not listed."] else [] end)
              + (if $r.sources.prs.truncated == true then ["The open-PR search matched more than GitHub returns; some open PRs are missing."] else [] end)
              + (if $r.sources.branches.truncated == true then ["The push history read was cut at its page cap; older pushes in the window are missing."] else [] end)
              + (($r.sources.branches.skipped // 0) as $s
                 | if $s > 0 then ["\(_now_plural($s; "branch was"; "branches were")) not compared ("
                                   + (if $r.sources.branches.out_of_time == true then "the time ran out before every branch was compared"
                                      else "max_branches \($cfg.max_branches // 30)" end) + ")."]
                   elif $r.sources.branches.out_of_time == true then ["The time ran out before every branch was compared."]
                   else [] end)
              # A Slack read reused from an earlier refresh (one read per two
              # minutes, or a Slack backoff) is old, not missing: say how old.
              + (($r.sources.slack // {}) as $sl
                 | if $sl.ok == true and ($sl.reused // false) != false and ($sl.read_epoch | type) == "number"
                   then ["Slack read \($now - $sl.read_epoch | if . < 0 then 0 else . end | now_dur) ago." | sub("just now ago"; "under a minute ago")]
                   else [] end)
              + (([$work[] | select(.files_truncated == true)] | length) as $t
                 | if $t == 1 then ["1 PR lists only its first 100 files."]
                   elif $t > 1 then ["\($t) PRs list only their first 100 files."] else [] end))};

# --- text --------------------------------------------------------------------------------

def _now_pad($n): . + (" " * ($n - length));

def _now_short: if type == "string" then .[0:7] else "?" end;

def _now_trunk_text($multi):
  ((.head.sha | _now_short)) as $h
  | (if (.failing // []) | length > 0 then " · failing: " + (.failing | map(tostring) | join(", ")) else "" end) as $failing
  | (if .state == "green" then "green at \($h)"
     elif .state == "running" then "running at \($h)"
     elif .state == "red" then
       (if .deploy == true then "deploy red at \((.first_red.sha // .head.sha) | _now_short)\($failing)"
        elif .last_green == null then "red for all \(.read // 0) first-parent commits read\($failing)"
        else "red: first red \(.first_red.sha | _now_short)"
             + (if .first_red.pr != null
                then " (#\(.first_red.pr)" + (if .merged_by_name != null then ", merged by \(.merged_by_name)" else "" end) + ")"
                else "" end)
             + " after last green \(.last_green.sha | _now_short)"
             + ((.unchecked_between // 0) as $u
                | if $u > 0 then ", \(_now_plural($u; "unchecked commit"; "unchecked commits")) between" else "" end)
             + $failing
             + (if .first_red.url != null then " · \(.first_red.url)" else "" end)
        end)
     elif .state == "no-ci" then "no CI reported on GitHub: none of the \(.read // 0) commits read carries a check or a status, so trunk health cannot be read"
     else "unknown at \($h): no settled check in the \(.read // 0) commits read" end)
  + ((.flips // 0) as $n | if $n >= 2 then " · changed state \($n) times in the last \(.read // 0) commits read" else "" end);

# The notes after an item's columns. Titles and bodies never appear: they are
# people's words, and a summary line is read as fact.
def _now_item_notes($group_ids):
  . as $i
  | [if .type == "branch" then "no PR" else empty end,
     if .unrelated then "compared against no trunk" else empty end,
     ((.extra_zones | length) as $n | if $n > 0 then "+\(_now_plural($n; "zone"; "zones"))" else empty end),
     ([.same_files[] | select(.order > $i.order or (.id as $o | any($group_ids[]; . == $o) | not))]
      | if length == 0 then empty
        else "same files as " + (map(.ref + ": " + ((.files | map(split("/") | last) | unique) as $b
                                                    | ($b[:3] | join(", ")) + (if ($b | length) > 3 then " +\(($b | length) - 3)" else "" end)))
                                 | join("; ")) end),
     if (.declarations | length) > 0 then "declared" else empty end]
  | join("  ");

def _now_files_text:
  if .files_unread then "files not read"
  elif .files_truncated then "first \(.files | length) of \(.files_total) files"
  else _now_plural(.files_total; "file"; "files") end;

def _now_columns:
  . as $rows
  | ([range(0; $rows[0] | length) as $c | [$rows[][$c] | length] | max]) as $w
  | $rows[] | [range(0; length) as $c | .[$c] | _now_pad($w[$c] + 2)] | join("") | sub(" +$"; "");

def _now_refs($xs; $cap):
  ($xs | map(.ref)) as $r
  | ($r[:$cap] | join(" ")) + (if ($r | length) > $cap then " +\(($r | length) - $cap)" else "" end);

# The view → the text of `orgami now`: its age and limits first, then trunks,
# then the work by zone, then one line for everything that is not a peer.
# Sections with nothing in them are left out.
def now_render_text:
  . as $v
  | ($v.header.multi_repo == true) as $multi
  | ($v.header.window.since_text) as $since
  | (if $since != null then "since \($since)" else "in the window" end) as $sincep
  # null is a count that was not read; any null makes the total unknown.
  | ([$v.header.repos[] | .prs] | if any(.[]; . == null) then null else add // 0 end) as $nprs
  | ([$v.header.repos[] | .branches] | if any(.[]; . == null) then null else add // 0 end) as $nbr
  | [($v.header.repos[]
      | "\(.repo): "
        + ([if .prs == null then "open PRs not read this time" else _now_plural(.prs; "open PR"; "open PRs") end,
            if .branches == null then "branches not read this time"
            else "\(_now_plural(.branches; "branch"; "branches")) pushed \($sincep) with no PR" end]
           | join(", "))),
     ("reading "
      + (if $v.header.age_seconds == null then "of unknown age"
         elif $v.header.age_seconds < 60 then "under a minute old"
         else "\($v.header.age) old" end)
      + (if $v.header.stale then " (older than \($v.header.max_age_minutes) min)" else "" end)
      + (if ($v.header.sources | length) > 0 then ", from \($v.header.sources | join(" and "))" else "" end)
      + ". " + ($v.limits | join(" "))),
     ($v.errors[] | "not read this time: \(.source // "?"): \(.message // "no reason given")"),
     "",
     (if ($v.trunks | length) > 0 then
        "trunks",
        (($v.trunks | map(if $multi then "\(.repo)/\(.branch)" else .branch end | length) | max) as $tw
         | $v.trunks[] | "  " + ((if $multi then "\(.repo)/\(.branch)" else .branch end) | _now_pad($tw + 2)) + _now_trunk_text($multi))
      else empty end),
     ($v.groups[]
      | [.work[].id] as $ids
      | ([.work[] | select(.same_files | length > 0)] | length) as $sh
      | "\(.zone)  (\(.work | length) in flight" + (if $sh > 0 then "; \($sh) share files" else "" end) + ")",
        ([.work[] | [ "  " + (if .type == "pr" then .ref + (if .draft then " draft" else "" end) else "branch" end),
                      .author_name, .branch, (.age // "?"), _now_files_text, _now_item_notes($ids)]]
         | _now_columns)),
     (if ($v.groups | length) == 0 and ([$v.others[][]] | length) == 0 then
        ([if $nprs != null then _now_plural($nprs; "open PR"; "open PRs") else empty end,
          if $nbr != null then "\(_now_plural($nbr; "branch"; "branches")) pushed \($sincep)" else empty end]
         | if length == 0 then "nothing found: neither open PRs nor branches were read this time"
           else "nothing found in " + join(" and ")
                + (if $nprs == null then "; open PRs not read this time"
                   elif $nbr == null then "; branches not read this time" else "" end) end
           + (if $v.header.files_unread > 0 then "; " + _now_unread_files($v.header.files_unread) else "" end))
        + ([if $v.header.filters.zone != null then "zone \($v.header.filters.zone)" else empty end,
            if $v.header.filters.mine then "mine" else empty end]
           | if length > 0 then " (filtered: \(join(", ")))" else "" end)
      else empty end),
     ([($v.others.promotions | length) as $n | if $n > 0 then
         _now_plural($n; "promotion"; "promotions") + " ("
         + ($v.others.promotions[:3] | map("\(.ref) \(.branch) → \(.base)") | join(", "))
         + (if $n > 3 then " +\($n - 3)" else "" end) + ")" else empty end,
       ($v.others.ports | length) as $n | if $n > 0 then
         _now_plural($n; "port"; "ports")
         + (($v.others.ports | map(.base) | unique) as $b | if ($b | length) == 1 and $b[0] != null then " to \($b[0])" else "" end)
       else empty end,
       ($v.others.stacks | length) as $n | if $n > 0 then "\($n) stacked on feature branches" else empty end,
       ($v.others.idle | length) as $n | if $n > 0 then
         "\($n) idle for over \(_now_plural($v.header.idle_days // 7; "day"; "days")) (\(_now_refs($v.others.idle; 8)))" else empty end]
      | if length > 0 then "also open: " + join(", ") else empty end),
     (if ($v.unmatched_declarations | length) > 0 then
        "declared, not matched to any work (quoted, newest first)",
        ($v.unmatched_declarations[]
         | "  \(.quoted.author // .author // "someone"), \((.quoted.date // .date // .epoch) | now_fmt_time // "undated"): "
           + ((.quoted.text // .text // "") | (split("\n")[0] // "") | if length > 120 then .[0:120] + "…" else . end | tojson)
           + (if (.url // .permalink) != null then "  \(.url // .permalink)" else "" end))
      else empty end)]
  | join("\n") | sub("\n+$"; "");
