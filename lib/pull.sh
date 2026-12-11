# shellcheck shell=bash
# orgami pull — cache merged PRs for a week from the GitHub GraphQL search API.
# Re-running the same week overwrites its cache file; nothing else is touched.

# orgami reads an organization: its repo list, its `org:` searches, its members.
# A personal account has none of those endpoints, and GitHub's answer is a bare
# 404 or an empty search, so the reason is said here instead. A personal account
# is read another way — repos/ and repo: over its include list, never its whole
# list — and only when its config says so (owner_type "user", which init
# writes), so this refusal is for an organization's config that names one.
gh_refuse_personal() {
  local type
  owner_is_user && return 0
  type=$(run_with_timeout 15 gh api "users/$ORG" --jq .type </dev/null 2>/dev/null || true)
  [[ $type == User ]] || return 0
  die "orgami maps GitHub organizations — $ORG is a personal account, and $COMPANY is set up as an organization. A personal account is mapped only through the repos named for it: orgami init <company> --org $ORG --include <repo,...>"
}

# One page of a search, or a death that says why there is none. gh exits
# non-zero on a GraphQL error, and a response without `.data.search` would
# otherwise be read as a week with nothing in it.
# The query file and page size are optional: a caller with its own query
# declares $first and passes both; with neither, the argv is the one pull_week
# has always sent.
# A hung search would hold whatever waits on it, the refresh lock included, so
# each page gets 30 s, or what is left of a source budget (now_budget_secs).
pull_page() {
  local q=$1 after=${2-} qfile=${3:-$ROOT/lib/prs.graphql} size=${4-} out err why secs st=0
  local args=(-F query="@$qfile" -f q="$q")
  [[ -z $after ]] || args+=(-f after="$after")
  [[ -z $size ]] || args+=(-F first="$size")
  secs=$(now_budget_secs 30)
  ((secs > 0)) || die "GitHub search for '$q' not started: no time left in this run"
  err=$(mktemp)
  out=$(run_with_timeout "$secs" gh api graphql "${args[@]}" </dev/null 2>"$err") || st=$?
  if ((st != 0)); then
    why=$(head -1 "$err")
    rm -f "$err"
    ((st != 124)) || die "GitHub search for '$q' had no answer within $secs s — try again later"
    gh_refuse_personal
    die "GitHub search failed for '$q': $why — check: gh auth status"
  fi
  rm -f "$err"
  jq -e '.data.search | type == "object"' <<<"$out" >/dev/null 2>&1 ||
    die "GitHub search returned no results for '$q' — check: gh auth status"
  printf '%s\n' "$out"
}

# One search query, every page of it, as a JSON array of pull requests on stdout.
# `orgami daily` runs the same query shape over a single day.
# GitHub answers at most 1000 results to a search, so the page cap follows the
# page size (prs.graphql asks for 50). With a fourth argument, the file gets
# {issue_count, read}: a caller that must say when the reading was cut needs
# both, and the log line alone is lost to anything that captures stderr.
pull_search() {
  local q=$1 qfile=${2-} size=${3-} meta=${4-} after="null" page=0 nodes tmp all total=0 per cap
  per=${size:-50}
  cap=$(((1000 + per - 1) / per))
  all=$(mktemp)
  echo '[]' >"$all"

  while :; do
    if [[ $after == "null" ]]; then
      nodes=$(pull_page "$q" "" "$qfile" "$size") || { rm -f "$all"; return 1; }
    else
      nodes=$(pull_page "$q" "$after" "$qfile" "$size") || { rm -f "$all"; return 1; }
    fi

    page=$((page + 1))
    total=$(jq -r '.data.search.issueCount // 0' <<<"$nodes")
    tmp=$(mktemp)
    jq --slurpfile new <(jq '[.data.search.nodes[] | select(.number != null)]' <<<"$nodes") \
      '. + $new[0]' "$all" >"$tmp"
    mv "$tmp" "$all"

    [[ $(jq -r '.data.search.pageInfo.hasNextPage' <<<"$nodes") == "true" ]] || break
    after=$(jq -r '.data.search.pageInfo.endCursor' <<<"$nodes")
    [[ $page -lt $cap ]] || { log "stopping at $(jq length "$all") of $total results (GitHub search cap) — narrow the range"; break; }
  done

  if [[ -n $meta ]]; then
    jq -c --argjson total "$total" '{issue_count: $total, read: length}' "$all" >"$meta"
  fi
  cat "$all"
  rm -f "$all"
}

# pull_search_repos <work> <query> <repos JSON array> [query file] [page size]
# <query> once for every five repositories, each named with a repo: qualifier,
# into <work>/b<n>.json (the pull requests, as pull_search prints them) and
# <work>/b<n>.meta, every query sent appended to <work>/queries. Naming the
# repositories reads nothing else the owner holds, and keeps one repository's
# results from falling past the 1000-result cap behind another's.
# GitHub refuses the whole search when one named repository is gone or hidden
# from the token (deleted, renamed, SSO not authorized). That repo alone is set
# aside, into <work>/unreadable as a JSON array; any other failure returns 1
# with the reason in <work>/why.
pull_search_repos() {
  local work=$1 q=$2 repos=$3 qfile=${4-} size=${5-} batch i=0 r unread='[]'
  local -a names
  : >"$work/queries"
  while IFS= read -r batch; do
    i=$((i + 1))
    mapfile -t names < <(jq -r '.[]' <<<"$batch")
    _pull_search_batch "$work" "b$i" "$q" "$qfile" "$size" "${names[@]}" && continue
    if ! grep -q 'cannot be searched' "$work/b$i.why"; then
      cp "$work/b$i.why" "$work/why"
      return 1
    fi
    if ((${#names[@]} == 1)); then
      unread=$(jq -c --arg r "${names[0]}" '. + [$r]' <<<"$unread")
      continue
    fi
    for r in "${names[@]}"; do
      i=$((i + 1))
      _pull_search_batch "$work" "b$i" "$q" "$qfile" "$size" "$r" && continue
      if grep -q 'cannot be searched' "$work/b$i.why"; then
        unread=$(jq -c --arg r "$r" '. + [$r]' <<<"$unread")
      else
        cp "$work/b$i.why" "$work/why"
        return 1
      fi
    done
  done < <(jq -c '[range(0; length; 5) as $i | .[$i:$i + 5]] | .[]' <<<"$repos")
  printf '%s\n' "$unread" >"$work/unreadable"
}

# _pull_search_batch <work> <tag> <query> <query file> <page size> <repo...> —
# one search over those repositories into <work>/<tag>.{json,meta}. On failure,
# status 1 and the reason in <work>/<tag>.why.
_pull_search_batch() {
  local work=$1 tag=$2 q=$3 qfile=$4 size=$5 r why
  shift 5
  for r in "$@"; do q+=" repo:$ORG/$r"; done
  echo "$q" >>"$work/queries"
  # pull_page dies on a failed page; the subshell keeps that death here.
  if (pull_search "$q" "$qfile" "$size" "$work/$tag.meta") >"$work/$tag.json" 2>"$work/$tag.err" &&
    json_test 'type == "array"' "$work/$tag.json" && json_test 'type == "object"' "$work/$tag.meta"; then
    return 0
  fi
  why=$(grep -v '^[[:space:]]*$' "$work/$tag.err" | tail -1 || true)
  why=${why#orgami: }
  printf '%s\n' "${why:-GitHub search failed for '$q'}" >"$work/$tag.why"
  rm -f "$work/$tag.json" "$work/$tag.meta"
  return 1
}

# owner_readable — for a personal account, the included repositories the token
# can read, as a JSON array in OWNER_REPOS, and the ones it cannot in
# OWNER_UNREAD, each named once on stderr. Asked of repos/ one at a time and
# before any search, because a search naming a repository the token cannot see
# answers with nothing at all rather than an error, which would read as a
# quiet week. Dies when it can read none of them. Call it outside $(...), so
# that the searches after it see the list.
owner_readable() {
  local incl r err st why name
  [[ -z ${OWNER_REPOS-} ]] || return 0
  incl=$(owner_include)
  OWNER_REPOS='[]' OWNER_UNREAD='[]'
  while IFS= read -r r; do
    st=0
    err=$(mktemp)
    # A renamed repository answers under its new name, which is the one a
    # search has to use.
    name=$(run_with_timeout 15 gh api "repos/$ORG/$r" --jq .name </dev/null 2>"$err") || st=$?
    why=$(grep -v '^[[:space:]]*$' "$err" | head -1 || true)
    rm -f "$err"
    if ((st == 0)) && valid_gh_name "$name" repo; then
      OWNER_REPOS=$(jq -c --arg r "$name" '. + [$r]' <<<"$OWNER_REPOS")
      continue
    fi
    ((st != 124)) || die "GitHub did not answer within 15 s for $ORG/$r — try again later"
    gh_auth_die "$why"
    log "not read: $ORG/$r (${why#gh: }) — $(gh_user_hint)"
    OWNER_UNREAD=$(jq -c --arg r "$r" '. + [$r]' <<<"$OWNER_UNREAD")
  done < <(jq -r '.[]' <<<"$incl")
  [[ $OWNER_REPOS != "[]" ]] ||
    die "GitHub shows none of the repositories $COMPANY includes ($(jq -r --arg o "$ORG" 'map($o + "/" + .) | join(", ")' <<<"$incl")) — $(gh_user_hint)"
}

# owner_search <query> [meta file] — every pull request <query> finds in what
# the company maps, as one JSON array. An organization: one org: search, as it
# always was. A personal account: repo: qualifiers over the included
# repositories the token can read, five to a search (pull_search_repos), merged
# and de-duplicated by URL. With a meta file, it gets {issue_count, read,
# unreadable}: GitHub's total, what was read of it, and what was not read.
owner_search() {
  local q=$1 meta=${2-} work why rc=0
  if ! owner_is_user; then
    pull_search "org:$ORG $q" "" "" "$meta"
    return
  fi
  owner_readable
  work=$(mktemp -d)
  pull_search_repos "$work" "$q" "$OWNER_REPOS" || rc=$?
  if ((rc != 0)); then
    why=$(cat "$work/why" 2>/dev/null || true)
    rm -rf "$work"
    die "${why:-GitHub search failed for '$q'}"
  fi
  if [[ $(cat "$work/unreadable") != "[]" ]]; then
    log "GitHub cannot search $(jq -r --arg o "$ORG" 'map($o + "/" + .) | join(", ")' "$work/unreadable") — left out of '$q'"
  fi
  if compgen -G "$work/b*.meta" >/dev/null && jq -se 'any(.[]; .issue_count > .read)' "$work"/b*.meta >/dev/null; then
    log "stopping at the GitHub search cap for part of '$q' — narrow the range"
  fi
  if [[ -n $meta ]]; then
    jq -sc --argjson unread "$(jq -c --argjson a "$OWNER_UNREAD" '$a + .' "$work/unreadable")" \
      '{issue_count: (map(.issue_count) | add // 0), read: (map(.read) | add // 0), unreadable: $unread}' \
      "$work"/b*.meta </dev/null >"$meta"
  fi
  if compgen -G "$work/b*.json" >/dev/null; then
    jq -s 'add // [] | unique_by(.url // (.repository.name + "#" + (.number | tostring)))' "$work"/b*.json
  else
    echo '[]'
  fi
  rm -rf "$work"
}

cmd_pull() {
  load_company
  need gh

  # --last N is the current week and the N before it, so "--last 4" caches five
  # files and "--last 0" (what the weekly timer runs) is still just this week.
  # --weeks-ago N is the old single-week reading: only the week N weeks back.
  local last=0 weeks_ago="" since="" until=""
  while [[ $# -gt 0 ]]; do
    case $1 in
      --last) need_arg "$1" $#; last=$2; shift 2 ;;
      --weeks-ago) need_arg "$1" $#; weeks_ago=$2; shift 2 ;;
      --since) need_arg "$1" $#; since=$2; shift 2 ;;
      --until) need_arg "$1" $#; until=$2; shift 2 ;;
      *) die "unknown flag: $1" ;;
    esac
  done
  [[ $last =~ ^[0-9]+$ ]] || die "--last wants a number of weeks, got '$last'"
  [[ -z $weeks_ago || $weeks_ago =~ ^[0-9]+$ ]] || die "--weeks-ago wants a number, got '$weeks_ago'"
  # Once for every week asked for: which included repos the token can read.
  if owner_is_user; then owner_readable; fi

  if [[ -n $since ]]; then
    pull_week "$since" "$until"
  elif [[ -n $weeks_ago ]]; then
    since=$(week_start "$weeks_ago")
    pull_week "$since" "$(date_shift "$since" +6)"
  else
    local n
    for ((n = last; n >= 0; n--)); do
      since=$(week_start "$n")
      pull_week "$since" "$(date_shift "$since" +6)" || return 1
    done
  fi
}

# One week's cache file. Re-running the same week overwrites it.
pull_week() {
  local since=$1 until=${2-}
  [[ -n $until ]] || until=$(date -u +%Y-%m-%d)

  local label
  label=$(date_fmt "$since" %G-W%V)
  local out="$DIR/cache/prs/$label.json"

  local q="org:$ORG is:pr is:merged merged:$since..$until"
  local after="null" page=0 total=0 extra='{}'
  local nodes tmp all
  all=$(mktemp)
  echo '[]' >"$all"

  if owner_is_user; then
    # A personal account is searched repo by repo, never with org: — see
    # owner_search. The cache also says which repos were read and which not.
    q="is:pr is:merged merged:$since..$until"
    log "$COMPANY: $q, in $(jq -r --arg o "$ORG" 'map($o + "/" + .) | join(", ")' <<<"$OWNER_REPOS")"
    # A subshell, so that a death in a search still removes the temp files.
    (owner_search "$q" "$all.meta") >"$all" || { rm -f "$all" "$all.meta"; return 1; }
    total=$(jq -r '.issue_count' "$all.meta")
    extra=$(jq -c --argjson r "$OWNER_REPOS" '{repos: $r, unreadable}' "$all.meta")
    rm -f "$all.meta"
  else
    log "$COMPANY: $q"
    while :; do
      if [[ $after == "null" ]]; then
        nodes=$(pull_page "$q") || { rm -f "$all"; return 1; }
      else
        nodes=$(pull_page "$q" "$after") || { rm -f "$all"; return 1; }
      fi

      page=$((page + 1))
      total=$(jq -r '.data.search.issueCount // 0' <<<"$nodes")
      # An empty first page is also what `org:` returns for a personal account.
      [[ $page == 1 && $total == 0 ]] && gh_refuse_personal

      tmp=$(mktemp)
      jq --slurpfile new <(jq '[.data.search.nodes[] | select(.number != null)]' <<<"$nodes") \
        '. + $new[0]' "$all" >"$tmp"
      mv "$tmp" "$all"

      [[ $(jq -r '.data.search.pageInfo.hasNextPage' <<<"$nodes") == "true" ]] || break
      after=$(jq -r '.data.search.pageInfo.endCursor' <<<"$nodes")
      [[ $page -lt 20 ]] || { log "stopping at 1000 PRs (GitHub search cap) — narrow the range"; break; }
    done
  fi

  tmp=$(mktemp "$out.XXXXXX")
  jq -n --arg company "$COMPANY" --arg org "$ORG" --arg week "$label" \
    --arg since "$since" --arg until "$until" --argjson total "$total" \
    --slurpfile prs "$all" --argjson extra "$extra" \
    '{company: $company, org: $org, week: $week, since: $since, until: $until,
      issue_count: $total, prs: $prs[0]} + $extra' >"$tmp"
  rm -f "$all"
  # The report reads this file as the week's truth; a half-written one would
  # be a week with fewer pull requests in it than really merged.
  jq -e '(.prs | type) == "array"' "$tmp" >/dev/null 2>&1 ||
    { rm -f "$tmp"; die "could not assemble $out — run orgami pull again"; }
  mv "$tmp" "$out"

  echo "$out  ($(jq '.prs | length' "$out") merged PRs, $since..$until)"
}
