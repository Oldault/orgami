# shellcheck shell=bash
# orgami say and orgami messages — one session telling another something
# ("I'm changing the scheduler tick signature, hold off on runtime.ts") where
# the rest of `now` already looks: a comment on the addressee's open pull
# request. GitHub is the only bus; there is no server and no daemon.
#
# `say` writes to GitHub, so it runs only by hand, asks unless --yes, and no
# hook and no MCP tool calls it: an agent posting by itself under a person's
# name is exactly what the confirmation is for. Its comment opens with a hidden
# marker so a refresh can tell a message from review chatter.
#
# `messages` reads the cached reading (`now --refresh` collects the marked
# comments with the open PRs), prints the ones for me quoted as another
# session's words, and marks them read in cache/now/messages.json (600).

# shellcheck source=/dev/null
declare -F _declare_pr_lookup >/dev/null || source "$ROOT/lib/declare.sh"
# shellcheck source=/dev/null
declare -F secrets_find >/dev/null || source "$ROOT/lib/secrets.sh"

SAY_USAGE='orgami say <PR-number | branch> "<text>" [--repo R] [--yes] [--dry-run] [--json]'
MESSAGES_USAGE='orgami messages [--all] [--json]'

# lib/now_collect.jq recognises a message by this, at the very start of the
# comment. Changing it means changing nc_say_open there too.
SAY_MARKER='<!-- orgami:say v1 -->'

# A message is a note to a teammate, not a document: long text goes in the PR.
SAY_MAX=4000

# Read state is forgotten after this long, unless the message is still in the
# reading: an entry for a comment nobody can see any more protects nothing.
MSG_KEEP_DAYS=90

# --- where am I -----------------------------------------------------------------------

# _msg_here — before now_load: the checkout I stand in, if any, picks the
# company as near does. Sets MSG_TOP and MSG_SLUG, empty outside a checkout.
_msg_here() {
  MSG_TOP="" MSG_SLUG=""
  MSG_TOP=$(git rev-parse --show-toplevel 2>/dev/null) || { MSG_TOP=""; return 0; }
  MSG_SLUG=$(now_origin_slug "$MSG_TOP") || { MSG_SLUG=""; return 0; }
  now_pick_company "${MSG_SLUG#*/}" "${MSG_SLUG%%/*}" || true
}

# _msg_resolve_here — after now_load: MSG_REPO (the watched repo of this
# checkout) and MSG_BRANCH (its branch), each empty when there is none. A
# checkout of another organization's repo is no checkout here.
_msg_resolve_here() {
  local r
  MSG_REPO="" MSG_BRANCH=""
  [[ -n $MSG_SLUG ]] || return 0
  [[ $(tr '[:upper:]' '[:lower:]' <<<"$ORG") == "$(tr '[:upper:]' '[:lower:]' <<<"${MSG_SLUG%%/*}")" ]] || return 0
  r=$(now_canonical_repo "${MSG_SLUG#*/}" 2>/dev/null) || return 0
  jq -e --arg r "$r" 'any(.[]; . == $r)' <<<"$(now_repos)" >/dev/null 2>&1 || return 0
  MSG_REPO=$r
  MSG_BRANCH=$(git -C "$MSG_TOP" symbolic-ref -q --short HEAD 2>/dev/null) || MSG_BRANCH=""
}

# --- local state ------------------------------------------------------------------------

# _msg_state — {read: {url: epoch}, sent: {url: epoch}}, from disk or empty. A
# file that does not parse counts as empty: the worst it costs is a message
# shown twice.
_msg_state() {
  local f=$NOW_DIR/messages.json
  if [[ -f $f ]] && json_test 'type == "object"' "$f"; then
    jq -c 'def obj: if type == "object" then . else {} end; {read: (.read | obj), sent: (.sent | obj)}' "$f"
  else
    echo '{"read":{},"sent":{}}'
  fi
}

# _msg_state_add <read|sent> <urls as a JSON array> — record them, now. Temp
# file and move, mode 600, like every file of the cache.
_msg_state_add() {
  local key=$1 urls=$2 f=$NOW_DIR/messages.json tmp reading=/dev/null
  [[ -f $NOW_DIR/now.json ]] && reading=$NOW_DIR/now.json
  tmp=$(mktemp "$NOW_DIR/.messages.XXXXXX") || return 1
  if jq -n --argjson s "$(_msg_state)" --arg k "$key" --argjson u "$urls" --argjson now "$(now_epoch)" \
    --argjson keep "$MSG_KEEP_DAYS" --slurpfile r "$reading" '
      ([($r[0].messages // [])[]? | .url? | strings] | map({(.): true}) | add // {}) as $live
      | def prune: with_entries(select((.value | type) == "number"
                                       and (.value > $now - $keep * 86400 or $live[.key] == true)));
      $s | .[$k] += ([$u[] | strings | {(.): $now}] | add // {})
      | .read |= prune | .sent |= prune' >"$tmp" 2>/dev/null; then
    chmod 600 "$tmp"
    mv "$tmp" "$f"
  else
    rm -f "$tmp"
    return 1
  fi
}

# --- orgami say ---------------------------------------------------------------------------

# _say_screen <text> — the screen a note goes through, worded for a message:
# lib/secrets.tsv, and the name of another client configured here. Only the
# kind and the first characters of a match are echoed: the refusal lands in a
# terminal or an agent's transcript.
_say_screen() {
  local text=$1 found kind near other org pat
  local -a problems=()
  if found=$(secrets_find <<<"$text"); then
    while IFS=$'\t' read -r kind near; do
      [[ -n $kind ]] && problems+=("looks like a credential ($kind): ${near:0:6}…")
    done <<<"$found"
  else
    # A screen that could not run is a refusal, never a pass.
    problems+=("the credential screen could not run — check that jq works and $SECRETS_TSV exists")
  fi
  while read -r other; do
    [[ -n $other && $other != "$COMPANY" ]] || continue
    org=$(jq -r '.org // empty' "$(company_dir "$other")/config.json" 2>/dev/null)
    for pat in "$other" "$org"; do
      [[ -n $pat && ${#pat} -ge 3 ]] || continue
      grep -qiE -- "(^|[^A-Za-z0-9-])$pat([^A-Za-z0-9-]|$)" <<<"$text" &&
        problems+=("mentions another client you have configured here: $pat")
    done
  done < <(companies)
  ((${#problems[@]} == 0)) && return 0
  {
    echo "orgami: not posted — the message:"
    printf '  - %s\n' "${problems[@]}"
    echo "A message is a PR comment everyone who can read the repository sees. Say where the value lives instead of quoting it."
  } >&2
  return 1
}

# _say_body <text> <my branch> — the comment: marker, the words, and a footer
# naming the branch it came from, so a reply knows where to go.
_say_body() {
  local from=$2
  [[ $from != *'`'* ]] || from=""
  printf '%s\n%s\n\n' "$SAY_MARKER" "$1"
  if [[ -n $from ]]; then printf '<sub>orgami say from `%s`</sub>\n' "$from"; else printf '<sub>orgami say</sub>\n'; fi
}

# _say_pr_view <repo> <number> — {number, url, state, branch} of that PR, from GitHub.
_say_pr_view() {
  local out err st=0 e
  err=$(mktemp)
  out=$(run_with_timeout 30 gh pr view "$2" --repo "$ORG/$1" --json number,url,state,headRefName </dev/null 2>"$err") || st=$?
  if ((st != 0)); then
    e=$(head -c 2000 "$err")
    rm -f "$err"
    ((st == 124)) && die "gh pr view did not answer in 30 s — check the network, then rerun"
    gh_auth_die "$e"
    die "could not read #$2 of $ORG/$1: $(grep -m1 '[^[:space:]]' <<<"$e") — check the number, or pass --repo"
  fi
  rm -f "$err"
  jq -ce '{number, url, state, branch: .headRefName} | select(.number | type == "number")' <<<"$out" 2>/dev/null ||
    die "gh pr view answered something that is not a PR — rerun, or check: gh --version"
}

# _say_reading_pr <repo> <number | ""> <branch | ""> — the open PR as the
# cached reading knows it, for --dry-run, which asks GitHub nothing.
_say_reading_pr() {
  [[ -f $NOW_DIR/now.json ]] || return 0
  jq -c --arg r "$1" --arg n "$2" --arg b "$3" '
    first(.work[]? | select(.type == "pr" and .repo == $r)
          | select(if $n != "" then (.number | tostring) == $n else .branch == $b and .cross_repo != true end)
          | {number, url, branch})' "$NOW_DIR/now.json" 2>/dev/null || true
}

cmd_say() {
  local target="" text="" repo="" yes=false dry=false fmt=text n=0
  while (($#)); do
    case $1 in
      -h | --help) printf 'usage: %s\n' "$SAY_USAGE"; return 0 ;;
      --yes | -y) yes=true; shift ;;
      --dry-run) dry=true; shift ;;
      --json) fmt=json; shift ;;
      --repo) need_arg "$1" $# "--repo wants a repository name"; repo=$2; shift 2 ;;
      --)
        shift
        while (($#)); do
          n=$((n + 1))
          case $n in 1) target=$1 ;; 2) text=$1 ;; esac
          shift
        done ;;
      -*) die "unknown flag: $1 — usage: orgami say --help" ;;
      *)
        n=$((n + 1))
        case $n in 1) target=$1 ;; 2) text=$1 ;; esac
        shift ;;
    esac
  done
  ((n == 2)) || die "say takes a PR or a branch, then one quoted message — usage: $SAY_USAGE"
  [[ -n ${text//[[:space:]]/} ]] || die "say what you want them to know — usage: $SAY_USAGE"
  ((${#text} <= SAY_MAX)) || die "the message is ${#text} characters; keep it under $SAY_MAX and put the rest in the PR"
  [[ $text != *"<!-- orgami:"* ]] || die "the message cannot hold orgami's own markers"
  local number="" branch=""
  if [[ $target =~ ^#?([0-9]+)$ ]]; then
    number=${BASH_REMATCH[1]}
  else
    git check-ref-format --branch "$target" >/dev/null 2>&1 ||
      die "'$target' is neither a PR number nor a branch name — usage: $SAY_USAGE"
    branch=$target
  fi
  (_say_main "$number" "$branch" "$text" "$repo" "$yes" "$dry" "$fmt")
}

_say_main() {
  local number=$1 branch=$2 text=$3 repo_flag=$4 yes=$5 dry=$6 fmt=$7
  local repo pr body work out st e url="" what
  _msg_here
  now_load
  now_require
  _msg_resolve_here

  if [[ -n $repo_flag ]]; then
    repo=$(now_canonical_repo "$repo_flag") ||
      die "--repo: no watched repository called '$repo_flag' — orgami now --setup --repos adds one"
    jq -e --arg r "$repo" 'any(.[]; . == $r)' <<<"$(now_repos)" >/dev/null ||
      die "--repo: $repo is not watched — orgami now --setup --repos adds it"
  elif [[ -n $MSG_REPO ]]; then
    repo=$MSG_REPO
  elif [[ $(now_repos | jq length) == 1 ]]; then
    repo=$(now_repos | jq -r '.[0]')
  else
    die "which repository? Run say inside a checkout, or pass --repo <repo>"
  fi

  # Everything that can refuse without the network refuses first: the screen,
  # then a missing terminal, so a refusal costs nothing and posts nothing.
  _say_screen "$text" || exit 1
  if [[ $dry == false && $yes == false ]] && [[ ! -t 0 || ! -t 2 ]]; then
    die "this posts a comment on GitHub — rerun with --yes"
  fi
  body=$(_say_body "$text" "$MSG_BRANCH")
  if [[ -n $number ]]; then what="#$number"; else what="the open PR of $branch"; fi

  if [[ $dry == true ]]; then
    pr=$(_say_reading_pr "$repo" "$number" "$branch")
    [[ -z $pr ]] || what="#$(jq -r .number <<<"$pr")"
    if [[ $fmt == json ]]; then
      _say_json "$repo" "$pr" "$number" "$branch" "$body" "" true
    else
      echo "say $ORG/$repo $what"
      if [[ -n $pr ]]; then
        echo "  gh pr comment $(jq -r .number <<<"$pr") --repo $ORG/$repo    # from the cached reading; GitHub is asked only without --dry-run"
      else
        echo "  gh pr comment …    # $what, looked up on GitHub only without --dry-run"
      fi
      echo "the comment:"
      sed 's/^/  | /' <<<"$body"
    fi
    return 0
  fi

  need gh
  if [[ -n $branch ]]; then
    pr=$(_declare_pr_lookup "$repo" "$branch") || exit 1
    [[ -n $pr ]] ||
      die "$branch has no open PR in $ORG/$repo — ask its author to open one with: orgami declare \"<intent>\""
    pr=$(jq -c --arg b "$branch" '{number, url, branch: $b}' <<<"$pr")
  else
    pr=$(_say_pr_view "$repo" "$number") || exit 1
    [[ $(jq -r .state <<<"$pr") == OPEN ]] ||
      die "#$number is $(jq -r '.state | ascii_downcase' <<<"$pr") — a message goes on open work only"
  fi
  number=$(jq -r .number <<<"$pr")

  {
    echo "say $ORG/$repo #$number ($(jq -r '.branch // "?"' <<<"$pr"))"
    echo "the comment:"
    sed 's/^/  | /' <<<"$body"
  } >&2
  if [[ $yes == false ]]; then
    local q="Post this on #$number?"
    if command -v gum >/dev/null 2>&1; then
      gum confirm --default=no "$q" || die "stopped — nothing was posted"
    else
      local ans
      read -rp "$q [y/N] " ans
      [[ $(printf '%s' "$ans" | tr '[:upper:]' '[:lower:]') == y* ]] || die "stopped — nothing was posted"
    fi
  fi

  work=$(mktemp -d)
  # shellcheck disable=SC2064 # the path is fixed now; expanding it later would find it unset
  trap "rm -rf '$work'" EXIT
  printf '%s\n' "$body" >"$work/body"
  st=0
  out=$(run_with_timeout 60 gh pr comment "$number" --repo "$ORG/$repo" --body-file "$work/body" </dev/null 2>"$work/err") || st=$?
  if ((st != 0)); then
    e=$(head -c 2000 "$work/err")
    ((st == 124)) && die "gh pr comment did not answer in 60 s — look at #$number before saying it again"
    gh_auth_die "$e"
    die "gh pr comment failed: $(grep -m1 '[^[:space:]]' <<<"$e") — nothing was posted"
  fi
  url=$(grep -E '^https://' <<<"$out" | tail -1) || url=""
  # Remembered as sent, so this machine's sessions are not told about their
  # own words on their own PRs; a session on the addressed branch still is.
  [[ -z $url ]] || _msg_state_add sent "$(jq -nc --arg u "$url" '[$u]')" || true

  if [[ $fmt == json ]]; then
    _say_json "$repo" "$pr" "$number" "$branch" "$body" "$url" false
  elif [[ -n $url ]]; then
    printf '%s\n' "$url"
  else
    log "gh did not print the comment's URL — see it on #$number: $(jq -r '.url // empty' <<<"$pr")"
  fi
}

# _say_json <repo> <pr json or ""> <number> <branch> <body> <url> <dry>
_say_json() {
  jq -n --arg repo "$1" --arg pr "$2" --arg number "$3" --arg branch "$4" --arg body "$5" --arg url "$6" --argjson dry "$7" '
    ($pr | if . == "" then null else fromjson end) as $p
    | {repo: $repo,
       number: ($p.number // (if $number == "" then null else ($number | tonumber) end)),
       branch: ($p.branch // (if $branch == "" then null else $branch end)),
       pr_url: ($p.url // null),
       url: (if $url == "" then null else $url end),
       body: $body, dry_run: $dry}'
}

# --- orgami messages ----------------------------------------------------------------------

cmd_messages() {
  local all=false fmt=text
  while (($#)); do
    case $1 in
      -h | --help) printf 'usage: %s\n' "$MESSAGES_USAGE"; return 0 ;;
      --all) all=true; shift ;;
      --json) fmt=json; shift ;;
      *) die "unknown argument: $1 — usage: orgami messages --help" ;;
    esac
  done
  _msg_here
  now_load
  now_require
  _msg_resolve_here
  [[ -f $NOW_DIR/now.json ]] || die "no reading yet — run: orgami now --refresh"

  local age max me result urls
  age=$(now_reading_age)
  max=$(jq -r '.max_age_minutes' <<<"$NOW_CFG")
  [[ $max =~ ^[0-9]+$ ]] || max=10
  if [[ -z $age ]] || ((age > max * 60)); then
    log "the reading is older than $max min — refreshing in the background"
    now_refresh_background
  fi
  me=$(jq -r '.me // empty | strings' <<<"$NOW_CFG")

  result=$(jq -c -L "$ROOT/lib" --argjson state "$(_msg_state)" --arg me "$me" --arg repo "$MSG_REPO" \
    --arg branch "$MSG_BRANCH" --argjson all "$all" --argjson now "$(now_epoch)" '
    include "messages";
    msg_header($now) as $h
    | msg_list($me; $repo; $branch; $state; $all) as $l
    | {header: ($h + {me: (if $me == "" then null else $me end),
                      repo: (if $repo == "" then null else $repo end),
                      branch: (if $branch == "" then null else $branch end)}),
       messages: [$l[] | {repo, number, pr_url, pr_branch, pr_author, author, created, url,
                          from_branch, text_truncated, for_me, read, quoted}],
       text: msg_render_text($h; $l; $all; $now)}' "$NOW_DIR/now.json" 2>/dev/null) ||
    die "could not read $NOW_DIR/now.json — run: orgami now --refresh"

  if [[ $fmt == json ]]; then
    jq . <<<"$result"
  else
    jq -r '.text' <<<"$result"
  fi
  # Printed, so read: what is marked is what was just shown and was for me.
  urls=$(jq -c '[.messages[] | select(.for_me and (.read | not)) | .url]' <<<"$result")
  if [[ $urls != '[]' ]]; then
    _msg_state_add read "$urls" || log "could not record these messages as read; they will be shown again"
  fi
}
