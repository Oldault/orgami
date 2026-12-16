# One trunk's CI, from one response of lib/now_ci.graphql, as the trunk object
# of now.json:
#   {repo, branch, state (green | red | running | unknown | no-ci), deploy, head, first_red, last_green,
#    unchecked_between, failing, flips, read}
#
# Run as: jq --arg repo R --arg branch B --argjson trunk_checks '[…]'
#            --argjson deploy_checks '[…]' --argjson now "$(now_epoch)"
# Nothing here reads the clock; $now is taken so the call has the same shape as
# every other reading of the cache.

# Membership without IN, which jq 1.5 lacks and 1.6 spells differently.
def _ci_in($xs): . as $x | any($xs[]; . == $x);

# First occurrence wins and the order is kept: the first red's checks are named
# before the head's.
def _ci_uniq: reduce .[] as $x ([]; if any(.[]; . == $x) then . else . + [$x] end);

# A check name is not a path, so `*` crosses a slash here (`CI / deploy*`).
def _ci_glob_re:
  gsub("(?<c>[.+^$(){}|\\[\\]\\\\])"; "\\\(.c)") | gsub("\\*"; ".*") | gsub("\\?"; ".")
  | "^" + . + "$";
def _ci_glob_any($globs): . as $n | any($globs[]; . as $g | $n | test($g | _ci_glob_re));

def _ci_name: if .__typename == "StatusContext" then .context else .name end;

def _ci_failing:
  if .__typename == "StatusContext" then .state | _ci_in(["FAILURE", "ERROR"])
  else (.conclusion // "") | _ci_in(["FAILURE", "TIMED_OUT", "STARTUP_FAILURE", "ACTION_REQUIRED"]) end;

def _ci_pending:
  if .__typename == "StatusContext" then .state | _ci_in(["PENDING", "EXPECTED"])
  else .status != "COMPLETED" end;

def _ci_success:
  if .__typename == "StatusContext" then .state == "SUCCESS"
  else .conclusion == "SUCCESS" end;

# A skipped or neutral check never ran anything that could fail; a job skipped
# by its own `if:` sits beside successes on most green commits. A cancelled (or
# stale) one is a run that a newer push replaced: it proves nothing either way.
def _ci_inert: (.conclusion // "") | _ci_in(["SKIPPED", "NEUTRAL"]);

# One commit → {sha, url, date, state, failing, pr, pr_url, merged_by}.
# state: red | green | pending | superseded | unchecked.
def _ci_commit($checks):
  (.statusCheckRollup) as $r
  | (($r.contexts.nodes // []) | map(select(. != null))) as $all
  | (if ($checks | length) > 0 then $all | map(select(_ci_name | _ci_in($checks))) else $all end) as $ctx
  | ($ctx | map(select(_ci_failing) | _ci_name) | _ci_uniq) as $fail
  # A rollup that failed on a check past the 30 read: red, and says so. Only
  # when there were more than 30, since GitHub's rollup also fails on a
  # cancelled run, which is not a red.
  | ($r != null and ($checks | length) == 0 and ($fail | length) == 0
     and (($r.state // "") | _ci_in(["FAILURE", "ERROR"]))
     and (($r.contexts.totalCount // ($all | length)) > ($all | length))) as $beyond
  | {sha: .oid, url: .url, date: .committedDate,
     pr: (.associatedPullRequests.nodes[0].number // null),
     pr_url: (.associatedPullRequests.nodes[0].url // null),
     merged_by: (.associatedPullRequests.nodes[0].mergedBy.login // null),
     failing: (if $beyond then ["(beyond the first 30 checks)"] else $fail end),
     state: (if $r == null then "unchecked"
             elif ($fail | length) > 0 or $beyond then "red"
             elif ($ctx | length) == 0 then "unchecked"
             elif any($ctx[]; _ci_pending) then "pending"
             elif all($ctx[]; _ci_success or _ci_inert) and any($ctx[]; _ci_success) then "green"
             else "superseded" end)};

# The first-parent line from the head, inside the nodes read. history() walks
# every parent, so without this the commits of a merged branch, whose PR runs
# were cancelled by the next push, would read as the trunk.
def _ci_chain:
  (reduce .[] as $n ({}; . + {($n.oid): $n})) as $by
  | if length == 0 then []
    else [.[0]] as $start
      | [$start, ({} | .[$start[0].oid] = true)]
      | until((.[0][-1].parents.nodes[0].oid // null) as $p
              | $p == null or $by[$p] == null or .[1][$p] == true;
              (.[0][-1].parents.nodes[0].oid) as $p
              | [.[0] + [$by[$p]], (.[1] | .[$p] = true)])
      | .[0]
    end;

(.data.repository.ref.target.history.nodes // []) as $nodes
| ($nodes | _ci_chain | to_entries
   | map(.key as $i | .value | _ci_commit($trunk_checks) | .i = $i
         | if .state == "pending" then .state = (if $i == 0 then "running" else "unchecked" end) else . end)) as $chain
| [$chain[] | select(.state == "red" or .state == "green")] as $settled
| ($chain[0] // null) as $head
# No commit read, merged branches' included, carries a single check run or
# commit status: the repo reports no CI to GitHub at all. That is not "unknown",
# which is CI that ran and settled nothing; nothing here can be read either way.
| (any($nodes[]; ((.statusCheckRollup.contexts.nodes // []) | map(select(. != null)) | length) > 0)) as $has_ci
| (if $head == null then "unknown"
   elif ($has_ci | not) then "no-ci"
   elif $head.state == "running" then "running"
   elif ($settled | length) > 0 then $settled[0].state
   else "unknown" end) as $state
# The red run at the top: settled reds down to the first green, unchecked
# commits in between allowed.
| (if $state == "red"
   then ([$settled | to_entries[] | select(.value.state == "green") | .key] | first // ($settled | length)) as $g
        | {reds: $settled[0:$g], green: ($settled[$g] // null)}
   else null end) as $run
| ($run.reds[-1] // null) as $first
| ($run.green // null) as $green
| ($settled | [range(1; length) as $k | select(.[$k].state != .[$k - 1].state)] | length) as $flips
| (if $run == null then [] else ($first.failing + $run.reds[0].failing) | _ci_uniq end) as $failing
| {repo: $repo, branch: $branch, state: $state,
   deploy: ($state == "red" and ($failing | length) > 0 and ($deploy_checks | length) > 0
            and all($failing[]; _ci_glob_any($deploy_checks))),
   head: (if $head == null then null else {sha: $head.sha, url: $head.url, date: $head.date} end),
   first_red: (if $first == null then null
               else {sha: $first.sha, url: $first.url, date: $first.date,
                     pr: $first.pr, pr_url: $first.pr_url, merged_by: $first.merged_by} end),
   last_green: (if $state == "red" then $green
                else [$settled[] | select(.state == "green")][0] end
                | if . == null then null else {sha, url} end),
   unchecked_between: (if $first != null and $green != null then $green.i - $first.i - 1 else 0 end),
   failing: $failing,
   flips: $flips,
   read: ($chain | length)}
