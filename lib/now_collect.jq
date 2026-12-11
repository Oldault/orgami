# Defs only: lib/now_collect.sh includes this with `jq -L lib`. It turns what
# GitHub answered into the work items of now.json (open pull requests and
# branches pushed with no pull request), and builds the branch probe query.
#
# The redaction filter is a closure argument, not a call: secrets_redact reads
# $secrets_tsv, which only the main program binds, so it is defined there (from
# secrets_jq_defs) and handed in.

# ISO 8601 to epoch seconds; GitHub sometimes adds fractions of a second, which
# fromdateiso8601 refuses. null when it does not parse.
def nc_epoch:
  if type == "string" then (try (sub("\\.[0-9]+"; "") | fromdateiso8601) catch null) else null end;

# --- open pull requests ---------------------------------------------------------

# One search node to one work item. Every derived field is read from the whole
# title and body; only then is the body redacted and cut, so a marker or a link
# past the cut still counts and a secret past it is never half-printed.
def nc_pr_item(redact):
  . as $p
  | (($p.title // "") + "\n" + ($p.bodyText // "")) as $text
  | [($p.files.nodes // [])[] | .path? | select(type == "string")] as $files
  | ($p.changedFiles // ($files | length)) as $total
  | {id: "pr:\($p.repository.name)#\($p.number)",
     type: "pr",
     repo: $p.repository.name,
     number: $p.number,
     url: $p.url,
     branch: $p.headRefName,
     # A fork's branch is not in this repository: declare must never push to it.
     cross_repo: ($p.isCrossRepository == true),
     base: $p.baseRefName,
     author: ($p.author.login? // "ghost"),
     created: $p.createdAt,
     updated: $p.updatedAt,
     draft: ($p.isDraft == true),
     files: $files,
     files_total: $total,
     files_truncated: ($total > ($files | length)),
     checks: ($p.commits.nodes[0].commit.statusCheckRollup.state? // null),
     port_marker: ($text | test("cherry picked from commit"; "i")),
     # `&#39;` is an HTML entity, not a reference to pull request 39.
     refs: ([$text | match("(?<!&)#([0-9]+)\\b"; "g") | .captures[0].string | tonumber]
            | unique | map(select(. != $p.number))),
     slack_links: ([$text | match("https://[A-Za-z0-9-]+\\.slack\\.com/archives/[A-Z0-9]+/p[0-9]+"; "g") | .string]
                   | unique),
     quoted: {author: ($p.author.login? // "ghost"),
              date: $p.createdAt,
              url: $p.url,
              title: (($p.title // "") | redact),
              body: (($p.bodyText // "") | redact | .[0:600])}};

# --- messages (orgami say) ---------------------------------------------------------

# What `orgami say` opens every comment with, and the footer it closes it with.
# Only a comment that starts with the marker is a message: the same words
# quoted further down a human review are review chatter, not one.
def nc_say_open: "^\\s*<!-- orgami:say v1 -->[ \\t]*\\r?\\n?";
def nc_say_foot: "\\s*<sub>orgami say(?: from `(?<from>[^`\\n]{1,200})`)?</sub>\\s*$";

# One PR node's orgami messages, newest last; null when the node carries no
# comments at all, which is "not read", never "none". The text is redacted
# before it is cut, so a secret past the cut is never half-printed.
def nc_pr_messages(redact):
  . as $p
  | if (($p.comments | type) != "object") or (($p.comments.nodes | type) != "array") then null
    else [$p.comments.nodes[]
          | select(type == "object" and (.body | type) == "string" and (.url | type) == "string")
          | select(.body | test(nc_say_open))
          | (.body | sub(nc_say_open; "")) as $rest
          | ([$rest | match(nc_say_foot) | .captures[] | select(.name == "from") | .string] | first // null) as $from
          | ($rest | sub(nc_say_foot; "") | sub("\\s+$"; "") | redact) as $text
          | {id: .url,
             url: .url,
             repo: $p.repository.name,
             number: $p.number,
             pr_url: $p.url,
             pr_author: ($p.author.login? // "ghost"),
             pr_branch: $p.headRefName,
             author: (.author.login? // "ghost"),
             created: .createdAt,
             from_branch: $from,
             text_truncated: (($text | length) > 2000),
             quoted: {author: (.author.login? // "ghost"), date: .createdAt, url: .url,
                      text: $text[0:2000]}}]
    end;

# Every node's messages, and what could not be read: a node without comments
# (unread_prs), and one with more comments than the last 20 asked for (cut),
# where an older message may be hidden behind newer chatter.
def nc_messages_output(redact):
  unique_by([.repository.name, .number])
  | {prs: length,
     unread_prs: ([.[] | select((.comments.nodes? | type) != "array")] | length),
     cut: ([.[] | select((.comments.nodes? | type) == "array"
                         and (.comments.totalCount // 0) > (.comments.nodes | length))] | length),
     items: ([.[] | nc_pr_messages(redact) // [] | .[]] | unique_by(.id) | sort_by(.created))};

# The pulled search nodes to the collector's output. Only the watched
# repositories are kept, matched without case, as GitHub spells a name the way
# it was created. $queries is one search to a line; $metas the {issue_count,
# read} of each. A search that matched more than it read was cut at GitHub's
# cap, and the reading says so. $unreadable names the watched repositories
# GitHub refused to search.
def nc_prs_output($repos; $queries; $metas; $unreadable; redact):
  ($repos | map(ascii_downcase)) as $want
  | [.[]
     | select(type == "object" and .number != null)
     | select((.repository.name // "" | ascii_downcase) as $r | any($want[]; . == $r))] as $nodes
  | [$nodes[] | nc_pr_item(redact)]
  | unique_by(.id)
  | sort_by(.updated) | reverse
  | {ok: true,
     count: length,
     query: ($queries | split("\n") | map(select(. != "")) | join("; ")),
     truncated: any($metas[]; (.issue_count // 0) > (.read // 0)),
     unreadable: $unreadable,
     items: .,
     messages: ($nodes | nc_messages_output(redact))};

# --- branches pushed with no pull request -----------------------------------------

# The oldest event on one activity page, as epoch seconds; null on an empty page.
def nc_oldest: [.[]? | .timestamp | nc_epoch | select(. != null)] | min;

# Activity events to candidates: pushes, force pushes and creations of a
# non-trunk branch inside the window, one per branch at its newest event. The
# timestamp is when the branch was pushed, not when its commits were written.
def nc_candidates($trunks; $since):
  [.[]
   | select(type == "object")
   | select(.activity_type == "push" or .activity_type == "force_push" or .activity_type == "branch_creation")
   | select((.ref // "") | type == "string" and startswith("refs/heads/"))
   | {branch: (.ref | ltrimstr("refs/heads/")),
      pushed_at: .timestamp,
      author: (.actor.login? // "ghost"),
      epoch: (.timestamp | nc_epoch)}
   | select(.epoch != null and .epoch >= $since)
   | select(.branch as $b | any($trunks[]; . == $b) | not)]
  | group_by(.branch) | map(max_by(.epoch))
  | sort_by(-.epoch);

# The probe query for $n branches against $nt trunks. Aliases are built from
# indices only; every branch and trunk name travels as a variable, so a branch
# named after a piece of GraphQL stays a string.
def nc_probe_query($n; $nt):
  "query($owner: String!, $name: String!"
  + ([range(0; $n) | ", $b\(.): String!"] | join(""))
  + ([range(0; $nt) | ", $t\(.): String!"] | join(""))
  + ") { repository(owner: $owner, name: $name) {"
  + ([range(0; $n) as $i
      | " b\($i): ref(qualifiedName: $b\($i)) { target { oid }"
        + " associatedPullRequests(first: 5, orderBy: {field: UPDATED_AT, direction: DESC})"
        + " { nodes { number state headRefName baseRefName mergedAt closedAt } } }"
        + ([range(0; $nt) as $k
            | " b\($i)_t\($k): ref(qualifiedName: $t\($k)) { compare(headRef: $b\($i)) { aheadBy behindBy status } }"]
           | join(""))]
     | join(""))
  + " } }";

# One probe answer joined back to the chunk of candidates it was asked for. A
# null trunk alias is a trunk this repository does not have; it is left out.
def nc_attach($chunk; $trunks):
  .data.repository as $r
  | [range(0; $chunk | length) as $i
     | $chunk[$i]
       + {ref: $r["b\($i)"],
          cmp: [range(0; $trunks | length) as $k
                | $r["b\($i)_t\($k)"] as $t
                | select($t != null and $t.compare != null)
                | {trunk: $trunks[$k], ahead: $t.compare.aheadBy, behind: $t.compare.behindBy}]}];

# Why a probed branch is not work in flight, or null when it is. A pull request
# counts only when its head is this branch: associatedPullRequests also answers
# for pull requests merged into it. A merged or closed one counts only when the
# push came before it ended: a branch kept after a squash-merge and pushed to
# again is new work that has no pull request yet. A minute of slack covers the
# two clocks; with no end date the pull request counts, as before.
def nc_drop_reason:
  . as $c
  | if .ref == null then "deleted"
    else
      [(.ref.associatedPullRequests.nodes // [])[]
       | select(.headRefName == $c.branch)
       | select(.state == "OPEN"
                or (((.mergedAt // .closedAt) | nc_epoch) as $ended
                    | ($ended == null or $c.epoch == null or $c.epoch <= $ended + 60)))
       | .state] as $s
      | if any($s[]; . == "OPEN") then "open_pr"
        elif any($s[]; . == "MERGED") then "merged_pr"
        elif any($s[]; . == "CLOSED") then "closed_pr"
        elif any(.cmp[]; .ahead == 0) then "in_trunk"
        else null end
    end;

# Probed candidates to {dropped, kept}. The base is the trunk the branch has
# the fewest own commits on top of, ties to the one it is least behind. More
# than $max_ahead own commits everywhere means it did not start from any trunk.
def nc_classify($max_ahead):
  map(. + {drop: nc_drop_reason}) as $all
  | {dropped: (reduce ("deleted", "open_pr", "merged_pr", "closed_pr", "in_trunk") as $k
                ({}; .[$k] = ([$all[] | select(.drop == $k)] | length))),
     kept: [$all[]
            | select(.drop == null)
            | (.cmp | sort_by([.ahead, .behind]) | .[0]) as $b
            | {branch, pushed_at, author, epoch}
              + (if $b == null or $b.ahead > $max_ahead then {base: null, unrelated: true}
                 else {base: $b.trunk, ahead: $b.ahead, behind: $b.behind, unrelated: false} end)]
           | sort_by(-.epoch)};

# The kept branches and the compares that ran to the work items, plus the
# counts. A branch neither unrelated nor compared was past max_branches: it is
# counted in `skipped`, and not listed, since nothing about its files is known.
# Repository-relative paths in URLs are encoded whole, so `feat/a b#c` stays
# one branch name.
def nc_branch_output($org; $repo; $since; $events; $candidates; $truncated; $compares):
  ($compares | map({key: .branch, value: .}) | from_entries) as $cmp
  | .dropped as $dropped
  | [.kept[]
     | . as $k
     | $cmp[$k.branch] as $c
     | select($k.unrelated or $c != null)
     | {id: "branch:\($repo):\($k.branch)",
        type: "branch",
        repo: $repo,
        url: (if $k.unrelated then "https://github.com/\($org)/\($repo)/tree/\($k.branch | @uri)"
              else "https://github.com/\($org)/\($repo)/compare/\($k.base | @uri)...\($k.branch | @uri)" end),
        branch: $k.branch,
        base: $k.base}
       + (if $k.unrelated then {unrelated: true}
          elif $c.ok then {ahead: ($c.ahead_by // $k.ahead), behind: ($c.behind_by // $k.behind), merge_base: $c.merge_base}
          else {ahead: $k.ahead, behind: $k.behind, merge_base: null, compare_error: true} end)
       + {author: $k.author,
          pushed_at: $k.pushed_at,
          updated: $k.pushed_at,
          files: (if $c.ok == true then $c.files else [] end)}
       | . + {files_total: (.files | length),
              # The compare endpoint lists at most 300 files.
              files_truncated: ((.files | length) >= 300),
              refs: [], slack_links: [], quoted: null}] as $items
  | {ok: true,
     repo: $repo,
     since: $since,
     events: $events,
     candidates: $candidates,
     compared: ([$compares[] | select(.ok)] | length),
     skipped: ([.kept[] | select((.unrelated | not) and $cmp[.branch] == null)] | length),
     truncated: $truncated,
     dropped: $dropped,
     items: $items};
