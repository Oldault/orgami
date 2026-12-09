# shellcheck shell=bash
# Trunk CI for `orgami now --refresh` (design §3.3): one GraphQL call per repo
# and trunk, read along the first-parent line by lib/now_ci.jq.
#
# Called by the refresh in a subshell with ORG and ROOT set and lib/common.sh
# sourced. Like every collector it writes one JSON file, prints nothing on
# stdout, and returns 0, or 1 with one line on stderr saying why.

# now_ci_fetch <repo> <branch> — the raw response for one branch on stdout. An
# empty branch asks for no ref at all, which still answers defaultBranchRef.
# Each call gets 30 s, or what is left of the source's budget (now_budget_secs).
now_ci_fetch() {
  local repo=$1 branch=$2 out err why st secs
  secs=$(now_budget_secs 30)
  if ((secs <= 0)); then
    echo "trunk CI for $ORG/$repo ${branch:-default branch}: no time left in this run" >&2
    return 1
  fi
  err=$(mktemp)
  out=$(run_with_timeout "$secs" gh api graphql -F query="@$ROOT/lib/now_ci.graphql" \
    -f owner="$ORG" -f name="$repo" -f q="refs/heads/$branch" </dev/null 2>"$err") || {
    st=$?
    why=$(head -1 "$err")
    rm -f "$err"
    [[ $st -ne 124 ]] || why="no answer within $secs s"
    echo "trunk CI for $ORG/$repo ${branch:-default branch}: ${why:-gh exited $st} — check: gh auth status" >&2
    return 1
  }
  rm -f "$err"
  # gh exits 0 on a repository the token cannot see: data.repository is null.
  json_test '.data.repository | type == "object"' <<<"$out" || {
    echo "trunk CI for $ORG/$repo: no such repository, or the token cannot read it — check: gh repo view $ORG/$repo" >&2
    return 1
  }
  printf '%s\n' "$out"
}

# _now_ci_read <file> <repo> <branch> <response> <trunk_checks> <deploy_checks> <now>
# — one trunk object from one response.
_now_ci_read() {
  jq --arg repo "$2" --arg branch "$3" --argjson trunk_checks "$5" \
    --argjson deploy_checks "$6" --argjson now "$7" \
    -f "$ROOT/lib/now_ci.jq" <<<"$4" >"$1" 2>/dev/null || {
    echo "trunk CI for $ORG/$2 $3: the response did not read as a commit history" >&2
    return 1
  }
}

# now_collect_ci <out> <repo> <trunks_json> <trunk_checks_json> <deploy_checks_json>
# Writes {ok: true, repo, default_branch, used_default, skipped: [trunk], trunks: [§3.6 trunk]}.
# A configured trunk the repo does not have is skipped and named in `skipped`.
# When none exists the default branch is read instead, so a repo whose only
# trunk is `trunk` still has a CI line.
now_collect_ci() {
  local out=$1 repo=$2 trunks=$3 checks=$4 deploys=$5
  local a dir resp t f default="" used_default=false now tmp skipped tdir
  local -a names=() files=()
  # Scratch in the refresh's work dir, which its trap removes when the
  # deadline kills the run; elsewhere mktemp's usual place.
  if [[ -n ${_NOW_WORK-} && -d ${_NOW_WORK-} ]]; then tdir=$_NOW_WORK; else tdir=${TMPDIR:-/tmp}; fi
  local -x TMPDIR=$tdir

  for a in "$trunks" "$checks" "$deploys"; do
    jq -e 'type == "array" and all(.[]; type == "string")' <<<"$a" >/dev/null 2>&1 || {
      echo "trunk CI for $repo: expected a JSON array of names, got '$a' — check now.trunks, now.trunk_checks and now.deploy_checks" >&2
      return 1
    }
  done
  mapfile -t names < <(jq -r '.[]' <<<"$trunks")
  skipped='[]'
  now_budget_start
  now=$(now_epoch)
  dir=$(mktemp -d)

  for t in "${names[@]}"; do
    resp=$(now_ci_fetch "$repo" "$t") || { rm -rf "$dir"; return 1; }
    default=$(jq -r '.data.repository.defaultBranchRef.name // empty' <<<"$resp")
    if json_test '.data.repository.ref != null' <<<"$resp"; then
      f="$dir/${#files[@]}.json"
      _now_ci_read "$f" "$repo" "$t" "$resp" "$checks" "$deploys" "$now" || { rm -rf "$dir"; return 1; }
      files+=("$f")
    else
      skipped=$(jq -c --arg t "$t" '. + [$t]' <<<"$skipped")
    fi
  done

  if ((${#files[@]} == 0)); then
    # No trunk configured: a call with no ref still names the default branch.
    if ((${#names[@]} == 0)); then
      resp=$(now_ci_fetch "$repo" "") || { rm -rf "$dir"; return 1; }
      default=$(jq -r '.data.repository.defaultBranchRef.name // empty' <<<"$resp")
    fi
    # An empty repository has no default branch, and so no CI to read.
    if [[ -n $default ]]; then
      resp=$(now_ci_fetch "$repo" "$default") || { rm -rf "$dir"; return 1; }
      if json_test '.data.repository.ref != null' <<<"$resp"; then
        f="$dir/0.json"
        _now_ci_read "$f" "$repo" "$default" "$resp" "$checks" "$deploys" "$now" || { rm -rf "$dir"; return 1; }
        files+=("$f")
        used_default=true
      fi
    fi
  fi

  tmp=$(mktemp "$out.XXXXXX")
  # With no file, inputs reads the empty stdin: trunks is [].
  jq -n --arg repo "$repo" --arg default "$default" --argjson used "$used_default" \
    --argjson skipped "$skipped" \
    '{ok: true, repo: $repo, default_branch: (if $default == "" then null else $default end),
      used_default: $used, skipped: $skipped, trunks: [inputs]}' \
    "${files[@]}" </dev/null >"$tmp" || {
    rm -f "$tmp"
    rm -rf "$dir"
    echo "trunk CI for $ORG/$repo: could not write $out" >&2
    return 1
  }
  rm -rf "$dir"
  mv "$tmp" "$out"
}
