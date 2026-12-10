# shellcheck shell=bash
# orgami where — which trunk holds a change: a pull request, a commit or a
# branch, checked against each trunk by ancestry, by a cherry-pick marker, by
# the same patch, and by a port still open in the reading. `--gap A B` lists
# the commits on A that B holds by none of those.
#
# Local git in the repo's checkout, plus one `gh pr view` for a PR number. This
# file gathers; lib/where.jq decides each trunk's status and writes the text,
# so the order of the evidence and every word of it live in one place.

# shellcheck source=lib/now.sh
source "$ROOT/lib/now.sh"

WHERE_USAGE='orgami where <PR number | sha | branch> [--repo R] [--on staging,main,dev] [--no-fetch] [--json]
       orgami where --gap <from> <to> [--repo R] [--since 30d] [--no-fetch] [--json]'

# A trunk name reaches git as `refs/remotes/origin/<t>`; one that starts with a
# dash or holds anything a branch name does not is refused before it gets there.
_where_valid_branch() {
  [[ $1 =~ ^[A-Za-z0-9._/-]+$ && $1 != -* && $1 != *..* ]]
}

# _where_git <args...> — git in the checkout, never paged, never coloured.
_where_git() {
  git -C "$WHERE_CO" -c core.quotepath=off -c color.ui=never "$@"
}

_where_has_trunk() {
  _where_git rev-parse --verify -q "refs/remotes/origin/$1" >/dev/null 2>&1
}

# _where_repo <--repo value> — the watched repo this command is about: the
# flag, else the checkout we stand in, else the only watched one.
_where_repo() {
  local flag=$1 slug owner names
  if [[ -n $flag ]]; then
    now_canonical_repo "$flag" ||
      die "--repo: no watched or mapped repository called '$flag' — orgami now --setup --repos adds one"
    return 0
  fi
  if slug=$(now_origin_slug); then
    owner=${slug%%/*}
    if [[ ${owner,,} == "${ORG,,}" ]] && now_canonical_repo "${slug#*/}"; then return 0; fi
  fi
  names=$(now_repos)
  [[ $(jq length <<<"$names") == 1 ]] || die "which repository? pass --repo, one of: $(jq -r 'join(", ")' <<<"$names")"
  jq -r '.[0]' <<<"$names"
}

# _where_checkout <repo> — the cwd's toplevel when it is a checkout of <repo>,
# else the configured or recorded one. Dies naming the setup flag that fixes it.
_where_checkout() {
  local repo=$1 top slug canon co
  if top=$(git rev-parse --show-toplevel 2>/dev/null) && slug=$(now_origin_slug "$top") &&
    canon=$(now_canonical_repo "${slug#*/}" 2>/dev/null) && [[ $canon == "$repo" ]]; then
    printf '%s\n' "$top"
    return 0
  fi
  co=$(now_checkout "$repo") ||
    die "no checkout of $repo known — run where inside one, or: orgami now --setup --checkout $repo=<path>"
  git -C "$co" rev-parse --git-dir >/dev/null 2>&1 ||
    die "$co is not a git checkout — fix it with: orgami now --setup --checkout $repo=<path>"
  printf '%s\n' "$co"
}

# _where_fetch <trunk...> — fetch only these trunks, under a deadline. A failed
# fetch is said and survives: the answer then holds as of the last fetch, and
# the output says how old that is.
_where_fetch() {
  local -a specs=()
  local t err
  for t in "$@"; do specs+=("+refs/heads/$t:refs/remotes/origin/$t"); done
  ((${#specs[@]})) || return 1
  log "fetching ${*} from origin"
  err=$(mktemp)
  if run_with_timeout 20 git -C "$WHERE_CO" fetch --quiet --no-tags origin "${specs[@]}" 2>"$err"; then
    rm -f "$err"
    return 0
  fi
  log "fetch failed ($(tail -n 1 "$err" 2>/dev/null)) — answering from the last fetch"
  rm -f "$err"
  return 1
}

# _where_trunks <--on value> — WHERE_TRUNKS, the trunks to check: the named
# ones, else the configured trunks present as origin/<t>, else origin's
# default branch. Set here rather than echoed, so a refusal ends the command
# and not a subshell.
_where_trunks() {
  local on=$1 t def
  local -a named=()
  WHERE_TRUNKS=()
  if [[ -n $on ]]; then
    IFS=, read -r -a named <<<"$on"
    for t in "${named[@]}"; do
      t=${t//[[:space:]]/}
      [[ -n $t ]] || continue
      _where_valid_branch "$t" || die "--on: '$t' is not a branch name"
      WHERE_TRUNKS+=("$t")
    done
    ((${#WHERE_TRUNKS[@]})) || die "--on names no trunk, e.g. --on staging,main"
    return 0
  fi
  while IFS= read -r t; do
    [[ -n $t ]] && _where_valid_branch "$t" && _where_has_trunk "$t" || continue
    WHERE_TRUNKS+=("$t")
  done < <(jq -r '.trunks[]? | strings' <<<"$NOW_CFG")
  ((${#WHERE_TRUNKS[@]})) && return 0
  def=$(_where_git symbolic-ref -q --short refs/remotes/origin/HEAD 2>/dev/null) || def=""
  def=${def#origin/}
  [[ -n $def ]] || die "none of the trunks ($(jq -r '.trunks | join(", ")' <<<"$NOW_CFG")) is in $WHERE_CO as origin/<trunk> — run: git -C $WHERE_CO fetch origin, or name them with --on"
  WHERE_TRUNKS=("$def")
}

# _where_patch_ids <sha...> — "patch-id sha" for each non-merge commit that is
# in this checkout. A merge has no patch of its own to compare.
_where_patch_ids() {
  local s parents
  for s in "$@"; do
    _where_git cat-file -e "$s^{commit}" 2>/dev/null || continue
    parents=$(_where_git rev-list --parents -n 1 "$s" 2>/dev/null) || continue
    [[ $(wc -w <<<"$parents") -le 2 ]] || continue
    _where_git show --no-ext-diff --format=%H "$s" 2>/dev/null | git patch-id --stable 2>/dev/null || true
  done
}

# _where_local <subject> — the subject with what this checkout knows of its
# candidates: which are merges, which are not here at all, the shas each one's
# own `cherry picked from commit` lines name, the commits whose presence makes
# the change whole (units), and the paths of their own diffs. gh's file list is
# the PR's net diff, capped at 100 files: a commit touching a file outside it
# (one a later commit reverted, or the 101st) could never match by patch.
_where_local() {
  local subject=$1 c parents lines=$WHERE_TMP/local.lines body=$WHERE_TMP/local.body
  : >"$lines"
  while IFS= read -r c; do
    [[ -n $c ]] || continue
    if ! _where_git cat-file -e "$c^{commit}" 2>/dev/null; then
      jq -nc --arg c "$c" '{c: $c, missing: true}' >>"$lines"
      continue
    fi
    parents=$(_where_git rev-list --parents -n 1 "$c" 2>/dev/null) || parents=""
    if [[ $(wc -w <<<"$parents") -gt 2 ]]; then
      jq -nc --arg c "$c" '{c: $c, merge: true}' >>"$lines"
      continue
    fi
    _where_git log -1 --format=%B "$c" >"$body" 2>/dev/null || : >"$body"
    _where_git diff-tree --no-commit-id --name-only -r --root "$c" 2>/dev/null |
      jq -Rsc --arg c "$c" --rawfile b "$body" '{c: $c, paths: (split("\n") | map(select(length > 0))),
        named: [$b | scan("cherry picked from commit ([0-9a-f]{7,40})") | .[0]]}' >>"$lines"
  done < <(jq -r '.candidates[]' <<<"$subject")
  jq -c --slurpfile c "$lines" '
    ([$c[] | select(.merge) | .c]) as $merges
    | ([$c[] | select(.paths) | .paths[]] | unique) as $paths
    | .merges = $merges
    | .missing_local = [$c[] | select(.missing) | .c]
    | .units = [(if (.commits // []) == [] then .candidates else .commits end)[] | . as $x | select(any($merges[]; . == $x) | not)]
    | .named = ([$c[] | .c as $k | (.named // [])[] | {candidate: $k, sha: .}] + (.named // []) | unique)
    | if ($paths | length) > 0 then .paths = $paths else . end' <<<"$subject"
}

# _where_subject <ref> — facts about the PR, commit or branch: the candidates
# (shas whose presence on a trunk answers the question), the tips (whose
# ancestry does), the paths the same-patch search is limited to, and the date
# every search goes back to.
_where_subject() {
  local ref=$1 n raw err sha tip best bestn c t paths
  # A number is a PR, except seven digits or more that name a commit here: an
  # abbreviated sha can be all digits, and no PR number is that long yet.
  if [[ $ref =~ ^#([0-9]+)$ || ($ref =~ ^([0-9]+)$ && (${#ref} -lt 7 ||
    -z $(_where_git rev-parse --verify -q "$ref^{commit}" 2>/dev/null))) ]]; then
    n=${BASH_REMATCH[1]}
    err=$(mktemp)
    raw=$(run_with_timeout 20 gh pr view "$n" --repo "$ORG/$WHERE_REPO" \
      --json number,title,url,state,mergedAt,mergeCommit,baseRefName,createdAt,commits,files 2>"$err") || {
      local msg
      msg=$(tail -n 1 "$err" 2>/dev/null)
      rm -f "$err"
      gh_auth_die "$msg"
      die "gh pr view $n --repo $ORG/$WHERE_REPO failed: ${msg:-timed out after 20 s} — check the number, or pass a sha or a branch"
    }
    rm -f "$err"
    jq -c '
      {kind: "pr", ref: ("#" + (.number | tostring)), number, url, state, merged_at: .mergedAt,
       base: .baseRefName, created: .createdAt, title,
       merge_commit: (.mergeCommit.oid // null),
       commits: [.commits[]?.oid | strings],
       named: [.commits[]? | .oid as $k | (.messageBody // "" | strings | [scan("cherry picked from commit ([0-9a-f]{7,40})") | .[0]])[]
               | {candidate: $k, sha: .}],
       paths: [.files[]?.path | strings],
       tips: ([.mergeCommit.oid // empty] + ([.commits[]?.oid | strings] | if length > 0 then [last] else [] end)),
       start: .createdAt}
      | .candidates = ([.merge_commit // empty] + .commits | unique)' <<<"$raw" 2>/dev/null ||
      die "gh pr view $n answered something that is not a pull request — check the number"
    return 0
  fi

  _where_valid_branch "$ref" || die "'$ref' is neither a PR number, a sha nor a branch name"
  if [[ $ref =~ ^[0-9a-f]{7,40}$ ]] && sha=$(_where_git rev-parse --verify -q "$ref^{commit}" 2>/dev/null); then
    _where_git diff-tree --no-commit-id --name-only -r --root "$sha" |
      jq -Rsc --arg ref "$ref" --arg sha "$sha" --argjson start "$(_where_git log -1 --format=%ct "$sha")" '
      {kind: "sha", ref: $ref, sha: $sha, tips: [$sha], candidates: [$sha],
       paths: (split("\n") | map(select(length > 0))), start: $start}'
    return 0
  fi

  tip=""
  for c in "refs/remotes/origin/${ref#origin/}" "refs/heads/$ref"; do
    tip=$(_where_git rev-parse --verify -q "$c^{commit}" 2>/dev/null) && break
    tip=""
  done
  [[ -n $tip ]] || die "no PR number, commit or branch '$ref' in $WHERE_CO — a branch only on GitHub needs: git -C $WHERE_CO fetch origin ${ref#origin/}"

  # The base is the trunk the branch has the fewest commits beyond, as near
  # picks it: among every configured trunk here, not only the --on ones, since
  # asking whether a dev branch is on main must not take main for its base. A
  # trunk more than max_ahead commits away is no base (an unrelated history
  # counts in full), and with none the tip alone is the branch's own work.
  local max_ahead
  max_ahead=$(jq -r '.max_ahead // 100' <<<"$NOW_CFG")
  [[ $max_ahead =~ ^[0-9]+$ ]] || max_ahead=100
  best="" bestn=""
  while IFS= read -r t; do
    [[ -n $t ]] && _where_valid_branch "$t" && _where_has_trunk "$t" || continue
    n=$(_where_git rev-list --count "refs/remotes/origin/$t..$tip" 2>/dev/null) || continue
    ((n <= max_ahead)) || continue
    if [[ -z $bestn ]] || ((n < bestn)); then best=$t bestn=$n; fi
  done < <({ printf '%s\n' "${WHERE_TRUNKS[@]}"; jq -r '.trunks[]? | strings' <<<"$NOW_CFG"; } | awk '!seen[$0]++')
  local -a own=()
  if [[ -n $best ]]; then
    while IFS= read -r c; do [[ -n $c ]] && own+=("$c"); done < <(
      _where_git rev-list --no-merges --max-count="$max_ahead" "refs/remotes/origin/$best..$tip"
    )
  fi
  # A branch already merged into its base has no work of its own left, but
  # its tip still answers for it on the other trunks. `ahead` is the count the
  # header states: a fallback candidate is not a commit beyond the base.
  local -a cands=("${own[@]}")
  ((${#cands[@]})) || cands=("$tip")
  printf '%s\n' "${own[@]}" >"$WHERE_TMP/own"
  printf '%s\n' "${cands[@]}" >"$WHERE_TMP/cands"
  for c in "${cands[@]}"; do _where_git diff-tree --no-commit-id --name-only -r --root "$c"; done |
    jq -Rsc --arg ref "${ref#origin/}" --arg tip "$tip" --arg base "$best" --arg ahead "${bestn:-}" \
      --rawfile own "$WHERE_TMP/own" --rawfile cands "$WHERE_TMP/cands" \
      --argjson start "$(_where_git log -1 --format=%ct "${cands[${#cands[@]}-1]}")" --argjson max "$max_ahead" '
    ($own | split("\n") | map(select(length > 0))) as $own
    | ($cands | split("\n") | map(select(length > 0))) as $cands
    | {kind: "branch", ref: $ref, sha: $tip, base: (if $base == "" then null else $base end), max_ahead: $max,
       ahead: (if $ahead == "" then null else ($ahead | tonumber) end),
       tips: [$tip], candidates: $cands, commits: $own, paths: (split("\n") | map(select(length > 0)) | unique),
       start: $start}'
}

# _where_one_trunk <n> <trunk> <subject> <candidate patch ids> — the evidence
# on one trunk, cheapest first, stopping at the first kind that holds, as
# where.jq reads it in the same order. git's NUL-separated output goes through
# files: bash drops NUL bytes from a variable.
_where_one_trunk() {
  local n=$1 t=$2 subject=$3 cand_ids=$4 since tip anc="" alts matches="" tids origins="" c x covered=false patched=false
  local m=$WHERE_TMP/markers-$n s=$WHERE_TMP/subjects-$n o=$WHERE_TMP/origins-$n p=$WHERE_TMP/patches-$n
  local -a paths=() cands=()
  local r=refs/remotes/origin/$t
  : >"$m"
  : >"$s"
  : >"$o"
  : >"$p"
  since=$(jq -r '.since' <<<"$subject")
  if ! _where_has_trunk "$t"; then
    jq -nc --arg t "$t" --arg s "$since" '{trunk: $t, exists: false, since: $s}'
    return 0
  fi
  while IFS= read -r tip; do
    [[ -n $tip ]] || continue
    if _where_git merge-base --is-ancestor "$tip" "$r" 2>/dev/null; then anc=$tip; break; fi
  done < <(jq -r '.tips[]' <<<"$subject")
  if [[ -z $anc ]]; then
    mapfile -t cands < <(jq -r '.candidates[]' <<<"$subject")
    alts=$(printf '%s\n' "${cands[@]}" | cut -c1-7 | paste -sd '|' -)
    if [[ -n $alts ]]; then
      _where_git log "$r" --since="$since" -E --grep="cherry picked from commit ($alts)" \
        --format='%x1e%H%x00%s%x00%B' >"$m" 2>/dev/null || : >"$m"
    fi
    # The other way round: a candidate that is itself a `cherry-pick -x` of a
    # commit already on this trunk (a back-port) is there. Its original is older
    # than the change, so neither the marker nor the patch search above reaches it.
    while IFS=$'\t' read -r c x; do
      [[ -n $x ]] || continue
      if _where_git merge-base --is-ancestor "$x" "$r" 2>/dev/null; then origins+="$c $x"$'\n'; fi
    done < <(jq -r '.named[]? | [.candidate, .sha] | @tsv' <<<"$subject")
    # Whole when the merge or squash commit is carried, or every one of the
    # change's own commits is; else the patch search looks for the rest.
    printf '%s' "$origins" >"$o"
    covered=$(jq -r --rawfile m "$m" --rawfile o "$o" '
      . as $s
      | def same($a; $b): ($a | startswith($b)) or ($b | startswith($a));
      ([$m | scan("cherry picked from commit ([0-9a-f]{7,40})") | .[0]]
       + [$o | split("\n")[] | select(length > 0) | split(" ")[0]]) as $hit
      | def hit($c): any($hit[]; same(.; $c));
      ($s.merge_commit != null and hit($s.merge_commit))
      or ((($s.units // []) | length) > 0 and all($s.units[]; hit(.)))' <<<"$subject")
  fi
  if [[ -z $anc && $covered != true && -n $cand_ids ]]; then
    mapfile -t paths < <(jq -r '.paths[]' <<<"$subject")
    # Limited to the subject's paths: from seconds per trunk to well under one,
    # and a commit that carries the patch among other changes still matches.
    # A change with more paths than one exec takes (a branch cut from an
    # unrelated trunk lists every file) is searched without the limit: slower,
    # never an "Argument list too long".
    (($(printf '%s\n' "${paths[@]}" | wc -c) < 65536)) || paths=(.)
    if ((${#paths[@]})); then
      patched=true
      tids=$(_where_git log -p --no-merges --no-ext-diff --since="$since" "$r" -- "${paths[@]}" 2>/dev/null |
        git patch-id --stable 2>/dev/null) || tids=""
      matches=$(awk 'NR == FNR { c[$1] = $2; next } ($1 in c) { print c[$1], $2 }' \
        <(printf '%s\n' "$cand_ids") <(printf '%s\n' "$tids"))
      if [[ -n $matches ]]; then
        printf '%s\n' "$matches" >"$p"
        awk '{ print $2 }' "$p" | _where_git log --no-walk=unsorted --stdin --format='%x1e%H%x00%s%x00' \
          >"$s" 2>/dev/null || : >"$s"
      fi
    fi
  fi
  printf '%s' "$origins" >"$o"
  jq -nc --arg t "$t" --arg s "$since" --arg anc "$anc" --rawfile m "$m" --rawfile p "$p" --rawfile subj "$s" \
    --rawfile o "$o" --argjson patched "$patched" '
    {trunk: $t, exists: true, since: $s, ancestor: (if $anc == "" then null else $anc end),
     markers: $m, origins: [$o | split("\n")[] | select(length > 0) | split(" ") | {candidate: .[0], sha: .[1]}],
     patches: $p, patch_subjects: $subj, patch_searched: $patched}'
}

_where_reading() {
  if [[ -f $NOW_DIR/now.json ]] && jq -e 'type == "object"' "$NOW_DIR/now.json" >/dev/null 2>&1; then
    echo "$NOW_DIR/now.json"
  else
    echo /dev/null
  fi
}

# _where_render <facts file> — where.jq over the gathered facts, as text or
# JSON. The facts hold whole commit logs, so they travel as a file: as one
# argument they pass exec's 128 KiB limit on a busy trunk.
_where_render() {
  local facts=$1 people
  people=$(_now_people)
  jq -n -r -L "$ROOT/lib" --slurpfile facts "$facts" --slurpfile reading "$(_where_reading)" \
    --argjson cfg "$NOW_CFG" --argjson people "$people" --argjson now "$(now_epoch)" \
    --arg org "$ORG" --arg mode "$WHERE_OUT" -f "$ROOT/lib/where.jq" ||
    die "could not assemble the answer — rerun with the same arguments and --json to see the facts"
}

# _where_fetch_facts <fetched> <trunk...> — the age is the oldest of the
# trunks' own: one fetched a minute ago says nothing about the others.
_where_fetch_facts() {
  local fetched=$1 t a age=""
  shift
  for t in "$@"; do
    _where_has_trunk "$t" || continue
    a=$(near_fetch_age "$WHERE_CO" "$t")
    [[ $a =~ ^-?[0-9]+$ ]] || continue
    if [[ -z $age ]] || ((a > age)); then age=$a; fi
  done
  jq -nc --argjson f "$fetched" --arg age "$age" \
    '{fetched: $f, age: (if $age == "" then null else ($age | tonumber | if . < 0 then 0 else . end) end)}'
}

_where_ref() {
  local ref=$1 fetched=$2 subject cand_ids i
  local -a cands=()
  subject=$(_where_subject "$ref") || exit 1
  # Every search goes back to one day before the change began: a port is made
  # after the change it carries, and the day absorbs clock skew between machines.
  subject=$(jq -c -L "$ROOT/lib" --argjson now "$(now_epoch)" 'include "now";
    .since = ((.start | now_epoch_of) // ($now - 90 * 86400) | . - 86400 | floor | todate)' <<<"$subject")
  subject=$(_where_local "$subject")
  mapfile -t cands < <(jq -r '.candidates[]' <<<"$subject")
  cand_ids=$(_where_patch_ids "${cands[@]}")
  for i in "${!WHERE_TRUNKS[@]}"; do _where_one_trunk "$i" "${WHERE_TRUNKS[i]}" "$subject" "$cand_ids"; done |
    jq -sc . >"$WHERE_TMP/trunks.json"
  printf '%s\n' "$subject" >"$WHERE_TMP/subject.json"
  jq -nc --slurpfile s "$WHERE_TMP/subject.json" --slurpfile tr "$WHERE_TMP/trunks.json" --arg repo "$WHERE_REPO" \
    --argjson fetch "$(_where_fetch_facts "$fetched" "${WHERE_TRUNKS[@]}")" \
    '{kind: $s[0].kind, repo: $repo, subject: $s[0], trunks: $tr[0], fetch: $fetch}' >"$WHERE_TMP/facts.json"
  _where_render "$WHERE_TMP/facts.json"
}

# --gap A B: the commits on A, within --since, that B holds by no ancestry,
# same patch or marker. The markers are read both ways: B carries one naming
# the candidate, or the candidate names a sha already on B (it was itself a
# port from B).
#
# Same patch is matched by hand, not by --cherry-mark: its --since bounds B's
# side too, so a commit ported to A inside the window from an original on B
# older than it read as missing. B is read back to the oldest author date on
# A's side instead — a cherry-pick keeps the original's author date, and the
# original was committed no earlier than that.
_where_gap() {
  local from=$1 to=$2 days=$3 fetched=$4 since log bmarks named s oldest horizon
  local same=$WHERE_TMP/gap.same onb=$WHERE_TMP/gap.onb
  local fr=refs/remotes/origin/$from tr=refs/remotes/origin/$to
  for s in "$from" "$to"; do
    _where_has_trunk "$s" || die "origin/$s is not in $WHERE_CO — run: git -C $WHERE_CO fetch origin $s"
  done
  since=$(jq -nr --argjson now "$(now_epoch)" --argjson d "$days" '$now - $d * 86400 | todate')
  log=$WHERE_TMP/gap.log bmarks=$WHERE_TMP/gap.markers
  _where_git log --no-merges --since="$since" \
    --format='%x1e%H%x00%an%x00%ct%x00%s%x00%B' "$tr..$fr" >"$log"
  oldest=$(_where_git log --no-merges --since="$since" --format=%at "$tr..$fr" | sort -n | head -n 1)
  horizon=$(jq -nr --arg since "$since" --arg o "$oldest" \
    '[($since | fromdate), ($o | tonumber? // empty)] | min - 86400 | todate')
  awk 'NR == FNR { b[$1]; next } ($1 in b) { print $2 }' \
    <(_where_git log -p --no-merges --no-ext-diff --since="$horizon" "$fr..$tr" | git patch-id --stable) \
    <(_where_git log -p --no-merges --no-ext-diff --since="$since" "$tr..$fr" | git patch-id --stable) >"$same"
  _where_git log "refs/remotes/origin/$to" --since="$since" -E --grep='cherry picked from commit [0-9a-f]{7}' \
    --format='%x1e%H%x00%B' >"$bmarks"
  named=$(jq -Rsr '[scan("cherry picked from commit ([0-9a-f]{7,40})")[0]] | unique | .[]' "$log")
  : >"$onb"
  while IFS= read -r s; do
    [[ -n $s ]] || continue
    if _where_git merge-base --is-ancestor "$s" "refs/remotes/origin/$to" 2>/dev/null; then printf '%s\n' "$s" >>"$onb"; fi
  done <<<"$named"
  jq -nc --arg from "$from" --arg to "$to" --arg since "$since" --argjson days "$days" \
    --rawfile log "$log" --rawfile bm "$bmarks" --rawfile onb "$onb" --arg repo "$WHERE_REPO" --rawfile same "$same" \
    --argjson fetch "$(_where_fetch_facts "$fetched" "$from" "$to")" '
    {kind: "gap", repo: $repo, from: $from, to: $to, since: $since, days: $days,
     log: $log, same_patch: ($same | split("\n") | map(select(length > 0))), to_markers: $bm,
     named_on_to: ($onb | split("\n") | map(select(length > 0))), fetch: $fetch}' >"$WHERE_TMP/facts.json"
  _where_render "$WHERE_TMP/facts.json"
}

cmd_where() {
  local ref="" repo="" on="" fetch=true gap=false from="" to="" since="" days slug fetched=false
  WHERE_OUT=text
  while (($#)); do
    case $1 in
      -h | --help) printf 'usage: %s\n' "$WHERE_USAGE"; return 0 ;;
      --repo) need_arg "$1" $# "--repo wants a repository name"; repo=$2; shift 2 ;;
      --on) need_arg "$1" $# "--on wants trunk names, e.g. --on staging,main"; on=$2; shift 2 ;;
      --no-fetch) fetch=false; shift ;;
      --json) WHERE_OUT=json; shift ;;
      --since) need_arg "$1" $# "--since wants days, e.g. --since 30d"; since=$2; shift 2 ;;
      --gap)
        (($# >= 3)) || die "--gap wants two trunks, e.g. --gap staging main — usage: orgami where --help"
        gap=true from=$2 to=$3
        shift 3 ;;
      -*) die "unknown flag: $1 — usage: orgami where --help" ;;
      *)
        [[ -z $ref ]] || die "one PR, sha or branch at a time — usage: orgami where --help"
        ref=$1
        shift ;;
    esac
  done
  if $gap; then
    [[ -z $ref ]] || die "--gap takes no PR, sha or branch — usage: orgami where --help"
    [[ -z $on ]] || die "--on does not go with --gap: the two trunks are the gap's — usage: orgami where --help"
    _where_valid_branch "$from" && _where_valid_branch "$to" || die "--gap wants two branch names, got '$from' '$to'"
    [[ $from != "$to" ]] || die "--gap wants two different trunks"
    since=${since:-30d}
    [[ $since =~ ^([1-9][0-9]{0,3})d?$ ]] || die "--since wants days, e.g. --since 30d, got '$since'"
    days=${BASH_REMATCH[1]}
  else
    [[ -n $ref ]] || die "where wants a PR number, a sha or a branch — usage: $WHERE_USAGE"
    [[ -z $since ]] || die "--since goes with --gap — usage: orgami where --help"
  fi

  if [[ -z ${ORGAMI_COMPANY:-} ]] && slug=$(now_origin_slug); then
    now_pick_company "${slug#*/}" "${slug%%/*}" || true
  fi
  now_load
  now_require
  WHERE_TMP=$(mktemp -d)
  trap 'rm -rf "$WHERE_TMP"' EXIT
  WHERE_REPO=$(_where_repo "$repo") || exit 1
  WHERE_CO=$(_where_checkout "$WHERE_REPO") || exit 1

  if $gap; then
    if $fetch; then _where_fetch "$from" "$to" && fetched=true; fi
    _where_gap "$from" "$to" "$days" "$fetched"
    return 0
  fi

  # Without --on, the trunks are the ones this checkout already has, read
  # before the fetch: a trunk the clone never had is not fetched in.
  _where_trunks "$on"
  if $fetch; then _where_fetch "${WHERE_TRUNKS[@]}" && fetched=true; fi
  _where_ref "$ref" "$fetched"
}
