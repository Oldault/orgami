# `orgami threads`: finished Slack threads into note drafts. Which threads are
# due, the numbered messages a model is shown, what it answered read back, and
# the draft each surviving note becomes. A module: defs only, included by
# lib/threads.sh and run with `jq -L lib`.
#
# The model is spent only on the language. Everything a reader could check is
# done here instead: a note's citations are checked against the messages it was
# shown, a note that cites none of them is dropped, and every link is built from
# the workspace, channel and message ts. The model never writes a URL.
#
# Nothing here takes a filter argument. jq 1.8 aborts ("Unknown function
# type") when a def in a module that includes another module hands a filter on
# to it, so the caller runs lib/slack.jq's `_slack_decls` and the redaction
# (lib/secrets.sh's jq definitions, not a module) at the top of its program,
# and hands the results in as values.
# Every def that reads time takes $now from the caller, so a fixture never ages.

include "slack";

# The tags a thread note may carry: the runbook's sections. `pattern` is not
# one: a playbook step comes from a session that did the work, not from talk.
def threads_tags: ["gotcha", "incident", "setup", "deploy", "rollback", "alert", "oncall"];

# A Slack ts ("1796690000.000700") as [seconds, micro]: as one float the
# microseconds of two messages a moment apart can round to the same number.
def _threads_ts_key: tostring | split(".") | map(tonumber? // 0);

def _threads_day: if . == null then null else floor | todate | .[0:10] end;

# A name as it goes into front matter and a <sub> line: one line, and no
# character that would end a YAML-ish list item or an HTML tag.
def _threads_name:
  tostring | gsub("[\\[\\],<>\\n\\r\\t]"; " ") | gsub(" +"; " ") | sub("^ "; "") | sub(" $"; "")
  | if . == "" then "someone" else . end;

def _threads_permalink($ws; $channel; $ts; $thread_ts):
  if ($ws // "") == "" then null
  else "\($ws | rtrimstr("/"))/archives/\($channel)/p\($ts | sub("\\."; ""))"
       + (if $ts == $thread_ts then "" else "?thread_ts=\($thread_ts)&cid=\($channel)" end)
  end;

# The Slack id of the person running this: the people entry whose GitHub login
# is now.me. Null when there is none. $people is the team file's list only: an
# id the reader learned is a guess from who posted what, and a wrong guess here
# would draft someone else's threads under this user's name.
def threads_me_slack($cfg; $people):
  ($cfg.me // "" | ascii_downcase) as $me
  | if $me == "" then null
    else first($people[]? | select(type == "object" and ((.login // "") | ascii_downcase) == $me
                                    and (.slack | type) == "string" and .slack != "") | .slack) // null
    end;

# The threads-done state with what can no longer be due dropped: a thread read
# more than 90 days ago (the longest --since) was opened before that, so it is
# never read again whatever the state says. Keeps the file from growing for good.
def threads_state_prune($now):
  with_entries(select((.value.read_at // "" | tostring | fromdateiso8601? // $now) > $now - 90 * 86400));

# Every declaration this user opened, with what decides whether its thread is
# read now. $decls is lib/slack.jq's `_slack_decls` over the history; $in is the
# reader input (channel, ...) plus `processed`, the threads-done state. A
# thread is due when it is done (the done reaction) or quiet for 24 h, opened
# since $since, has replies, and was not read before.
def threads_due($decls; $in; $me; $since; $now):
  [$decls[]
   | select(.slack_user != null and .slack_user == $me)
   | . as $d
   | ((($in.processed // {})["\($in.channel):\(.ts)"]) != null) as $done_before
   | (($now - (.last_activity_epoch // .epoch // $now)) > 86400) as $quiet
   | {ts, url, epoch, replies, done: .done, quiet: $quiet,
      why: (if ($d.epoch // 0) < $since then "older"
            elif $done_before then "processed"
            elif (.done or $quiet) | not then "open"
            elif (.replies // 0) == 0 then "no replies"
            else "due" end)}]
  | sort_by(-(.epoch // 0));

# One thread's messages, oldest first, numbered from 1, decoded:
# [{n, ts, author, date, url, text}]. $messages is what conversations.replies
# answered; the declaration that opened the thread is [1]. The caller redacts
# each text before anything else reads it.
def threads_messages($in; $thread_ts; $messages):
  ([($in.people // [])[]? | select(type == "object" and (.slack | type) == "string" and (.name | type) == "string")
    | {key: .slack, value: .name}] | from_entries) as $names
  | [$messages[]?
     | select(type == "object" and (.ts | type) == "string" and (.text | type) == "string")
     | select(((.subtype // "") | IN("channel_join", "channel_leave", "message_deleted", "tombstone")) | not)]
  | sort_by(.ts | _threads_ts_key)
  | to_entries
  | map(.value as $m
        | {n: (.key + 1), ts: $m.ts,
           author: (($names[$m.user // ""] // $m.user_profile.real_name // $m.user_profile.display_name
                     // $m.bot_profile.name // $m.username // $m.user // "someone") | _threads_name),
           date: ($m.ts | _threads_ts_key | .[0] | _threads_day),
           url: _threads_permalink($in.workspace; $in.channel; $m.ts; $thread_ts),
           text: ($m.text | slack_decode($names))});

# A redacted text cut to what a model is shown of one message. Cut after
# redaction, so a credential is never split in two and half of it kept.
def threads_cut: if length > 4000 then .[0:4000] + "…" else . end;

# What the model is shown: each message under its number, author and date.
# Every line of a text is indented, so a message that holds a line such as
# "[5] Bob, 2026-12-08" or the closing `"""` cannot pass for a header or the
# end of the thread: only a header starts at the margin.
def threads_transcript:
  map("[\(.n)] \(.author), \(.date // "date unknown")\n"
      + (.text | split("\n") | map("    " + .) | join("\n")))
  | join("\n\n");

# A URL the model wrote keeps its words and loses its link: a markdown link
# becomes its text and its address, and a bare address goes in backticks, so
# no rendering turns it into something to click. The only links in a draft are
# the ones threads_draft builds from the message ts.
def _threads_unlink:
  gsub("\\[(?<t>[^\\]\\n]*)\\]\\((?<u>[^)\\s]*)\\)"; "\(.t) (\(.u))")
  | gsub("<(?<u>https?://[^>\\s]+)>"; .u)
  | gsub("(?<![`\\w])(?<u>https?://[^\\s`<>()]+[^\\s`<>().,;:!?])"; "`\(.u)`");

# The model's answer → {notes: [{repo, tag, from, text}], dropped: [{why, from, text}]}.
# A note keeps the FROM numbers that name a message it was shown; one left with
# none is dropped, because nothing could be opened to check it. $repos are the
# repository names the map holds: any other REPO is one the model made up.
def threads_parse($msgs; $repos):
  [$msgs[].n] as $ns
  | split("\n") | map(sub("\r$"; "")) | map(select(test("^\\s*```") | not))
  | reduce .[] as $l ({cur: null, out: []};
      if ($l | test("^\\s*REPO:"; "i")) then
        (if .cur != null then .out += [.cur] else . end)
        | .cur = {repo: ($l | sub("^\\s*REPO:\\s*"; ""; "i")), tag: null, from: null, lines: [], body: false}
      elif .cur == null then .
      elif .cur.from == null and ($l | test("^\\s*FROM:"; "i")) then .cur.from = ($l | sub("^\\s*FROM:\\s*"; ""; "i"))
      elif .cur.body then .cur.lines += [$l]
      elif ($l | test("^\\s*TAG:"; "i")) then .cur.tag = ($l | sub("^\\s*TAG:\\s*"; ""; "i"))
      elif ($l | test("^\\s*NOTE:"; "i")) then
        .cur.body = true
        | ($l | sub("^\\s*NOTE:\\s*"; ""; "i")) as $rest
        | if $rest == "" then . else .cur.lines += [$rest] end
      else . end)
  | (if .cur != null then .out + [.cur] else .out end)
  | map((.lines | join("\n") | sub("^\\s+"; "") | sub("\\s+$"; "") | _threads_unlink) as $text
        | ([(.from // "") | scan("[0-9]+") | tonumber]
           | reduce .[] as $i ([]; if any(.[]; . == $i) then . else . + [$i] end)) as $ids
        | ([$ids[] | select(. as $i | any($ns[]; . == $i))] | sort) as $ok
        | (.repo | gsub("[`*\\s]"; "")) as $r
        | (.tag // "" | ascii_downcase | gsub("[^a-z]"; "")) as $t
        | {repo: (if $r != "-" and any($repos[]; . == $r) then $r else "" end),
           tag: (if any(threads_tags[]; . == $t) then $t else "gotcha" end),
           from: $ok, unknown_from: [$ids[] | select(. as $i | any($ok[]; . == $i) | not)],
           text: $text})
  | {notes: [.[] | select(.text != "" and (.from | length) > 0)],
     dropped: [.[] | select(.text == "" or (.from | length) == 0)
               | {why: (if .text == "" then "no text"
                        elif (.unknown_from | length) > 0 then "FROM names no message in the thread"
                        else "no FROM line" end),
                  from: .unknown_from, text}]};

# One kept note as a draft: its body, with a <sub>author, date</sub> line and
# the link per cited message, and the front matter lines that say where it came
# from. The body is what the credential screen reads; the lines are screened
# with it.
def threads_draft($thread; $msgs; $note):
  [$note.from[] as $i | $msgs[] | select(.n == $i)] as $cited
  | ($cited | map(.author) | reduce .[] as $a ([]; if any(.[]; . == $a) then . else . + [$a] end)) as $authors
  | {repo: $note.repo, tag: $note.tag, from: $note.from,
     body: ($note.text + "\n\n"
            + ($cited | map("<sub>\(.author), \(.date // "date unknown")"
                            + (if .url == null then "" else " · [message \(.n)](\(.url))" end) + "</sub>")
               | join("\n"))),
     front: (["source: slack"]
             + (if $thread.url == null then [] else ["thread: \($thread.url)"] end)
             + ["quoted_authors: [\($authors | join(", "))]"]),
     quoted_authors: $authors,
     cited: ($cited | map({n, author, date, url}))};
