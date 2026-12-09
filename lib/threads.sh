# shellcheck shell=bash
# orgami threads — the threads you opened in the agents' Slack channel, once
# they are finished, read back for anything a teammate should not have to
# rediscover. What survives is a note draft, held in notes/draft for a person
# to keep or drop with `orgami drafts`; nothing here publishes, posts or reacts.
#
# Run by hand only: no hook, timer or refresh calls it. Reads Slack and nothing
# else — pull request threads are what `decisions` already mines. Needs the
# Slack reader's config (now.slack, from the team file) and lib/slack.sh for
# the token and the calls; lib/threads.jq does the reading.
#
# Every message is redacted before the model sees it, every note must cite the
# messages it comes from, and the links are built here from those citations.

declare -F now_load >/dev/null || source "$ROOT/lib/now.sh"
declare -F notes_screen >/dev/null || source "$ROOT/lib/notes.sh"
declare -F autonote_write >/dev/null || source "$ROOT/lib/autonote.sh"
declare -F secrets_jq_defs >/dev/null || source "$ROOT/lib/secrets.sh"

THREADS_USAGE='orgami threads [--since <N>d] [--dry-run] [--json]'

# Threads read per run. Slack holds apps outside its Marketplace to about one
# conversations.replies a minute, so a long backlog is read over several runs
# rather than in one burst that is refused halfway.
THREADS_MAX=8

threads_usage() {
  cat <<USAGE
usage: $THREADS_USAGE

Reads the declarations you posted in the Slack channel now.slack.channel names,
and each thread that is finished — the done reaction is on it, or nobody wrote
in it for 24 hours — is handed to the model, redacted, for facts or decisions
the code does not show. Each one that cites the messages it came from becomes
a note draft; keep or drop them with: orgami drafts

  --since <N>d   threads opened in the last N days (default 7d)
  --dry-run      print what would be drafted; write no draft and no state
  --json         the result as JSON

A thread is read once. Which ones were is kept in cache/now/threads-done.json.
One whose notes could not be written is read again next run.
USAGE
}

# _threads_state_set <file> <key> <json> — one thread marked read, written
# beside the state and moved over it.
_threads_state_set() {
  local f=$1 key=$2 val=$3 tmp src=/dev/null
  [[ -f $f ]] && jq -e 'type == "object"' "$f" >/dev/null 2>&1 && src=$f
  tmp=$(mktemp "$NOW_DIR/.threads.XXXXXX")
  if jq -n -L "$ROOT/lib" --slurpfile s "$src" --arg k "$key" --argjson v "$val" --argjson now "$(now_epoch)" '
      include "threads"; ($s[0] // {}) + {($k): $v} | threads_state_prune($now)' >"$tmp"; then
    chmod 600 "$tmp"
    mv "$tmp" "$f"
  else
    rm -f "$tmp"
    log "could not record that $key was read — it will be read again"
  fi
}

# _threads_company — in a checkout, the company that watches it, as near
# picks it; elsewhere the default.
_threads_company() {
  local top slug
  [[ -z ${ORGAMI_COMPANY:-} ]] || return 0
  top=$(git rev-parse --show-toplevel 2>/dev/null) || return 0
  slug=$(now_origin_slug "$top" 2>/dev/null) || return 0
  now_pick_company "${slug#*/}" "${slug%%/*}" 2>/dev/null || true
}

cmd_threads() {
  local days=7 dry=false json=false
  while [[ $# -gt 0 ]]; do
    case $1 in
      -h | --help) threads_usage; return 0 ;;
      --since) need_arg "$1" $#; days=$2; shift 2 ;;
      --since=*) days=${1#--since=}; shift ;;
      --dry-run) dry=true; shift ;;
      --json) json=true; shift ;;
      *) die "unknown argument: $1 — see: orgami threads --help" ;;
    esac
  done
  days=${days%d}
  [[ $days =~ ^[0-9]+$ && $days -ge 1 && $days -le 90 ]] ||
    die "--since takes a number of days between 1 and 90, such as 7d"

  _threads_company
  now_load
  now_require
  [[ -f $ROOT/lib/slack.sh ]] || die "this orgami has no Slack reader — update it: orgami update"
  [[ -n $(jq -r '(.slack // {}).channel // empty | strings' <<<"$NOW_CFG") ]] ||
    die "no Slack channel set for $COMPANY — add a slack block to the team file, then: orgami now --setup --from <file>"
  declare -F now_collect_slack >/dev/null || source "$ROOT/lib/slack.sh"

  local me people slack_id
  me=$(jq -r '.me // empty | strings' <<<"$NOW_CFG")
  [[ -n $me ]] || die "now.me is not set, so your declarations cannot be told from the others — run: orgami now --setup --me <github-login>"
  people=$(_slack_people)
  slack_id=$(jq -r --argjson cfg "$NOW_CFG" -L "$ROOT/lib" -n 'include "threads"; threads_me_slack($cfg; $cfg.people // []) // empty')
  [[ -n $slack_id ]] ||
    die "no Slack id for $me — add {\"name\": …, \"login\": \"$me\", \"slack\": \"U…\"} to people in the team file, then: orgami now --setup --from <file>"

  # Before anything is read: a run that cannot reach the model would spend
  # Slack's rate limit on nothing.
  command -v claude >/dev/null ||
    die "a thread is read by the claude CLI (Claude Code), which is not on PATH — install it: curl -fsSL https://claude.ai/install.sh | bash"
  [[ -r $SECRETS_TSV ]] || die "the credential list $SECRETS_TSV is missing, and no thread is sent to a model unredacted — reinstall orgami"
  local model
  model=$(cfg note_model claude-sonnet-5)

  local now stamp last=0 boff=0 channel
  now=$(now_epoch)
  channel=$(_slack_channel 2>&1) || die "$channel"
  stamp=$(_slack_stamp)
  if [[ -f $stamp ]]; then
    last=$(jq -r '.read_epoch // 0 | numbers' "$stamp" 2>/dev/null || echo 0)
    boff=$(jq -r '.backoff_until // 0 | numbers' "$stamp" 2>/dev/null || echo 0)
  fi
  last=${last:-0} boff=${boff:-0}
  ((boff <= now)) ||
    die "Slack asked this machine to slow down until $(jq -rn --argjson e "$boff" '$e | todate') — run it again after that"
  ((now - last >= SLACK_FLOOR)) ||
    die "Slack was read $((now - last)) s ago on this machine, and is read at most once per $SLACK_FLOOR s — run it again in $((SLACK_FLOOR - (now - last))) s"

  # Before Slack or the model is spent: a draft that cannot be written is a
  # model call thrown away.
  if [[ $dry == false ]]; then
    mkdir -p "$DIR/notes/draft" 2>/dev/null && [[ -w $DIR/notes/draft ]] ||
      die "cannot write drafts in $DIR/notes/draft — check that the docs checkout is writable"
  fi

  local work
  work=$(mktemp -d)
  # shellcheck disable=SC2064  # the path is fixed now; it must be the one removed
  trap "rm -rf '$work'" EXIT
  _SLACK_TMP=$work
  _SLACK_CALLS=0
  _slack_token 2>"$work/token.err" || die "$(cat "$work/token.err")"
  # Down before the first call, as the reader does: a read that fails still
  # counts against Slack's limit.
  _slack_set_stamp "$now" null

  local ws="" rc
  [[ -f $NOW_DIR/slack.json ]] && ws=$(jq -r '.workspace_url // empty | strings' "$NOW_DIR/slack.json" 2>/dev/null)
  if [[ -z $ws ]]; then
    rc=0
    _slack_call auth.test "" "$work/auth.json" || rc=$?
    ((rc != 2)) || { _slack_set_stamp "$now" "$((now + _SLACK_RETRY))"; die "rate limited by Slack for $_SLACK_RETRY s — run it again after that"; }
    ((rc == 0)) || die "$_SLACK_ERR"
    ws=$(jq -r '.url // empty | strings' "$work/auth.json")
  fi
  # A note cites its messages by link, and the link needs the workspace.
  [[ -n $ws ]] || die "Slack did not say which workspace the token is for, so no message could be linked — check the token with: orgami now --setup"

  local since page=0 cursor="" q partial=false
  since=$((now - days * 86400))
  while ((page < 3)); do
    page=$((page + 1))
    q="channel=$channel&oldest=$since&limit=200"
    [[ -z $cursor ]] || q="$q&cursor=$(jq -rn --arg c "$cursor" '$c | @uri')"
    rc=0
    _slack_call conversations.history "$q" "$work/history-$page.json" || rc=$?
    if ((rc == 2)); then
      _slack_set_stamp "$now" "$((now + _SLACK_RETRY))"
      ((page > 1)) || die "rate limited by Slack for $_SLACK_RETRY s — run it again after that"
      rm -f "$work/history-$page.json"
      partial=true
      break
    fi
    ((rc == 0)) || die "$_SLACK_ERR"
    cursor=$(jq -r 'if .has_more == true then .response_metadata.next_cursor // empty else empty end' "$work/history-$page.json")
    [[ -n $cursor ]] || break
    ((page < 3)) || partial=true
  done
  jq -s '[.[].messages[]?]' "$work"/history-*.json >"$work/history.json"

  # The state and the messages go to jq as files: an argument over 128 KiB is
  # refused by the kernel, and both grow with the channel.
  local state=$NOW_DIR/threads-done.json processed=/dev/null repos known
  [[ -f $state ]] && jq -e 'type == "object"' "$state" >/dev/null 2>&1 && processed=$state
  repos=$(_slack_repos)
  # The repositories a note may name: the map's, and the ones now watches,
  # which a team that never ran a scan still has.
  known=$(jq -c --argjson r "$repos" '. + $r | unique' <<<"$(_now_map_names "$DIR")")
  jq -n --argjson cfg "$NOW_CFG" --arg org "$ORG" --argjson repos "$repos" --arg channel "$channel" \
    --arg ws "$ws" --argjson people "$people" --slurpfile processed "$processed" \
    --slurpfile h "$work/history.json" '
    {cfg: $cfg, org: $org, repos: $repos, channel: $channel, workspace: $ws,
     people: $people, processed: ($processed[0] // {}), history: $h[0]}' >"$work/in.json"

  local due
  due=$(jq -c -L "$ROOT/lib" --arg me "$slack_id" --argjson since "$since" --argjson now "$now" '
    include "slack"; include "threads";
    threads_due([_slack_decls(. + {replies: {}, prev: null}; .)[]]; .; $me; $since; $now)' "$work/in.json") ||
    die "the channel was read but its messages could not be parsed"
  local n_due n_open n_done
  n_due=$(jq '[.[] | select(.why == "due")] | length' <<<"$due")
  n_open=$(jq '[.[] | select(.why == "open")] | length' <<<"$due")
  n_done=$(jq '[.[] | select(.why == "processed")] | length' <<<"$due")
  log "$channel: $(jq length <<<"$due") of your declarations in ${days} d — $n_due finished and unread, $n_open still open, $n_done read before"

  _THREADS_IN=$work/in.json _THREADS_MODEL=$model _THREADS_KNOWN=$known
  _THREADS_DRY=$dry _THREADS_CHANNEL=$channel
  local results="$work/results.jsonl" ts url i=0 left=0 limited=""
  : >"$results"
  while IFS=$'\t' read -r ts url; do
    [[ -n $ts ]] || continue
    if [[ -n $limited ]] || ((i >= THREADS_MAX)); then
      left=$((left + 1))
      continue
    fi
    i=$((i + 1))
    rc=0
    _slack_call conversations.replies "channel=$channel&ts=$ts&limit=200" "$work/replies-$i.json" || rc=$?
    if ((rc == 2)); then
      _slack_set_stamp "$now" "$((now + _SLACK_RETRY))"
      limited=$_SLACK_RETRY
      left=$((left + 1))
      continue
    fi
    if ((rc != 0)); then
      # Not marked: a thread that could not be read is read next time.
      log "$url: $_SLACK_ERR — left for the next run"
      jq -nc --arg ts "$ts" --arg url "$url" --arg e "$_SLACK_ERR" '{ts: $ts, url: $url, status: "unreadable", why: $e, drafts: [], dropped: []}' >>"$results"
      continue
    fi
    _threads_one "$ts" "$url" "$work/replies-$i.json" >>"$results"
  done < <(jq -r '.[] | select(.why == "due") | [.ts, (.url // "")] | @tsv' <<<"$due")

  local all
  printf '%s\n' "$due" >"$work/due.json"
  all=$(jq -s -c --arg channel "$channel" --argjson days "$days" --argjson dry "$dry" --argjson left "$left" \
    --argjson partial "$partial" --arg limited "$limited" --arg me "$me" --slurpfile d "$work/due.json" '
    $d[0] as $due |
    {channel: $channel, since_days: $days, me: $me, dry_run: $dry,
     declarations: ($due | length),
     open: ([$due[] | select(.why == "open")] | length),
     read_before: ([$due[] | select(.why == "processed")] | length),
     threads: ., left: $left, history_partial: $partial,
     rate_limited_for: (if $limited == "" then null else ($limited | tonumber) end)}' "$results")

  if [[ $json == true ]]; then
    printf '%s\n' "$all"
  elif [[ $dry == true ]]; then
    jq -r '.threads[] | select(.drafts | length > 0) | .url as $u | .drafts[]
           | "--- would draft, from \($u)\n" + ((["repo: \(.repo)" | select(. != "repo: ")] + ["tags: [\(.tag)]"] + .front) | join("\n"))
             + "\n\n" + .body + "\n"' <<<"$all"
  else
    jq -r '.threads[].drafts[].file // empty' <<<"$all"
  fi

  local drafted dropped none
  drafted=$(jq '[.threads[].drafts[]] | length' <<<"$all")
  dropped=$(jq '[.threads[].dropped[]] | length' <<<"$all")
  none=$(jq '[.threads[] | select(.status == "none")] | length' <<<"$all")
  log "$i thread(s) read: $drafted note(s) $([[ $dry == true ]] && echo "would be drafted" || echo drafted), $dropped dropped, $none with nothing worth a note"
  [[ -z $limited ]] || log "Slack asked to slow down for $limited s — $left thread(s) left for the next run"
  [[ -n $limited ]] || ((left == 0)) || log "$left more thread(s) left for the next run — $THREADS_MAX are read at a time"
  [[ $partial == false ]] || log "the channel holds more than 600 messages in ${days} d — only the newest were read"
  if [[ $dry == false ]] && ((drafted > 0)); then
    log "held for review — keep or drop them with: orgami drafts"
  fi
  return 0
}

# _threads_one <ts> <url> <replies file> — one thread through the model, its
# notes drafted (or, on a dry run, only described). One JSON line on stdout:
# {ts, url, status, drafts, dropped}. Marks the thread read unless the model
# gave no usable answer or a note could not be written, so either is tried
# again next run.
_threads_one() {
  local ts=$1 url=$2 replies=$3 msgs transcript out parsed status
  # The messages stay in a file: a long thread does not fit in an argument.
  msgs=$(mktemp "$_SLACK_TMP/msgs.XXXXXX")
  # Redacted here, in the program that reads the messages, before the text is
  # cut, shown or sent anywhere.
  jq -c -L "$ROOT/lib" --rawfile secrets_tsv "$SECRETS_TSV" --arg ts "$ts" --slurpfile r "$replies" "
    include \"threads\";
    $(secrets_jq_defs)
    threads_messages(.; \$ts; (\$r[0].messages // [])) | map(.text |= (secrets_redact | threads_cut))" "$_THREADS_IN" >"$msgs" ||
    : >"$msgs"
  if ! jq -e 'length > 0' "$msgs" >/dev/null 2>&1; then
    log "${url:-$ts}: its messages could not be read or redacted — left for the next run"
    jq -nc --arg ts "$ts" --arg url "$url" '{ts: $ts, url: $url, status: "unreadable", why: "messages unreadable", drafts: [], dropped: []}'
    return 0
  fi
  transcript=$(jq -r -L "$ROOT/lib" 'include "threads"; threads_transcript' "$msgs")

  out=$( {
    cat "$ROOT/prompts/threads.md"
    printf '\n\nTHE THREAD\n"""\n%s\n"""\n' "$transcript"
  } | model_call "$_THREADS_MODEL" 2>/dev/null || true)

  if [[ $out == NONE* ]]; then
    status=none
    parsed='{"notes": [], "dropped": []}'
  elif model_output_ok "$out" '^[[:space:]]*REPO:'; then
    parsed=$(jq -Rs -c -L "$ROOT/lib" --slurpfile msgs "$msgs" --argjson repos "$_THREADS_KNOWN" \
      'include "threads"; threads_parse($msgs[0]; $repos)' <<<"$out") || parsed=""
  fi
  if [[ -z ${parsed:-} ]]; then
    log "${url:-$ts}: no usable answer from the model — left for the next run"
    jq -nc --arg ts "$ts" --arg url "$url" '{ts: $ts, url: $url, status: "no answer", drafts: [], dropped: []}'
    return 0
  fi

  local thread note draft body file id dest=$DIR/notes/draft drafts='[]' dropped unwritten=0
  thread=$(jq -nc --arg ts "$ts" --arg url "$url" '{ts: $ts, url: (if $url == "" then null else $url end)}')
  dropped=$(jq -c '.dropped' <<<"$parsed")
  while IFS= read -r note; do
    [[ -n $note ]] || continue
    draft=$(jq -c -L "$ROOT/lib" -n --argjson t "$thread" --slurpfile m "$msgs" --argjson n "$note" \
      'include "threads"; threads_draft($t; $m[0]; $n)')
    body=$(jq -r '.body' <<<"$draft")
    # The same screen as a note written by hand, over everything that would be
    # published: the body and the lines naming where it came from.
    if ! notes_screen "$body
$(jq -r '.front | join("\n")' <<<"$draft")" "$COMPANY" >/dev/null 2>&1; then
      dropped=$(jq -c --argjson d "$draft" '. + [{why: "refused by the credential screen", from: $d.from, text: ""}]' <<<"$dropped")
      continue
    fi
    file=""
    if [[ $_THREADS_DRY == false ]]; then
      local -a front=()
      mapfile -t front < <(jq -r '.front[]' <<<"$draft")
      file=$(autonote_write "$dest" "$body" "$(jq -r '.repo' <<<"$draft")" "" "$(jq -r '.tag' <<<"$draft")" "${front[@]}") || file=""
      if [[ -z $file ]]; then
        log "${url:-$ts}: a draft could not be written in $dest"
        dropped=$(jq -c --argjson d "$draft" '. + [{why: "could not be written", from: $d.from, text: ""}]' <<<"$dropped")
        unwritten=$((unwritten + 1))
        continue
      fi
    fi
    id=""
    [[ -z $file ]] || id=$(basename "$file" .md)
    drafts=$(jq -c --argjson d "$draft" --arg f "$file" --arg id "$id" \
      '. + [$d + (if $f == "" then {} else {file: $f, id: $id} end) | del(.cited)]' <<<"$drafts")
  done < <(jq -c '.notes[]' <<<"$parsed")

  status=${status:-$([[ $(jq length <<<"$drafts") -gt 0 ]] && echo drafted || echo "nothing kept")}
  # A note the model wrote and the disk refused is not lost: the thread stays
  # unread and the next run asks again. The drafts that were written stay, so
  # that run may write one twice; `orgami drafts` shows both, which is better
  # than a note nobody will see.
  if ((unwritten > 0)); then
    status="write failed"
    log "${url:-$ts}: $unwritten note(s) could not be written — the thread is left for the next run"
  elif [[ $_THREADS_DRY == false ]]; then
    _threads_state_set "$NOW_DIR/threads-done.json" "$_THREADS_CHANNEL:$ts" \
      "$(jq -nc --arg at "$(jq -rn --argjson e "$(now_epoch)" '$e | todate')" --arg s "$status" --argjson d "$drafts" \
        '{read_at: $at, result: $s, drafts: [$d[].id]}')"
  fi
  jq -nc --arg ts "$ts" --arg url "$url" --arg s "$status" --argjson d "$drafts" --argjson x "$dropped" \
    '{ts: $ts, url: (if $url == "" then null else $url end), status: $s, drafts: $d, dropped: $x}'
}
