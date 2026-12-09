# shellcheck shell=bash
# orgami pull — cache merged PRs for a week from the GitHub GraphQL search API.
# Re-running the same week overwrites its cache file; nothing else is touched.

# orgami reads an organization: its repo list, its `org:` searches, its members.
# A personal account has none of those endpoints, and GitHub's answer is a bare
# 404 or an empty search, so the reason is said here instead. Supporting one
# would mean `users/` and `user:` in every file that names the org, not a flag.
gh_refuse_personal() {
  local type
  type=$(run_with_timeout 15 gh api "users/$ORG" --jq .type </dev/null 2>/dev/null || true)
  [[ $type == User ]] || return 0
  die "orgami maps GitHub organizations — $ORG is a personal account. Point $COMPANY at an organization instead: orgami init $COMPANY --org <github-org>"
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
  log "$COMPANY: $q"

  local after="null" page=0 total=0
  local nodes tmp all
  all=$(mktemp)
  echo '[]' >"$all"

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

  tmp=$(mktemp "$out.XXXXXX")
  jq -n --arg company "$COMPANY" --arg org "$ORG" --arg week "$label" \
    --arg since "$since" --arg until "$until" --argjson total "$total" \
    --slurpfile prs "$all" \
    '{company: $company, org: $org, week: $week, since: $since, until: $until,
      issue_count: $total, prs: $prs[0]}' >"$tmp"
  rm -f "$all"
  # The report reads this file as the week's truth; a half-written one would
  # be a week with fewer pull requests in it than really merged.
  jq -e '(.prs | type) == "array"' "$tmp" >/dev/null 2>&1 ||
    { rm -f "$tmp"; die "could not assemble $out — run orgami pull again"; }
  mv "$tmp" "$out"

  echo "$out  ($(jq '.prs | length' "$out") merged PRs, $since..$until)"
}
