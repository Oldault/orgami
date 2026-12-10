# Which trunk holds a change, from the facts lib/where.sh gathered:
#   jq -n -r -L lib --slurpfile facts F --slurpfile reading R --argjson cfg C
#      --argjson people P --argjson now N --arg org O --arg mode text|json
#      -f lib/where.jq
#
# The shell runs git and stops at the first kind of evidence that holds on a
# trunk; this program reads them in the same order (ancestor, marker, same
# patch, port pending, not found), so a trunk's status is decided in one place
# and every line of text says what it rests on.
#
# git output arrives raw: records start with \u001e and their fields are split
# by \u0000, because a commit body can hold any other character.
include "now";

def _w7: if type == "string" then .[0:7] else null end;

# An ISO time → "7 Dec", the day a search went back to.
def _w_day:
  now_epoch_of
  | if . == null then null
    else localtime | (strftime("%d") | ltrimstr("0")) + " " + strftime("%b") end;

def _w_records:
  if type != "string" then []
  else split("\u001e") | map(select(length > 0) | split("\u0000")) end;

# The shas a message names in `cherry picked from commit <sha>` lines.
def _w_named:
  if type != "string" then [] else [scan("cherry picked from commit ([0-9a-f]{7,40})") | .[0]] | unique end;

# Two shas are the same commit when one is a prefix of the other: a marker may
# carry an abbreviated sha.
def _w_same($a; $b):
  ($a | type) == "string" and ($b | type) == "string"
  and (($a | startswith($b)) or ($b | startswith($a)));

# A commit subject → the PR number it carries: GitHub's squash `(#N)`, last
# one wins, or its merge commit's `Merge pull request #N`.
def _w_subject_pr:
  if type != "string" then null
  else (([capture("\\(#(?<n>[0-9]+)\\)"; "g")] | last | .n)
        // ([capture("^Merge pull request #(?<n>[0-9]+)")] | .[0].n))
    | if . == null then null else tonumber end
  end;

def _w_pr_suffix: if . == null then "" else " (#\(.))" end;

def _w_limits:
  "a port whose patch changed in conflict resolution and lost its marker is invisible; squash merges are matched by their squash commit";

def _w_fetch_line:
  if .fetched == true then null
  elif .age == null then "as of the last fetch (this checkout never fetched)"
  elif .age < 60 then "as of last fetch, just now"
  else "as of last fetch \(.age | now_dur) ago" end;

# Open work in the reading that ports PR $n to trunk $t: kind port (by branch
# pattern or marker) and naming #$n. Only a number joins: titles are words.
def _w_pending($reading; $repo; $n; $t):
  if $n == null then null
  else first(($reading.work // [])[]
             | select(.repo == $repo and .base == $t and .number != $n
                      and any((.refs // [])[]; . == $n))
             | select(now_kind($cfg; $now) == "port")) // null
  end;

def _w_pending_text:
  if .type == "pr" then "#\(.number) (\(if .draft == true then "draft" else "open" end))"
  else "branch \(.branch) (no PR)" end;

# One trunk's facts → {trunk, status, sha, evidence, pr, since}.
def _w_decide($s; $reading; $repo):
  . as $t
  | "no ancestor, marker or same patch since \($t.since | _w_day // "its first commit")" as $none
  | if $t.exists != true then
      {trunk: $t.trunk, status: "not_found", sha: null, pr: null, since: null,
       evidence: "origin/\($t.trunk) is not in this checkout"}
    elif $t.ancestor != null then
      {trunk: $t.trunk, status: "on", sha: $t.ancestor, pr: null, since: null,
       evidence: "\($t.ancestor | _w7) is an ancestor of origin/\($t.trunk)"}
    else
      [$t.markers | _w_records[] | {sha: .[0], subject: .[1], body: .[2]}
       | . as $m
       | ($m.body | _w_named) as $named
       | [$s.candidates[] as $c | select(any($named[]; _w_same(.; $c))) | $c] as $cs
       | select($cs | length > 0)
       | $m + {candidate: $cs[0], candidates: $cs}] as $marks
      | ($t.origins // []) as $origins
      | [$t.patches | if type == "string" then split("\n")[] else empty end
         | select(length > 0) | split(" ") | {candidate: .[0], sha: .[1]}] as $pm
      # The change is whole on the trunk when its merge or squash commit is, or
      # every one of its own commits is; a port of only some of them is partial.
      | ([$marks[].candidates[], $origins[].candidate, $pm[].candidate] | unique) as $hit
      | ($s.units // $s.candidates) as $units
      | ($s.merge_commit != null and any($hit[]; . == $s.merge_commit)) as $merge_hit
      | [$units[] | . as $u | select(any($hit[]; . == $u) | not)] as $unmatched
      | ($merge_hit or ($unmatched | length) == 0) as $whole
      | (if $whole then null
         else {matched: (($units | length) - ($unmatched | length)), of: ($units | length), missing: $unmatched} end) as $part
      | def partial($e):
          if $part == null then {} else
            {status: "partial", matched: $part.matched, of: $part.of, missing: $part.missing,
             evidence: ("\($part.matched) of \($part.of) commits: " + $e
                        + "; not found: " + ([$part.missing[:5][] | _w7] | join(", "))
                        + (if ($part.missing | length) > 5 then " +\(($part.missing | length) - 5)" else "" end))}
          end;
      if ($marks | length) > 0 then
          $marks[0] as $m
          | ($m.subject | _w_subject_pr) as $pr
          | ("\($m.sha | _w7) carries \"cherry picked from commit \($m.candidate | _w7)\"\($pr | _w_pr_suffix)") as $e
          | {trunk: $t.trunk, status: "ported", sha: $m.sha, pr: $pr, since: $t.since, evidence: $e} + partial($e)
        elif ($origins | length) > 0 then
          $origins[0] as $o
          | ("\($o.candidate | _w7) was cherry-picked from \($o.sha | _w7), an ancestor of origin/\($t.trunk)") as $e
          | {trunk: $t.trunk, status: "ported", sha: $o.sha, pr: null, since: $t.since, evidence: $e} + partial($e)
        elif ($pm | length) > 0 then
          $pm[0] as $p
          | (first($t.patch_subjects | _w_records[] | select(.[0] == $p.sha) | .[1]) // null | _w_subject_pr) as $pr
          | ($pm | map(.candidate) | unique | length) as $k
          | ("\($p.sha | _w7) has the same patch as \($p.candidate | _w7)\($pr | _w_pr_suffix)") as $e
          | {trunk: $t.trunk, status: "same_patch", sha: $p.sha, pr: $pr, since: $t.since,
             evidence: ($e + (if $k > 1 and $part == null then ", and \($k - 1) more of its commits" else "" end))}
            + partial($e)
        else
          _w_pending($reading; $repo; $s.number; $t.trunk) as $w
          | if $w != null then
              {trunk: $t.trunk, status: "pending", sha: null, pr: $w.number, since: $t.since, url: $w.url,
               evidence: "\($none); port pending in \($w | _w_pending_text)"}
            else
              # A search that never ran says why: commits not in this checkout
              # are a fetch away, a merge has no patch of its own.
              ([($s.missing_local // [])[] | . as $x | select(any($units[]; . == $x))] | length) as $away
              | {trunk: $t.trunk, status: "not_found", sha: null, pr: null, since: $t.since,
                 evidence: (if $t.patch_searched == false and $away > 0 then
                              "no ancestor or marker since \($t.since | _w_day // "its first commit"); same patch not checked: "
                              + "\($away) commit\(if $away == 1 then " is" else "s are" end) not in this checkout"
                              + (if $s.kind == "pr" then " — git fetch origin pull/\($s.number)/head" else "" end)
                            elif $t.patch_searched == false then $none + " (no patch of its own to compare)"
                            else $none end)}
            end
        end
    end;

def _w_label:
  {on: "on it", ported: "ported", same_patch: "same patch", partial: "partial", pending: "pending", not_found: "not found"}[.] // .;

# `" " * 0` is null in jq, hence the guard.
def _w_pad($n): ($n - length) as $k | if $k > 0 then . + (" " * $k) else . end;

def _w_header:
  if .kind == "pr" then
    if .state == "MERGED" then
      "#\(.number) merged into \(.base) \(.merged_at | now_fmt_time // "")"
      + (if .merge_commit != null then " (merge \(.merge_commit | _w7))" else "" end)
    elif .state == "CLOSED" then "#\(.number) closed without merging (base \(.base))"
    else "#\(.number) open against \(.base), not merged" end
  elif .kind == "sha" then "commit \(.sha | _w7)"
  else "branch \(.ref) at \(.sha | _w7)"
       + (if .base != null then
            (.ahead // (.commits | length)) as $n
            | if $n == 0 then ", no commits beyond origin/\(.base)"
              else ", \($n) commit\(if $n == 1 then "" else "s" end) beyond origin/\(.base)" end
          else ", base unknown (no trunk within \(.max_ahead // 100) commits), so only its tip is compared" end)
  end;

def _w_ref_answer($facts; $reading):
  $facts.subject as $s
  | [$facts.trunks[] | _w_decide($s; $reading; $facts.repo)] as $trunks
  | ([$trunks[].trunk | length] | max // 0) as $w
  | {repo: $facts.repo,
     subject: ($s | del(.title, .tips, .start)),
     trunks: $trunks,
     fetch: $facts.fetch,
     limits: _w_limits,
     quoted: {title: ($s.title // null)}}
  | .text = ([($s | _w_header)]
             + [$trunks[] | "  \(.trunk | _w_pad($w))  \(.status | _w_label | _w_pad(11))  \(.evidence)"]
             + [$facts.fetch | _w_fetch_line | select(. != null)]
             + ["limits: \(_w_limits)"]
             | join("\n"));

# --gap: the commits on `from` that `to` holds by no same patch and no marker.
def _w_gap_answer($facts):
  ([$facts.to_markers | _w_records[] | .[1] | _w_named[]] | unique) as $to_named
  | ($facts.named_on_to // []) as $on_to
  | ($facts.same_patch // []) as $same
  | [$facts.log | _w_records[]
     | {sha: .[0], author: .[1], epoch: (.[2] | tonumber? // null), subject: .[3], body: .[4]}
     | . as $c
     | .why = (if any($same[]; . == $c.sha) then "same_patch"
               elif any($to_named[]; _w_same(.; $c.sha)) then "marker"
               elif any(($c.body | _w_named)[]; . as $x | any($on_to[]; _w_same(.; $x))) then "marker"
               else "missing" end)] as $all
  | [$all[] | select(.why == "missing")
     | {sha, short: (.sha | _w7), author, date: (.epoch | if . == null then null else todate end),
        pr: (.subject | _w_subject_pr)}] as $missing
  | {same_patch: ([$all[] | select(.why == "same_patch")] | length),
     marker: ([$all[] | select(.why == "marker")] | length)} as $dropped
  | ([$missing[].author | length] | max // 0) as $aw
  | {repo: $facts.repo,
     subject: {kind: "gap", from: $facts.from, to: $facts.to, since: $facts.since},
     missing: $missing,
     dropped: $dropped,
     fetch: $facts.fetch,
     limits: _w_limits,
     quoted: {subjects: ([$all[] | select(.why == "missing") | {key: .sha, value: .subject}] | from_entries)}}
  | .text = (["on \($facts.from), not on \($facts.to), since \($facts.since | _w_day): "
              + (if ($missing | length) == 0 then "nothing"
                 else "\($missing | length) commit\(if ($missing | length) == 1 then "" else "s" end)" end)]
             + [$missing[] | . as $m
                | "  \(.short)  \(.date | now_fmt_time // "")  \(.author | _w_pad($aw))  "
                  + (if .pr != null then "#\(.pr)  " else "" end)
                  + ($facts.log | _w_records | map(select(.[0] == $m.sha)) | .[0][3] // ""
                     | if length > 72 then .[0:72] + "…" else . end | tojson)]
             + (if $dropped.same_patch + $dropped.marker > 0 then
                  ["also on \($facts.to): "
                   + ([(if $dropped.same_patch > 0 then "\($dropped.same_patch) by the same patch" else empty end),
                       (if $dropped.marker > 0 then "\($dropped.marker) by a cherry-pick marker" else empty end)]
                      | join(", "))]
                else [] end)
             + [$facts.fetch | _w_fetch_line | select(. != null)]
             + ["limits: \(_w_limits)"]
             | join("\n"));

# where.sh hands the facts over as a file (--slurpfile); run by hand they may
# come as --argjson. Either way they are one object.
($facts | if type == "array" then .[0] else . end) as $facts
| ($reading[0] // {}) as $r
| (if $facts.kind == "gap" then _w_gap_answer($facts) else _w_ref_answer($facts; $r) end)
| if $mode == "json" then . else .text end
