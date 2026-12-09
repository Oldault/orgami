# shellcheck shell=bash
# The Slack reader of `orgami now --refresh` (phase 2). Optional: orgami reads
# GitHub without it, and this file does nothing unless the team file names a
# channel. It reads the declarations agents post in that channel (who works on
# what branch, in which paths) so the reading can join them to the work it
# already sees. It never posts, reacts or writes anything to Slack.
#
# Two seams, both called from lib/now.sh only when this file exists and
# `.now.slack.channel` is set: `now_collect_slack <outdir>` writes
# <outdir>/slack.json, and `now_slack_check` runs once at `now --setup`.
# Parsing is lib/slack.jq; this file only moves bytes.
#
# Needs ORG, ROOT, NOW_CFG and NOW_DIR set (now_load) and lib/common.sh
# sourced (now_epoch, run_with_timeout, log).
#
# The token is read from the environment or a mode-600 file and handed to curl
# on stdin (`-H @-`): an argument is in `ps` and /proc/<pid>/cmdline for every
# user on the machine. It is never written to the config, a log or the cache.

# shellcheck source=/dev/null
declare -F secrets_jq_defs >/dev/null || source "$(dirname "${BASH_SOURCE[0]}")/secrets.sh"

SLACK_API=https://slack.com/api

# Slack holds apps outside its Marketplace to about one history read a minute.
# Two minutes between reads on one machine stays under it whatever else runs,
# and a reading of who works where is not worse for being two minutes old.
SLACK_FLOOR=120

# The one line a failed reader leaves for the refresh's errors[]. No prefix:
# the errors entry already names the source.
_slack_fail() { printf '%s\n' "$*" >&2; }

_slack_state_dir() { echo "${XDG_STATE_HOME:-$HOME/.local/state}/orgami"; }

# The floor is per machine, not per company: two companies on one machine may
# share one Slack app, and Slack counts the app.
_slack_stamp() { echo "$(_slack_state_dir)/slack-read.json"; }

_slack_mode() { stat -c %a "$1" 2>/dev/null || stat -f %Lp "$1" 2>/dev/null || true; }

# _slack_token — sets _SLACK_T. Order: $ORGAMI_SLACK_TOKEN, the variable
# slack.token_env names, then slack.token_file. There is no default name or
# path: a default that fits one team reads the wrong file on the next.
_slack_token() {
  local env file mode
  _SLACK_T=${ORGAMI_SLACK_TOKEN-}
  [[ -z $_SLACK_T ]] || return 0
  env=$(jq -r '(.slack // {}).token_env // empty | strings' <<<"$NOW_CFG")
  if [[ -n $env ]]; then
    # Neither message repeats the configured value: a token pasted into the
    # wrong field would go from here into the reading's errors[] and every
    # place that shows them.
    [[ $env =~ ^[A-Za-z_][A-Za-z0-9_]*$ ]] ||
      { _slack_fail "slack.token_env is not a variable name — it names the environment variable that holds the token, e.g. ACME_SLACK_TOKEN"; return 1; }
    _SLACK_T=${!env-}
    [[ -z $_SLACK_T ]] || return 0
  fi
  file=$(jq -r '(.slack // {}).token_file // empty | strings' <<<"$NOW_CFG")
  if [[ -n $file ]]; then
    if [[ $file == \~/* ]]; then file=$HOME/${file:2}; fi
    [[ -f $file && -r $file ]] ||
      { _slack_fail "slack.token_file names no readable file — write the token to a file, run chmod 600 on it, and put its path there"; return 1; }
    mode=$(_slack_mode "$file")
    # Readable by its owner alone: a token any local user can read is a token
    # any local user holds.
    [[ $mode == 600 || $mode == 400 ]] ||
      { _slack_fail "slack.token_file $file is mode ${mode:-unknown}, readable by others — run: chmod 600 $file"; return 1; }
    IFS= read -r _SLACK_T <"$file" || true
    _SLACK_T=${_SLACK_T//[[:space:]]/}
    [[ -n $_SLACK_T ]] || { _slack_fail "slack.token_file $file is empty — put the token on its first line"; return 1; }
    return 0
  fi
  _slack_fail "no Slack token — set ORGAMI_SLACK_TOKEN${env:+ or $env}, or name a mode-600 file as slack.token_file in the team file"
  return 1
}

# _slack_why <error> <needed> — Slack's error string, with what to do about it.
_slack_why() {
  case $1 in
    not_authed | invalid_auth | token_revoked | token_expired | account_inactive)
      printf '%s — the token was refused; check ORGAMI_SLACK_TOKEN, slack.token_env or slack.token_file' "$1" ;;
    channel_not_found)
      printf 'channel_not_found — check now.slack.channel, and that the app is a member of it' ;;
    not_in_channel)
      printf 'not_in_channel — invite the app to the channel' ;;
    missing_scope)
      printf 'missing_scope (needs %s) — add channels:history, or groups:history for a private channel, to the app' "${2:-a scope}" ;;
    *) printf '%s — Slack refused the request' "${1:-unreadable answer}" ;;
  esac
}

# _slack_call <method> <query> <body file> — one Web API GET. Status 0 when
# Slack said ok; 2 when it asked to slow down (_SLACK_RETRY holds its seconds);
# 1 otherwise, with the reason in _SLACK_ERR. Never retries.
_slack_call() {
  local method=$1 query=$2 out=$3 hdr code rc=0 err needed
  hdr=$(mktemp "$_SLACK_TMP/h.XXXXXX")
  _SLACK_CALLS=$((_SLACK_CALLS + 1))
  code=$(curl -sS --connect-timeout 10 --max-time 15 -D "$hdr" -o "$out" -w '%{http_code}' -H @- \
    "$SLACK_API/$method${query:+?$query}" 2>"$hdr.err" <<<"Authorization: Bearer $_SLACK_T") || rc=$?
  if ((rc == 28)); then
    _SLACK_ERR="no answer from slack.com within 15 s"
    return 1
  elif ((rc != 0)); then
    _SLACK_ERR="curl exited $rc reaching slack.com — check the network"
    return 1
  fi
  if [[ $code == 429 ]]; then
    _SLACK_RETRY=$(grep -i '^retry-after:' "$hdr" | tr -dc '0-9' || true)
    _SLACK_RETRY=${_SLACK_RETRY:-60}
    return 2
  fi
  [[ $code == 200 ]] || { _SLACK_ERR="slack.com answered HTTP $code to $method"; return 1; }
  jq -e '.ok == true' "$out" >/dev/null 2>&1 && return 0
  err=$(jq -r '.error // empty | strings' "$out" 2>/dev/null || true)
  if [[ $err == ratelimited ]]; then
    _SLACK_RETRY=60
    return 2
  fi
  needed=$(jq -r '.needed // empty | strings' "$out" 2>/dev/null || true)
  _SLACK_ERR="$method: $(_slack_why "$err" "$needed")"
  return 1
}

_slack_channel() {
  local c
  c=$(jq -r '(.slack // {}).channel // empty | strings' <<<"$NOW_CFG")
  [[ $c =~ ^[A-Z0-9]{2,}$ ]] ||
    { _slack_fail "slack.channel must be a channel id such as C0123ABCD, not '$c' — the name is not enough"; return 1; }
  printf '%s' "$c"
}

# _slack_set_stamp <read_epoch> <backoff_epoch|null>
_slack_set_stamp() {
  local d tmp
  d=$(_slack_state_dir)
  (umask 077 && mkdir -p "$d")
  tmp=$(mktemp "$d/.slack-read.XXXXXX")
  jq -n --argjson r "$1" --argjson b "${2:-null}" '{read_epoch: $r, backoff_until: $b}' >"$tmp" &&
    mv "$tmp" "$(_slack_stamp)" || rm -f "$tmp"
}

# _slack_people — the configured people and those learned before, as
# lib/now.sh's _now_people reads them, for naming <@U…> mentions.
_slack_people() {
  local learned=/dev/null
  [[ -f $NOW_DIR/people.json ]] && learned=$NOW_DIR/people.json
  jq -c --argjson cfg "$NOW_CFG" --slurpfile l "$learned" -n '
    [($cfg.people // [])[]? | select(type == "object")]
    + [($l[0] // [])[]? | select(type == "object")]' 2>/dev/null || echo '[]'
}

_slack_repos() {
  if declare -F now_repos >/dev/null; then
    (now_repos) 2>/dev/null && return 0
  fi
  jq -c '[.repos[]? | strings]' <<<"$NOW_CFG"
}

# _slack_reuse <outdir> <prev> <why> <channel> — the last reading of the same
# channel stands in for this one: its declarations and its own read_epoch,
# marked `reused: true` with the reason beside it. Silent and status 0, because
# it is not a failure: lib/now.sh says "Slack read N min ago" from read_epoch.
# Status 1, with the reason on stderr, when there is none to stand in.
_slack_reuse() {
  local outdir=$1 prev=$2 why=$3 channel=$4
  if [[ -n $prev ]] && jq -e --arg c "$channel" '.channel == $c' "$prev" >/dev/null 2>&1; then
    jq --arg w "$why" '. + {reused: true, reused_reason: $w}' "$prev" >"$outdir/slack.json" && return 0
  fi
  _slack_fail "$why"
  return 1
}

# now_collect_slack <outdir> — writes <outdir>/slack.json:
#   {ok, read_at, read_epoch, channel, workspace_url, calls, backoff_until,
#    partial, counts, declarations, people_learned}
# and keeps a copy as cache/now/slack.json, which the next read starts from.
# Within the floor or a Slack backoff it reads nothing and hands back the last
# reading instead (_slack_reuse), status 0 and silent. Returns 1 with one line
# on stderr when it could read nothing and has nothing to hand back.
#
# _SLACK_WS, when set, is the workspace URL an auth.test just answered: the
# setup check passes it so its first read does not ask again.
now_collect_slack() {
  local outdir=$1 now channel days state=$NOW_DIR/slack.json prev="" stamp last=0 boff=0
  local ws="" page=0 cursor="" rc q oldest repos people reading=/dev/null refs t i tmp
  local backoff=null partial=false wanted prinfo='{}' ans
  local -a args
  now=$(now_epoch)
  channel=$(_slack_channel) || return 1
  [[ -f $state ]] && jq -e 'type == "object" and (.declarations | type) == "array"' "$state" >/dev/null 2>&1 && prev=$state

  stamp=$(_slack_stamp)
  if [[ -f $stamp ]]; then
    last=$(jq -r '.read_epoch // 0 | numbers' "$stamp" 2>/dev/null || echo 0)
    boff=$(jq -r '.backoff_until // 0 | numbers' "$stamp" 2>/dev/null || echo 0)
  fi
  last=${last:-0} boff=${boff:-0}
  if ((boff > now)); then
    _slack_reuse "$outdir" "$prev" "rate limited by Slack until $(jq -rn --argjson e "$boff" '$e | todate') — read again after that" "$channel"
    return
  fi
  if ((now - last < SLACK_FLOOR)); then
    _slack_reuse "$outdir" "$prev" "Slack was read $((now - last)) s ago on this machine — one read per $SLACK_FLOOR s; the next refresh reads it" "$channel"
    return
  fi

  _slack_token || return 1
  # The stamp goes down before the first call: a read that fails still counts
  # against Slack's limit, and a second refresh started meanwhile must wait.
  _slack_set_stamp "$now" null
  _SLACK_TMP=$(mktemp -d "$outdir/.slack.XXXXXX")
  _SLACK_CALLS=0

  [[ -n $prev ]] && ws=$(jq -r '.workspace_url // empty | strings' "$prev")
  [[ -n $ws ]] || ws=${_SLACK_WS-}
  if [[ -z $ws ]]; then
    rc=0
    _slack_call auth.test "" "$_SLACK_TMP/auth.json" || rc=$?
    if ((rc == 2)); then
      _slack_set_stamp "$now" "$((now + _SLACK_RETRY))"
      rm -rf "$_SLACK_TMP"
      _slack_reuse "$outdir" "$prev" "rate limited by Slack for $_SLACK_RETRY s — not retried" "$channel"
      return
    fi
    ((rc == 0)) || { rm -rf "$_SLACK_TMP"; _slack_fail "$_SLACK_ERR"; return 1; }
    ws=$(jq -r '.url // empty | strings' "$_SLACK_TMP/auth.json")
  fi

  days=$(jq -r '((.slack // {}).days // 3) | numbers | floor' <<<"$NOW_CFG" 2>/dev/null || echo 3)
  [[ $days =~ ^[0-9]+$ && $days -ge 1 ]] || days=3
  oldest=$((now - days * 86400))
  # At most three pages of 200: a channel busier than 600 messages in its
  # window is read as far as that and said to be partial.
  while ((page < 3)); do
    page=$((page + 1))
    q="channel=$channel&oldest=$oldest&limit=200"
    [[ -z $cursor ]] || q="$q&cursor=$(jq -rn --arg c "$cursor" '$c | @uri')"
    rc=0
    _slack_call conversations.history "$q" "$_SLACK_TMP/history-$page.json" || rc=$?
    if ((rc == 2)); then
      backoff=$((now + _SLACK_RETRY))
      _slack_set_stamp "$now" "$backoff"
      if ((page == 1)); then
        rm -rf "$_SLACK_TMP"
        _slack_reuse "$outdir" "$prev" "rate limited by Slack for $_SLACK_RETRY s — not retried" "$channel"
        return
      fi
      rm -f "$_SLACK_TMP/history-$page.json"
      partial=true
      break
    fi
    ((rc == 0)) || { rm -rf "$_SLACK_TMP"; _slack_fail "$_SLACK_ERR"; return 1; }
    cursor=$(jq -r 'if .has_more == true then .response_metadata.next_cursor // empty else empty end' \
      "$_SLACK_TMP/history-$page.json")
    [[ -n $cursor ]] || break
    ((page < 3)) || partial=true
  done
  jq -s '[.[].messages[]?]' "$_SLACK_TMP"/history-*.json >"$_SLACK_TMP/history.json"

  repos=$(_slack_repos)
  people=$(_slack_people)
  [[ -f $NOW_DIR/now.json ]] && jq -e '.work | type == "array"' "$NOW_DIR/now.json" >/dev/null 2>&1 &&
    reading=$NOW_DIR/now.json

  # The context every jq step below shares. The history and replies are files:
  # a busy channel does not fit in an argument.
  _slack_in() {
    jq -n --argjson cfg "$NOW_CFG" --arg org "$ORG" --argjson repos "$repos" --arg channel "$channel" \
      --arg ws "$ws" --argjson now "$now" --argjson people "$people" --argjson prinfo "$prinfo" \
      --slurpfile h "$_SLACK_TMP/history.json" --slurpfile r "$_SLACK_TMP/replies.json" \
      --slurpfile p "${prev:-/dev/null}" --slurpfile w "$reading" '
      {cfg: $cfg, org: $org, repos: $repos, channel: $channel, workspace: $ws, now: $now,
       people: $people, prinfo: $prinfo, history: $h[0], replies: ($r[0] // {}), prev: ($p[0] // null),
       reading: [($w[0].work // [])[]? | {type, repo, number, branch, author}]}' >"$_SLACK_TMP/in.json"
  }
  echo '{}' >"$_SLACK_TMP/replies.json"
  _slack_in

  # One conversations.replies per open declaration whose thread moved, newest
  # first, eight at most; a thread read before and quiet since is not read again.
  wanted=$(jq -r -L "$ROOT/lib" 'include "slack"; slack_wanted_replies(.)[]' "$_SLACK_TMP/in.json")
  i=0
  while IFS= read -r t; do
    [[ -n $t ]] || continue
    i=$((i + 1))
    rc=0
    _slack_call conversations.replies "channel=$channel&ts=$t&limit=200" "$_SLACK_TMP/replies-$i.json" || rc=$?
    if ((rc == 2)); then
      backoff=$((now + _SLACK_RETRY))
      _slack_set_stamp "$now" "$backoff"
      partial=true
      break
    fi
    # A thread that cannot be read keeps what was read of it before.
    ((rc == 0)) || continue
    tmp=$(mktemp "$_SLACK_TMP/r.XXXXXX")
    jq --arg t "$t" --slurpfile m "$_SLACK_TMP/replies-$i.json" '. + {($t): ($m[0].messages // [])}' \
      "$_SLACK_TMP/replies.json" >"$tmp" && mv "$tmp" "$_SLACK_TMP/replies.json"
  done <<<"$wanted"
  _slack_in

  # The pull requests the declarations name, in one read-only lookup: their
  # state says which declarations went stale, their author which GitHub login
  # a Slack id belongs to. Best effort — without it the declarations still join.
  refs=$(jq -c -L "$ROOT/lib" 'include "slack"; slack_pr_refs(.)' "$_SLACK_TMP/in.json")
  if [[ $refs != '[]' ]] && command -v gh >/dev/null 2>&1; then
    args=(api graphql -f "query=$(jq -r -L "$ROOT/lib" 'include "slack"; slack_pr_query(.)' <<<"$refs")" -f "o=$ORG")
    while IFS=$'\t' read -r i t q; do
      args+=(-f "r$i=$t" -F "n$i=$q")
    done < <(jq -r 'to_entries[] | [.key, .value.repo, .value.number] | @tsv' <<<"$refs")
    # GitHub answers the PRs it found even when one is missing, and exits 1.
    ans=$(run_with_timeout 30 gh "${args[@]}" </dev/null 2>/dev/null || true)
    prinfo=$(jq -c -L "$ROOT/lib" --argjson refs "$refs" 'include "slack"; slack_pr_info($refs)' <<<"$ans" 2>/dev/null) ||
      prinfo='{}'
    [[ -n $prinfo ]] || prinfo='{}'
    _slack_in
  fi

  tmp=$(mktemp "$NOW_DIR/.slack.XXXXXX")
  if ! jq -L "$ROOT/lib" --rawfile secrets_tsv "$SECRETS_TSV" \
    --argjson calls "$_SLACK_CALLS" --argjson backoff "$backoff" --argjson partial "$partial" "
    include \"slack\";
    $(secrets_jq_defs)
    . as \$in
    | slack_build(\$in; secrets_redact) as \$b
    | {ok: true, read_at: (\$in.now | todate), read_epoch: \$in.now, channel: \$in.channel,
       workspace_url: (if \$in.workspace == \"\" then null else \$in.workspace | rtrimstr(\"/\") end),
       calls: \$calls, backoff_until: (if \$backoff == null then null else \$backoff | todate end),
       partial: \$partial, counts: \$b.counts,
       declarations: \$b.declarations, people_learned: \$b.people_learned}" \
    "$_SLACK_TMP/in.json" >"$tmp"; then
    rm -f "$tmp"
    rm -rf "$_SLACK_TMP"
    _slack_fail "the Slack messages were read but could not be parsed"
    return 1
  fi
  chmod 600 "$tmp"
  mv "$tmp" "$state"
  cp "$state" "$outdir/slack.json"
  rm -rf "$_SLACK_TMP"
  return 0
}

# now_slack_check — at `now --setup`: the token is accepted, and the channel
# is read for real, through now_collect_slack, so cache/now/slack.json holds
# the declarations before the first refresh. That refresh then falls within
# the 120 s floor and reuses them; a check that read one message would leave
# it nothing to reuse, and a new team's first reading would say Slack was not
# read. Says what it found on stderr; status 1 when Slack cannot be read,
# which setup reports without failing.
now_slack_check() {
  local channel rc ws who d line now last=0
  channel=$(_slack_channel) || return 1
  _slack_token || return 1
  _SLACK_TMP=$(mktemp -d)
  _SLACK_CALLS=0
  rc=0
  _slack_call auth.test "" "$_SLACK_TMP/auth.json" || rc=$?
  if ((rc != 0)); then
    ((rc == 2)) && _SLACK_ERR="rate limited by Slack for $_SLACK_RETRY s — try again later"
    log "slack: $_SLACK_ERR"
    rm -rf "$_SLACK_TMP"
    return 1
  fi
  ws=$(jq -r '.url // empty | strings' "$_SLACK_TMP/auth.json")
  who=$(jq -r '.user // .bot_id // "?"' "$_SLACK_TMP/auth.json")
  rm -rf "$_SLACK_TMP"
  log "slack: token accepted for ${ws:-?} as $who"

  # Read on this machine moments ago, for another company or an earlier setup
  # whose reading is gone: there is nothing to reuse and no read allowed yet.
  # The token is good, which is what this check can still say.
  now=$(now_epoch)
  [[ -f $(_slack_stamp) ]] && last=$(jq -r '.read_epoch // 0 | numbers' "$(_slack_stamp)" 2>/dev/null || echo 0)
  if ((now - ${last:-0} < SLACK_FLOOR)) &&
    ! jq -e --arg c "$channel" '.channel == $c and (.declarations | type) == "array"' "$NOW_DIR/slack.json" >/dev/null 2>&1; then
    log "slack: $channel was read $((now - ${last:-0})) s ago — the next refresh reads it"
    return 0
  fi

  (umask 077 && mkdir -p "$NOW_DIR")
  d=$(mktemp -d)
  rc=0
  # A subshell: the reader sets its own globals and helpers, and a failure in
  # it must stay a status here, not end setup.
  (_SLACK_WS=$ws now_collect_slack "$d") 2>"$d/err" || rc=$?
  if ((rc != 0)); then
    while IFS= read -r line; do [[ -z $line ]] || log "slack: $line"; done <"$d/err"
    rm -rf "$d"
    return 1
  fi
  line=$(jq -r --argjson now "$(now_epoch)" '
    if .reused == true then
      "\(.channel) was read \(($now - (.read_epoch // $now)) | floor) s ago — \(.declarations | length) declarations kept, the next refresh uses them"
    else
      "\(.channel) readable — \(.declarations | length) declarations not marked done, cached for the first refresh"
    end' "$d/slack.json" 2>/dev/null) || line="$channel readable"
  rm -rf "$d"
  log "slack: $line"
}
