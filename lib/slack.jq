# The Slack reader's parsing (phase 2): markup decoded, declarations found by
# their labels, zone paths, branches and pull requests read out of them, and
# each one's status. A module: defs only, included by lib/slack.sh and run with
# `jq -L lib`. Redaction is handed in as a filter (`redact`), because the
# credential patterns are lib/secrets.sh's jq definitions, not a module.
#
# Every def that reads time takes $now from the caller (`now_epoch`), so a
# fixture never ages. Nothing here may call jq's own `now`.

include "now";

# --- labels --------------------------------------------------------------------

# English on purpose: a team's own words (French, or its own field names) come
# from its team file, as `labels` or `slack.labels`, never from code.
# `negations`, `overlap` and `signature` are not fields: the first two are the
# words after which a reference is someone else's, the last a tool's sign-off.
def slack_label_defaults:
  {agent: ["agent of"], branch: ["branch"], worktree: ["worktree"], zone: ["zone"],
   pr: ["pr", "pull request"],
   intent: ["intent"], neighbours: ["neighbours", "neighbors"], from: ["from"],
   negations: ["not", "without", "except", "no"],
   overlap: ["overlap", "overlaps", "overlapping", "touches", "conflicts with", "same as",
             "neighbour", "neighbor", "neighbours", "neighbors"],
   signature: ["sent using", "sent with", "sent from", "posted using", "posted with"]};

def _slack_not_fields: ["negations", "overlap", "signature"];

def _slack_words:
  (if type == "string" then [.] elif type == "array" then [.[] | strings] else [] end)
  | map(select(test("\\S")));

# The labels in force: the defaults, then the config's `labels`, then
# `slack.labels`; a key given as one word or several replaces the default whole.
def slack_labels($cfg):
  slack_label_defaults as $d
  | reduce ($cfg.labels, ($cfg.slack // {}).labels) as $l ($d;
      if ($l | type) != "object" then .
      else reduce ($d | keys[]) as $k (.;
        ($l[$k] | _slack_words) as $w | if ($w | length) > 0 then .[$k] = $w else . end)
      end);

def _slack_esc: gsub("(?<c>[.^$|?*+()\\[\\]{}\\\\])"; "\\\(.c)") | gsub("\\s+"; "\\s+");

# One regex per field word, longest first so `agent of` wins over a shorter
# word that starts the same way.
#
# A field other than the agent needs its `:` or `=`, or a backticked value
# straight after the word: without one, "Branch dev is red" or "From what I
# see" in ordinary talk would be read as a field. "Agent of Alice" has none by
# its nature, and the words are rare enough in talk not to need one.
#
# The closing half of Slack italics or markdown bold (`_Branch_:`, `**Agent
# of**`) may follow the word; its opening half is a line's lead and already
# gone. The word boundary is asked for only after a letter or digit: a word
# ending in an apostrophe ("agent d'") is followed by a letter by design.
def _slack_label_res($L):
  [$L | to_entries[] | select(.key as $k | any(_slack_not_fields[]; . == $k) | not)
   | .key as $k | .value[] | {k: $k, w: gsub("’"; "'")}]
  | sort_by(-(.w | length))
  | map(. + {re: ("^" + (.w | _slack_esc) + "[_*~]*"
                  + (if .w | test("[\\p{L}\\p{N}]$") then "(?![\\p{L}\\p{N}_])" else "" end)
                  + (if .k == "agent" then "\\s*(?:[:=][_*~]*)?\\s*" else "\\s*(?:[:=][_*~]*\\s*|(?=`))" end)
                  + "(?<v>.*)$")});

# --- markup ----------------------------------------------------------------------

# Slack's markup → the words a person typed. A link keeps its URL beside its
# text, so a pull request linked as `#102` can still be parsed out of the field
# it sits in. Bold is undone only where Slack would render it, never inside a
# backticked glob such as `*.gen.*`. Entities go last: a decoded `<` must not be
# read as markup.
def slack_decode($names):
  gsub("<(?<u>(?:https?|mailto):[^>|\\s]+)\\|(?<t>[^>]*)>";
       if (.t // "") == "" or .t == .u then .u else "\(.t) (\(.u))" end)
  | gsub("<(?<u>(?:https?|mailto):[^>|\\s]+)>"; .u)
  | gsub("<@(?<id>[UWB][A-Z0-9]+)(?:\\|(?<n>[^>]*))?>"; "@" + (.n // $names[.id] // .id))
  | gsub("<#(?<id>[CG][A-Z0-9]+)(?:\\|(?<n>[^>]*))?>"; "#" + (if (.n // "") == "" then .id else .n end))
  | gsub("<!subteam\\^(?<id>[A-Z0-9]+)(?:\\|(?<n>[^>]*))?>"; (if (.n // "") == "" then "@" + .id else .n end))
  | gsub("<!(?<w>here|channel|everyone)(?:\\|[^>]*)?>"; "@" + .w)
  | gsub("<!date\\^[^|>]*\\|(?<f>[^>]*)>"; .f)
  | gsub("(?<![\\p{L}\\p{N}_`*])\\*(?=[^\\s*])(?<b>[^*\\n`]+?)(?<=[^\\s*])\\*(?![\\p{L}\\p{N}_`*])"; .b)
  | gsub("&lt;"; "<") | gsub("&gt;"; ">") | gsub("&amp;"; "&");

# A Slack blockquote is `>` at a line's start (`&gt;` before decoding). It is
# how the message was set, not what was said: the quote does not keep it, and
# the fields are read without it.
def _slack_unquote: [split("\n")[] | sub("^[ \\t]*(?:(?:>|&gt;)+[ \\t]?)+"; "")] | join("\n");

# The trailing line a tool signs its post with ("Sent using …") is not part of
# what the person declared.
def _slack_drop_signature($L):
  split("\n") as $lines
  | ([range(0; $lines | length) | select($lines[.] | test("\\S"))] | last) as $i
  | if $i == null then .
    else ($lines[$i] | sub("^[\\s_*>~-]+"; "") | ascii_downcase) as $t
      | if any($L.signature[]; ascii_downcase as $s | $t | startswith($s))
        then $lines[0:$i] | join("\n") | sub("\\s+$"; "")
        else . end
    end;

# A line's lead that is not a word: bullets, an emoji (unicode or :shortcode:),
# a ticket id such as SHOP-12 or [SHOP-12].
def _slack_strip_lead:
  sub("^[^\\p{L}\\p{N}`:\\[]+"; "")
  | sub("^(?::[A-Za-z0-9_+'-]+:\\s*)+"; "")
  | sub("^\\[?[A-Z][A-Z0-9]+-[0-9]+\\]?(?![\\p{L}\\p{N}])[\\s:—–-]*"; "")
  | sub("^[^\\p{L}\\p{N}`]+"; "");

# Fields sit one per line, or on one line separated by · • or |.
def _slack_segments: [split("\n")[] | splits("\\s+[·•|]\\s+") | _slack_strip_lead];

# A typographic apostrophe is read as a plain one, so "Agent d’Émilie" meets
# the label "agent d'".
def _slack_label_of($res):
  gsub("’"; "'") as $s
  | first($res[] | . as $r | $s | capture($r.re; "i") | {k: $r.k, v: (.v // "")}) // null;

# Text → {field: value}. A line with no label continues the field above it; the
# lines before the first label are the preamble.
def _slack_fields($res):
  reduce _slack_segments[] as $s ({cur: null, f: {}};
    ($s | _slack_label_of($res)) as $l
    | if $l != null then
        .cur = $l.k
        | .f[$l.k] = (if .f[$l.k] == null then $l.v else .f[$l.k] + "\n" + $l.v end)
      elif .cur != null then .f[.cur] = .f[.cur] + "\n" + $s
      else .f.preamble = (if .f.preamble == null then $s else .f.preamble + "\n" + $s end) end)
  | .f | map_values(sub("^\\s+"; "") | sub("\\s+$"; ""));

# A declaration names the agent's person, or at least two fields, within its
# first 200 characters; a chat line that happens to start with "branch" is not one.
def _slack_is_decl($res):
  [.[0:200] | _slack_segments[] | _slack_label_of($res) | select(. != null) | .k] | unique
  | any(.[]; . == "agent") or length >= 2;

# --- values ------------------------------------------------------------------------

def _slack_ticks: [match("`([^`\\n]+)`"; "g") | .captures[0].string];

def _slack_branch_ok:
  type == "string" and length <= 200
  and test("^[A-Za-z0-9][A-Za-z0-9._/+@-]*$")
  and (test("\\.\\.|//|\\.lock$|/$|@\\{") | not);

# A name that may be the branch a declaration works on. A trunk is where the
# work lands, and a commit sha the point it started from ("branch `fix/x`
# (from staging `a1b2c3d4e5`)"): naming either beside the branch does not make
# it one, and joined as one it would claim every pull request into the trunk.
def _slack_declared_branch($trunks):
  sub("^refs/heads/"; "")
  | select(_slack_branch_ok
           and (test("^[0-9a-fA-F]{7,40}$") | not)
           and (ascii_downcase as $w | any($trunks[]; . == $w) | not));

# The branch field: its backticked names, else its first word. A first word
# that is a negation ("Branch: not yet") or a trunk ("Branch: dev is red") is
# talk about a branch, not the one being worked on; $drop holds those words.
def _slack_branches_of($drop; $trunks):
  (. // "") as $v
  | ($v | _slack_ticks) as $t
  | (if ($t | length) > 0 then $t
     else [$v | splits("\\s+") | select(length > 0)][0:1] | map(sub("[.,;:)]+$"; "") | sub("^\\(+"; ""))
          | map(select(ascii_downcase as $w | any($drop[]; . == $w) | not)) end)
  | map(_slack_declared_branch($trunks));

def _slack_clean_path:
  sub("^\\s+"; "") | sub("\\s+$"; "") | sub("^\\./"; "")
  | if length > 0 and length <= 300 and (test("\\s") | not) then . else null end;

# A reply → the branches it names as ``branch `x` ``, anywhere in it: a reply
# is talk, not a form, so the label must sit right before a backticked name.
# No look-behind: under "i" Oniguruma refuses one over a class that case-folds.
def _slack_reply_branches($L; $trunks):
  . as $t
  | [$L.branch[] | _slack_esc as $w
     | $t | match("(?:^|[^\\p{L}\\p{N}_])" + $w + "\\s*[:=]?\\s*`(?<b>[^`\\n]+)`"; "gi") | .captures[0].string
     | _slack_declared_branch($trunks)];

# A reply with every clause cut at its first negation or overlap word: in
# "on `feat/b` too, not `fix/c`" or "this overlaps branch `fix/c`" what follows
# the word is someone else's work, as in the zone field.
def _slack_unnegated($words):
  ($words | map(ascii_downcase | gsub("’"; "'") | _slack_esc) | join("|")) as $alt
  | [gsub("’"; "'") | splits("[,;()\\n]|[.!?](?=\\s|$)")
     | if $alt == "" then . else sub("(?:^|[^\\p{L}\\p{N}_])(?:" + $alt + ")(?![\\p{L}\\p{N}_]).*$"; ""; "i") end]
  | join("\n");

# The zone field → its paths. Only backticked tokens are paths. A negation word
# (labels.negations) drops every token after it up to the end of its clause,
# so "`api/sav/`, not `api/rbac/`" keeps the first only.
def _slack_zone_paths($neg):
  [(. // "") | match("`[^`\\n]+`|[,;()]|[^\\s`,;()]+"; "g") | .string]
  | reduce .[] as $t ({neg: false, out: []};
      if ($t | test("^[,;()]$")) then .neg = false
      elif ($t | startswith("`")) then
        (if .neg then . else ($t[1:-1] | _slack_clean_path) as $p
           | if $p == null or any(.out[]; . == $p) then . else .out += [$p] end end)
      elif (($t | ascii_downcase | gsub("[^\\p{L}\\p{N}'-]"; "")) as $w
            | any($neg[]; ascii_downcase == $w)) then .neg = true
      else . end)
  | .out;

# Text → the pull requests it links, strictly: only github.com/$org/<a watched
# repo or alias>/pull/N. A foreign or unknown repo stays text and joins nothing.
def _slack_prs($org; $known; $aliases):
  [match("https://github\\.com/[^\\s<>|()\\[\\]`\"']+"; "g") | .string | sub("[.,;:!?]+$"; "")
   | now_parse_pr_url($org; $known) | select(. != null)
   | .repo = ($aliases[.repo] // .repo)
   | . + {url: "https://github.com/\($org)/\(.repo)/pull/\(.number)"}]
  | unique_by([.repo, .number]);

def _slack_epoch: if type == "string" then (tonumber? // null) | if . == null then null else floor end
                  elif type == "number" then floor else null end;

def _slack_cut($n): if length > $n then .[0:$n] + "…" else . end;

# The agent field → the person it names, for a poster no people entry names:
# "Yara (Ops)" is Yara. Its first line only, a role in parentheses dropped, and
# nothing after a comma, colon or dash, which is the agent's own description.
# A mention nobody is configured for decodes to a bare Slack id, which names
# no one better than the poster's own id does.
def _slack_agent_name:
  if type != "string" then null
  else split("\n")[0] | gsub("\\([^)]*\\)"; " ") | sub("[,;:].*$"; "") | sub("\\s[—–-]\\s.*$"; "")
       | sub("^[\\s@]+"; "") | sub("[\\s.]+$"; "") | gsub("\\s+"; " ")
       | if test("\\S") and length <= 80 and (test("^[UWB][A-Z0-9]{6,}$") | not) then . else null end
  end;

# --- assembling --------------------------------------------------------------------

def _slack_ctx($in):
  ($in.cfg // {}) as $cfg
  | slack_labels($cfg) as $L
  | {L: $L, res: _slack_label_res($L),
     cut: ($L.negations + $L.overlap + $L.neighbours),
     drop: ([$L.negations[], ($cfg.trunks // [] | .[]? | strings)] | map(ascii_downcase)),
     trunks: [$cfg.trunks // [] | .[]? | strings | ascii_downcase],
     org: $in.org, channel: $in.channel,
     workspace: (($in.workspace // "") | rtrimstr("/")),
     done: ((($cfg.slack // {}).done_reaction // "white_check_mark") | ltrimstr(":") | rtrimstr(":")),
     names: ([($in.people // [])[] | select(type == "object" and (.slack | type) == "string" and (.name | type) == "string")
              | {key: .slack, value: .name}] | from_entries),
     known: ([($in.repos // [])[] | strings] + (($cfg.aliases // {}) | keys)),
     aliases: ($cfg.aliases // {}),
     prev: ([($in.prev // {}).declarations // [] | .[]? | select(type == "object" and .ts != null) | {key: .ts, value: .}] | from_entries)};

# The top-level messages that are declarations, with everything that can be
# read without the pull request lookup. `redact` runs on the decoded text,
# before any field is cut out of it.
def _slack_decls($in; redact):
  _slack_ctx($in) as $c
  | [($in.history // [])[]
     | select(type == "object" and (.ts | type) == "string" and (.text | type) == "string")
     | select(.thread_ts == null or .thread_ts == .ts)
     | select(((.subtype // "") | IN("channel_join", "channel_leave", "channel_topic", "channel_purpose",
                                       "channel_name", "message_deleted", "tombstone", "thread_broadcast")) | not)
     | . as $m
     | (.text | slack_decode($c.names) | _slack_unquote | _slack_drop_signature($c.L)) as $plain
     | select($plain | _slack_is_decl($c.res))
     | ($plain | redact) as $text
     | ($text | _slack_fields($c.res)) as $f
     # The declaration's own pull requests are the ones in the fields that say
     # what it works on. `from`, `intent` and the preamble name work as context
     # ("From: #7" on a port is somebody else's merged PR), and neighbours
     # name other people's.
     | ([$f.agent, $f.branch, $f.worktree, $f.pr] | map(strings) | join("\n")) as $own
     | ($c.prev[$m.ts] // null) as $p
     | ($in.replies // {})[$m.ts] as $fresh
     # Only the poster's own replies (or the same bot's) add to what it works
     # on: the others in the thread are mostly neighbours talking about theirs.
     | ($m.bot_id // null) as $bot
     | ([($fresh // [])[] | select(type == "object" and .ts != $m.ts and (.text | type) == "string")
         | select(if $bot != null then .bot_id == $bot
                  else .bot_id == null and .user != null and .user == $m.user end)
         | .text | slack_decode($c.names) | _slack_unquote | redact | _slack_unnegated($c.cut)]) as $rtexts
     | (if $fresh != null then
          {seen: ($m.latest_reply // null),
           branches: ([$rtexts[] | _slack_reply_branches($c.L; $c.trunks)[]] | reduce .[] as $b ([]; if any(.[]; . == $b) then . else . + [$b] end)),
           prs: ([$rtexts[] | _slack_prs($c.org; $c.known; $c.aliases)[]] | unique_by([.repo, .number])),
           last_epoch: ([($fresh // [])[] | .ts | _slack_epoch] | max),
           unread: false}
        elif $p != null and ($p.replies_read | type) == "object" then
          $p.replies_read + {unread: (($m.reply_count // 0) > 0 and $p.replies_read.seen != $m.latest_reply)}
        else {seen: null, branches: [], prs: [], last_epoch: null, unread: (($m.reply_count // 0) > 0)} end) as $rr
     | ($f.branch | _slack_branches_of($c.drop; $c.trunks)) as $own_br
     | ($own | _slack_prs($c.org; $c.known; $c.aliases)) as $own_prs
     | ($m.ts | _slack_epoch) as $epoch
     | {id: "slack:\($c.channel):\($m.ts)",
        url: (if $c.workspace == "" then null
              else "\($c.workspace)/archives/\($c.channel)/p\($m.ts | sub("\\."; ""))" end),
        ts: $m.ts, epoch: $epoch, channel: $c.channel,
        slack_user: (if $m.bot_id != null or $m.subtype == "bot_message" then null else $m.user end),
        done: any(($m.reactions // [])[]; (.name // "" | split("::")[0]) == $c.done),
        replies: ($m.reply_count // 0),
        last_activity_epoch: ([$epoch, ($m.latest_reply | _slack_epoch), $rr.last_epoch] | map(select(. != null)) | max),
        branches: (($own_br + $rr.branches) | reduce .[] as $b ([]; if any(.[]; . == $b) then . else . + [$b] end)),
        own_branches: $own_br,
        zone_paths: ($f.zone | _slack_zone_paths($c.L.negations)),
        prs: (($own_prs + $rr.prs) | unique_by([.repo, .number])),
        own_prs: $own_prs,
        replies_read: $rr,
        # A configured person names the poster first. Without one, the
        # declaration says whose agent it is, which reads better than the
        # Slack id; the id stays in slack_user.
        quoted: ({author: ($c.names[$m.user // ""] // ($f.agent | _slack_agent_name)
                           // $m.user_profile.real_name // $m.user_profile.display_name
                           // $m.bot_profile.name // $m.username // $m.user // "someone"),
                  date: (if $epoch == null then null else $epoch | todate end),
                  url: null,
                  text: ($text | _slack_cut(600)),
                  agent_of: $f.agent, worktree: $f.worktree, intent: $f.intent,
                  neighbours: $f.neighbours, from: $f.from}
                 | with_entries(select(.value != null))),
        _profile_name: ($m.user_profile.real_name // $m.user_profile.display_name // null)}
     | .quoted.url = .url];

# --- what slack.sh asks before it reads further -------------------------------------

# The threads worth one conversations.replies each: open declarations whose
# replies moved since the last read, newest first, at most 8.
def slack_wanted_replies($in):
  [_slack_decls($in; .)[] | select((.done | not) and .replies > 0 and .replies_read.unread)]
  | sort_by(-(.last_activity_epoch // 0)) | .[0:8] | map(.ts);

# The pull requests declarations name, for one lookup of their state and
# author: a merged one makes its declaration stale, an author is how a Slack id
# is learned. Newest first, at most 20.
def slack_pr_refs($in):
  [_slack_decls($in; .) | sort_by(-(.epoch // 0))[] | .prs[] | {repo, number}]
  | reduce .[] as $p ([]; if any(.[]; . == $p) then . else . + [$p] end) | .[0:20];

# The GraphQL for those: names and numbers travel as variables, never as text.
def slack_pr_query($refs):
  ($refs | length) as $n
  | "query($o: String!" + ([range(0; $n) | ", $r\(.): String!, $n\(.): Int!"] | join("")) + ") {"
    + ([range(0; $n) | " p\(.): repository(owner: $o, name: $r\(.)) { pullRequest(number: $n\(.)) { state mergedAt headRefName author { login } } }"] | join(""))
    + " }";

# The lookup's answer → {"repo#N": {state, merged_at, head, author}}.
def slack_pr_info($refs):
  (.data // {}) as $d
  | [range(0; $refs | length) as $i
     | ($d["p\($i)"].pullRequest // null) as $p
     | select($p != null)
     | {key: "\($refs[$i].repo)#\($refs[$i].number)",
        value: {state: $p.state, merged_at: $p.mergedAt, head: $p.headRefName, author: $p.author.login}}]
  | from_entries;

# --- the result --------------------------------------------------------------------

# Everything the reader writes into slack.json but its envelope:
# {declarations, people_learned, counts}. A declaration is done when the done
# reaction is on it, and those are counted, not listed; it is stale when one of
# its own pull requests (agent, branch, worktree or pr field) is merged without
# that reaction, or nothing was said in its thread for 24 h. A pull request
# only named in a reply never makes it stale.
#
# $in: {cfg, org, repos, channel, workspace, now, history, replies, prev,
#       people, prinfo, reading}
def slack_build($in; redact):
  ($in.now) as $now
  | ($in.prinfo // {}) as $pi
  | ($in.reading // []) as $work
  | [_slack_decls($in; redact)[]
     | . as $d
     | (any(.own_prs[]; $pi["\(.repo)#\(.number)"].state == "MERGED")) as $merged
     | .status = (if .done then "done"
                  elif $merged then "stale"
                  elif ($now - (.last_activity_epoch // $now)) > 86400 then "stale"
                  else "open" end)
     | .stale_reason = (if .status != "stale" then null elif $merged then "merged" else "quiet" end)] as $all
  # A Slack id is learned only from a person's own post (never a bot's), only
  # when what it names leads to exactly one GitHub login, and only when no
  # other declaration of the same id leads to another: a person posting for a
  # teammate would otherwise be filed under the teammate's login.
  | ([$all | sort_by(.epoch // 0)[] | select(.slack_user != null)
      | . as $d
      | ([($d.own_prs[] | $pi["\(.repo)#\(.number)"].author),
          ($d.own_branches[] as $b | $work[] | select(type == "object" and .branch == $b) | .author)]
         | map(select(type == "string" and (endswith("[bot]") | not))) | unique) as $logins
      | select(($logins | length) == 1)
      | {login: $logins[0], slack: $d.slack_user} + (if $d._profile_name != null then {name: $d._profile_name} else {} end)]
     | ([group_by(.slack)[] | select((map(.login | ascii_downcase) | unique | length) > 1) | .[0].slack]) as $torn
     | map(select(.slack as $s | any($torn[]; . == $s) | not))
     | reduce .[] as $p ({}; .[$p.login | ascii_downcase] = ((.[$p.login | ascii_downcase] // {}) + $p)) | [.[]]) as $people
  | {declarations: ([$all[] | select(.status != "done")
                     | del(._profile_name, .own_branches, .own_prs, .done)
                     | if .stale_reason == null then del(.stale_reason) else . end]
                    | sort_by(-(.epoch // 0))),
     people_learned: $people,
     counts: {messages: ([($in.history // [])[] | select(type == "object" and (.thread_ts == null or .thread_ts == .ts))] | length),
              declarations: ($all | length),
              open: ([$all[] | select(.status == "open")] | length),
              stale: ([$all[] | select(.status == "stale")] | length),
              done: ([$all[] | select(.status == "done")] | length)}};
