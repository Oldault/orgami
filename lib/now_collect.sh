# shellcheck shell=bash
# The GitHub half of `orgami now --refresh`: the open pull requests, and the
# branches pushed in the window that have none. Each collector writes one JSON
# file, prints nothing on stdout and returns 0, or returns 1 with one line on
# stderr and leaves its output file as it was. The refresh runs each in a
# subshell, so a `die` inside pull_page ends only that source.
#
# Needs ORG and ROOT set and lib/common.sh sourced (run_with_timeout,
# now_epoch, valid_gh_name).

# shellcheck source=/dev/null
declare -F pull_search >/dev/null || source "$(dirname "${BASH_SOURCE[0]}")/pull.sh"
# shellcheck source=/dev/null
declare -F secrets_jq_defs >/dev/null || source "$(dirname "${BASH_SOURCE[0]}")/secrets.sh"

# The one line a failed collector leaves for the refresh's errors[].
_nc_fail() { printf '%s\n' "$*" >&2; }

# Every direct call to GitHub gets a deadline: a hung request would otherwise
# hold the refresh lock until the whole run times out.
_nc_gh() { run_with_timeout 30 gh "$@" </dev/null; }

# _nc_why <stderr file> <status> — the reason a call failed, in a few words:
# the first line gh wrote, without its own prefix.
_nc_why() {
  local why
  [[ ${2-} != 124 ]] || { printf 'no answer within 30 s'; return 0; }
  why=$(grep -v '^[[:space:]]*$' "$1" 2>/dev/null | head -1 || true)
  why=${why#gh: }
  printf '%s' "${why:-gh exited ${2-}}"
}

# now_collect_prs <out> <repos_json>
# Up to five repositories are named in the query; past that GitHub's query
# length gets in the way, so the search covers the organization and jq keeps
# the watched ones.
now_collect_prs() {
  local out=$1 repos=$2 q r n raw err tmp why
  n=$(jq -er 'if type == "array" and length > 0 and all(.[]; type == "string") then length else error("no") end' \
    <<<"$repos" 2>/dev/null) || { _nc_fail "prs: no repositories to search — set now.repos"; return 1; }
  while IFS= read -r r; do
    valid_gh_name "$r" repo || { _nc_fail "prs: not a GitHub repository name: '$r'"; return 1; }
  done < <(jq -r '.[]' <<<"$repos")
  [[ -r $SECRETS_TSV ]] || { _nc_fail "prs: cannot read $SECRETS_TSV, so PR text cannot be redacted"; return 1; }

  q="is:pr is:open"
  if ((n <= 5)); then
    while IFS= read -r r; do q+=" repo:$ORG/$r"; done < <(jq -r '.[]' <<<"$repos")
  else
    q+=" org:$ORG"
  fi

  raw=$(mktemp)
  err=$(mktemp)
  # pull_page dies on a failed page; the subshell keeps that death here.
  if ! (pull_search "$q" "$ROOT/lib/now.graphql" 25) >"$raw" 2>"$err"; then
    why=$(grep -v '^[[:space:]]*$' "$err" | tail -1 || true)
    why=${why#orgami: }
    rm -f "$raw" "$err"
    _nc_fail "prs: ${why:-GitHub search failed for '$q'}"
    return 1
  fi
  rm -f "$err"

  tmp=$(mktemp "$out.XXXXXX")
  if ! jq -L "$ROOT/lib" --rawfile secrets_tsv "$SECRETS_TSV" --argjson repos "$repos" --arg query "$q" \
    "include \"now_collect\"; $(secrets_jq_defs) nc_prs_output(\$repos; \$query; secrets_redact)" \
    "$raw" >"$tmp" 2>/dev/null ||
    ! jq -e '.ok == true and (.items | type) == "array"' "$tmp" >/dev/null 2>&1; then
    rm -f "$raw" "$tmp"
    _nc_fail "prs: could not read the search results for '$q'"
    return 1
  fi
  rm -f "$raw"
  mv "$tmp" "$out"
}

# now_collect_branches <out> <repo> <trunks_json> <window_hours> <max_branches> <max_ahead>
now_collect_branches() {
  local out=$1 repo=$2 trunks=$3 hours=$4 max_branches=$5 max_ahead=$6
  local work rc=0
  [[ $hours =~ ^[0-9]+$ && $max_branches =~ ^[0-9]+$ && $max_ahead =~ ^[0-9]+$ ]] ||
    { _nc_fail "branches $repo: window_hours, max_branches and max_ahead must be whole numbers"; return 1; }
  valid_gh_name "$repo" repo || { _nc_fail "branches: not a GitHub repository name: '$repo'"; return 1; }
  jq -e 'type == "array" and all(.[]; type == "string")' <<<"$trunks" >/dev/null 2>&1 ||
    { _nc_fail "branches $repo: trunks must be a JSON array of branch names"; return 1; }

  work=$(mktemp -d)
  _nc_branches "$work" "$out" "$repo" "$trunks" "$hours" "$max_branches" "$max_ahead" || rc=$?
  rm -rf "$work"
  return "$rc"
}

_nc_branches() {
  local work=$1 out=$2 repo=$3 trunks=$4 hours=$5 max_branches=$6 max_ahead=$7
  local since period url page=0 next oldest truncated=false link re b t k i n nb nt args tmp st
  since=$(($(now_epoch) - hours * 3600))
  # The activity endpoint reads back a fixed period, not a date; the smallest
  # one that covers the window keeps the page count down.
  if ((hours <= 24)); then period=day
  elif ((hours <= 168)); then period=week
  else period=month; fi

  # 1. Activity, newest first, following the Link header. gh -i prints the
  # status line and headers before the body, with CRLF line ends.
  echo '[]' >"$work/events.json"
  url="repos/$ORG/$repo/activity?time_period=$period&per_page=100"
  re='<([^>]*)>;[[:space:]]*rel="next"'
  while [[ -n $url ]]; do
    page=$((page + 1))
    _nc_gh api -i "$url" >"$work/resp" 2>"$work/err" ||
      { st=$?; _nc_fail "branches $repo: activity page $page failed: $(_nc_why "$work/err" "$st")"; return 1; }
    awk -v h="$work/head" -v b="$work/body" '
      !inbody { sub(/\r$/, ""); if ($0 == "") { inbody = 1; next } print > h; next }
      { print > b }' "$work/resp"
    : >>"$work/head"
    : >>"$work/body"
    jq -e 'type == "array"' "$work/body" >/dev/null 2>&1 ||
      { _nc_fail "branches $repo: activity page $page is not a list of events"; return 1; }
    tmp=$(mktemp "$work/ev.XXXXXX")
    jq -s '.[0] + .[1]' "$work/events.json" "$work/body" >"$tmp" && mv "$tmp" "$work/events.json"

    next=""
    link=$(grep -i '^link:' "$work/head" | head -1 || true)
    [[ $link =~ $re ]] && next=${BASH_REMATCH[1]#https://api.github.com/}
    oldest=$(jq -L "$ROOT/lib" -r 'include "now_collect"; nc_oldest // ""' "$work/body")
    rm -f "$work/head" "$work/body"

    url=""
    [[ -n $next && -n $oldest ]] || break
    ((oldest >= since)) || break
    if ((page >= 10)); then
      truncated=true
      break
    fi
    url=$next
  done

  # 2. Candidates.
  jq -L "$ROOT/lib" --argjson trunks "$trunks" --argjson since "$since" \
    'include "now_collect"; nc_candidates($trunks; $since)' "$work/events.json" >"$work/cand.json"

  # 3. Probe, 40 branches to a call.
  nb=$(jq length "$work/cand.json")
  nt=$(jq length <<<"$trunks")
  echo '[]' >"$work/probed.json"
  for ((i = 0; i < nb; i += 40)); do
    jq --argjson i "$i" '.[$i:$i + 40]' "$work/cand.json" >"$work/chunk.json"
    n=$(jq length "$work/chunk.json")
    args=(api graphql
      -f query="$(jq -nr -L "$ROOT/lib" --argjson n "$n" --argjson nt "$nt" 'include "now_collect"; nc_probe_query($n; $nt)')"
      -f owner="$ORG" -f name="$repo")
    k=0
    while IFS= read -r b; do args+=(-f "b$k=refs/heads/$b"); k=$((k + 1)); done < <(jq -r '.[].branch' "$work/chunk.json")
    k=0
    while IFS= read -r t; do args+=(-f "t$k=refs/heads/$t"); k=$((k + 1)); done < <(jq -r '.[]' <<<"$trunks")
    # A branch with no history in common with a trunk (an orphan such as a
    # pages branch) fails that one compare, and gh then exits 1 with the rest
    # of the answer intact. Errors only on compare aliases leave those trunks
    # out; any other error fails the probe.
    _nc_gh "${args[@]}" >"$work/resp" 2>"$work/err" || {
      st=$?
      [[ $st != 124 ]] && jq -e '(.data.repository | type == "object") and (.errors | type == "array")
          and all(.errors[]; (.path[1]? // "") | test("^b[0-9]+_t[0-9]+$"))' "$work/resp" >/dev/null 2>&1 ||
        { _nc_fail "branches $repo: branch probe failed: $(_nc_why "$work/err" "$st")"; return 1; }
    }
    jq -e '.data.repository | type == "object"' "$work/resp" >/dev/null 2>&1 ||
      { _nc_fail "branches $repo: branch probe found no repository $ORG/$repo"; return 1; }
    tmp=$(mktemp "$work/pr.XXXXXX")
    jq -L "$ROOT/lib" --slurpfile chunk "$work/chunk.json" --argjson trunks "$trunks" --slurpfile all "$work/probed.json" \
      'include "now_collect"; $all[0] + nc_attach($chunk[0]; $trunks)' "$work/resp" >"$tmp" &&
      mv "$tmp" "$work/probed.json"
  done

  # 4-5. Drop, count, pick a base.
  jq -L "$ROOT/lib" --argjson max "$max_ahead" 'include "now_collect"; nc_classify($max)' \
    "$work/probed.json" >"$work/class.json"

  # 6. Files, newest first, against the base only.
  : >"$work/compares.jsonl"
  k=0
  while IFS=$'\t' read -r b t; do
    if ((k >= max_branches)); then break; fi
    k=$((k + 1))
    url="repos/$ORG/$repo/compare/$(jq -rn --arg s "$t" '$s | @uri')...$(jq -rn --arg s "$b" '$s | @uri')?per_page=100"
    if _nc_gh api "$url" >"$work/resp" 2>"$work/err" &&
      jq -c --arg b "$b" '{branch: $b, ok: true, files: [.files[]?.filename | select(type == "string")],
          ahead_by, behind_by, merge_base: .merge_base_commit.sha}' "$work/resp" >>"$work/compares.jsonl" 2>/dev/null; then
      :
    else
      jq -nc --arg b "$b" '{branch: $b, ok: false}' >>"$work/compares.jsonl"
    fi
  done < <(jq -r '.kept[] | select(.unrelated | not) | [.branch, .base] | @tsv' "$work/class.json")

  # 7. Items.
  tmp=$(mktemp "$out.XXXXXX")
  if ! jq -L "$ROOT/lib" --arg org "$ORG" --arg repo "$repo" --argjson since "$since" \
    --argjson events "$(jq length "$work/events.json")" --argjson candidates "$nb" \
    --argjson truncated "$truncated" --slurpfile compares "$work/compares.jsonl" \
    'include "now_collect"; nc_branch_output($org; $repo; $since; $events; $candidates; $truncated; $compares)' \
    "$work/class.json" >"$tmp" 2>/dev/null ||
    ! jq -e '.ok == true and (.items | type) == "array"' "$tmp" >/dev/null 2>&1; then
    rm -f "$tmp"
    _nc_fail "branches $repo: could not assemble the branch reading"
    return 1
  fi
  mv "$tmp" "$out"
}
