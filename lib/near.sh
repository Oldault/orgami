# shellcheck shell=bash
# orgami near — the other work in flight that touches the paths I am changing:
# who else has them open, in which pull request or pushed branch, and what
# that means for my base trunk (design §4, §6.1, §6.2, §6.4).
#
# This file gathers the local facts (repo, branch, base, how far behind, the
# paths) from git; lib/near.jq decides and renders. It reads the cached
# reading and never writes one: a stale or missing reading starts a detached
# `now --refresh`, and nothing here fetches, calls gh, or builds the commit log.

# shellcheck source=/dev/null
declare -F now_load >/dev/null || source "$ROOT/lib/now.sh"
# shellcheck source=/dev/null
declare -F now_cochange >/dev/null || source "$ROOT/lib/now_log.sh"

NEAR_USAGE='orgami near [<path>...] [--repo R] [--base B] [--staged] [--file P] [--refresh [--timeout S]] [--json]
                   [--hook [--alert] | --brief | --line]'

# _near_rel <toplevel> <cwd prefix> <path>... — the paths relative to the
# toplevel, as a JSON array. A path outside the checkout is dropped. A
# directory keeps a trailing slash, so near.jq matches the files under it and
# not the bare name, which no file path ever equals.
_near_rel() {
  local top=$1 prefix=$2 p d r
  shift 2
  local -a out=()
  for p in "$@"; do
    [[ -n $p ]] || continue
    if [[ $p == /* ]]; then
      if [[ $p != "$top"/* ]]; then
        # A symlinked path to the same checkout: resolve its directory.
        d=$(cd "$(dirname "$p")" 2>/dev/null && pwd -P) || d=""
        [[ -n $d ]] && p=$d/$(basename "$p")
      fi
      [[ $p == "$top"/* ]] || continue
      r=${p#"$top"/}
    else
      r=$prefix$p
    fi
    [[ $r != */ && -d $top/$r ]] && r+=/
    out+=("$r")
  done
  jq -nc '[$ARGS.positional[]
           | endswith("/") as $dir
           | reduce split("/")[] as $s ([];
               if $s == "" or $s == "." then .
               elif $s == ".." then (if length == 0 then [".."] else .[:-1] end)
               else . + [$s] end)
           | select(length > 0 and .[0] != "..") | join("/") + (if $dir then "/" else "" end)] | unique' --args "${out[@]}"
}

# _near_nul_json — NUL-separated names on stdin to a JSON array.
_near_nul_json() {
  jq -Rsc 'split("\u0000") | map(select(. != "")) | unique'
}

# _near_record_checkout <repo> <toplevel> — remember where this repo is
# checked out, so a refresh can extend the commit log without any setup. A
# path already recorded that still exists is kept: a second worktree of the
# same repo is no better a place to read origin/<trunk> from.
_near_record_checkout() {
  local repo=$1 top=$2 f=$NOW_DIR/checkouts.json cur="" src=/dev/null tmp
  if [[ -f $f ]] && jq -e 'type == "object"' "$f" >/dev/null 2>&1; then
    src=$f
    cur=$(jq -r --arg r "$repo" '.[$r] // empty | strings' "$f" 2>/dev/null) || cur=""
  fi
  [[ -n $cur && -d $cur ]] && return 0
  tmp=$(mktemp "$NOW_DIR/.checkouts.XXXXXX") || return 0
  if jq -n --arg r "$repo" --arg p "$top" --slurpfile old "$src" '($old[0] // {}) + {($r): $p}' >"$tmp"; then
    chmod 600 "$tmp"
    mv "$tmp" "$f"
  else
    rm -f "$tmp"
  fi
}

# _near_ref <toplevel> <branch> — the ref a base resolves to: the remote one
# as last fetched, else a local branch (a stack whose base was never pushed).
_near_ref() {
  local top=$1 b=$2
  if git -C "$top" rev-parse --verify -q "refs/remotes/origin/$b^{commit}" >/dev/null 2>&1; then
    echo "refs/remotes/origin/$b"
  elif git -C "$top" rev-parse --verify -q "refs/heads/$b^{commit}" >/dev/null 2>&1; then
    echo "refs/heads/$b"
  else
    return 1
  fi
}

# _near_main <mode> <base flag> <repo flag> <file> <staged> <refresh> <timeout> [paths...]
# Mode is text, brief, json, line, hook or alert. Hook and alert run inside a
# subshell whose every failure is silence, so a die here is the "say nothing"
# of a hook.
_near_main() {
  local mode=$1 base_flag=$2 repo_flag=$3 file=$4 staged=$5 refresh=$6 timeout=$7
  shift 7
  local hook=false wd=$PWD top slug owner rname here co repo branch prefix
  local info pr_base trunks t base="" base_source=none base_ref="" base_sha="" behind="" fetch_age
  local best="" best_n="" lr n_behind n_ahead max_ahead paths cochange=null hot='[]' ws=null hf
  local age max people result refreshed="" work
  [[ $mode == hook || $mode == alert ]] && hook=true

  # The Edit hook names a file whose directory may not exist yet (a Write
  # creating it): the checkout is found from the nearest directory that does.
  if [[ -n $file && $file == /* ]]; then
    wd=$(dirname "$file")
    while [[ ! -d $wd && $wd != / ]]; do wd=$(dirname "$wd"); done
  fi
  local outside="not a checkout of a repo in now.repos — cd into one, or add it: orgami now --setup --repos <repo>"
  top=$(git -C "$wd" rev-parse --show-toplevel 2>/dev/null) || die "$outside"
  slug=$(now_origin_slug "$top") || die "$outside"
  owner=${slug%%/*}
  rname=${slug#*/}
  now_pick_company "${repo_flag:-$rname}" "$owner" || true
  now_load
  now_require
  [[ $(tr '[:upper:]' '[:lower:]' <<<"$ORG") == "$(tr '[:upper:]' '[:lower:]' <<<"$owner")" ]] || die "$outside"
  here=$(now_canonical_repo "$rname" 2>/dev/null) || here=""
  repo=$(now_canonical_repo "${repo_flag:-$rname}") || die "$outside"
  jq -e --arg r "$repo" 'any(.[]; . == $r)' <<<"$(now_repos)" >/dev/null || die "$outside"
  # --repo naming another repository answers from that repository's own
  # checkout: its branch, base and paths, never this one's matched against
  # somebody else's pull requests.
  if [[ $repo != "$here" ]]; then
    co=$(now_checkout "$repo") ||
      die "--repo $repo: this is a checkout of $rname, and no checkout of $repo is known — run near inside one, or: orgami now --setup --checkout $repo=<path>"
    top=$(git -C "$co" rev-parse --show-toplevel 2>/dev/null) && slug=$(now_origin_slug "$top") &&
      [[ $(now_canonical_repo "${slug#*/}" 2>/dev/null) == "$repo" ]] ||
      die "--repo $repo: $co is not a checkout of $repo — fix it with: orgami now --setup --checkout $repo=<path>"
    wd=$top
  fi

  branch=$(git -C "$top" rev-parse --abbrev-ref HEAD 2>/dev/null) || branch=""
  [[ $branch == HEAD ]] && branch=""
  [[ $repo == "$here" ]] && _near_record_checkout "$repo" "$top"

  if [[ $refresh == true ]]; then
    refreshed=true
    (_now_refresh false "$timeout" true text '{}') || {
      refreshed=false
      log "the refresh did not finish — showing the reading there is"
    }
  fi
  if [[ ! -f $NOW_DIR/now.json ]]; then
    if [[ $hook == true ]]; then
      now_refresh_background
      return 0
    fi
    die "no reading yet — run: orgami now --refresh"
  fi

  # One pass over the reading: is it one, the base of this branch's open PR,
  # and the trunks it read CI for (a default branch outside now.trunks).
  info=$(jq -r --arg r "$repo" --arg b "$branch" '
    if .version != 1 then error("not a reading") else . end
    | (first(.work[]? | select(.type == "pr" and .repo == $r and .branch == $b and $b != "") | .base | strings) // ""),
      ([.trunks[]? | select(.repo == $r) | .branch | strings] | join("\n"))' "$NOW_DIR/now.json" 2>/dev/null) ||
    {
      # A reading that cannot be parsed never ages out by itself, so without
      # this a hook would stay silent until somebody ran a refresh by hand.
      # The 60 s backoff in now_refresh_background bounds how often it starts.
      now_refresh_background
      die "could not read $NOW_DIR/now.json — run: orgami now --refresh"
    }
  pr_base=$(head -1 <<<"$info")
  trunks=$( (jq -r '.trunks[]? | strings' <<<"$NOW_CFG"; tail -n +2 <<<"$info") | awk 'NF && !seen[$0]++')

  age=$(now_reading_age)
  max=$(jq -r '.max_age_minutes' <<<"$NOW_CFG")
  [[ $max =~ ^[0-9]+$ ]] || max=10
  if [[ -z $age ]] || ((age > max * 60)); then
    [[ $hook == true ]] || log "the reading is older than $max min — refreshing in the background"
    now_refresh_background
  fi

  # The base: what I said, else what my open PR targets, else the trunk this
  # branch has the fewest own commits on top of. Fewest ahead, not fewest
  # behind: a branch is normally behind its moving base, and one cut from dev
  # can be barely behind main.
  if [[ -n $base_flag ]]; then
    base=$base_flag base_source=flag
  elif [[ -n $pr_base ]]; then
    base=$pr_base base_source=pr
  elif [[ -n $branch ]]; then
    max_ahead=$(jq -r '.max_ahead' <<<"$NOW_CFG")
    [[ $max_ahead =~ ^[0-9]+$ ]] || max_ahead=100
    while IFS= read -r t; do
      [[ -n $t ]] || continue
      git -C "$top" rev-parse --verify -q "refs/remotes/origin/$t^{commit}" >/dev/null 2>&1 || continue
      lr=$(git -C "$top" rev-list --left-right --count "refs/remotes/origin/$t...HEAD" 2>/dev/null) || continue
      read -r n_behind n_ahead <<<"$lr"
      ((n_ahead <= max_ahead)) || continue
      if [[ -z $best_n ]] || ((n_ahead < best_n)) || ((n_ahead == best_n && n_behind < ${behind:-0})); then
        best=$t best_n=$n_ahead behind=$n_behind
      fi
    done <<<"$trunks"
    [[ -n $best ]] && base=$best base_source=nearest
  fi
  if [[ -n $base ]] && base_ref=$(_near_ref "$top" "$base"); then
    base_sha=$(git -C "$top" merge-base HEAD "$base_ref" 2>/dev/null) || base_sha=""
    if [[ $base_ref == refs/remotes/* && $base_source != nearest ]]; then
      behind=$(git -C "$top" rev-list --count "HEAD..$base_ref" 2>/dev/null) || behind=""
    fi
    [[ $base_ref == refs/remotes/* ]] || behind=""
  else
    behind=""
  fi
  if [[ $base_ref == refs/remotes/* ]]; then fetch_age=$(near_fetch_age "$top" "$base"); else fetch_age=$(git_fetch_age "$top"); fi

  # The paths: named ones, one file, the index, or everything this branch
  # changed since its base plus what is not committed yet. --no-renames lists
  # a moved file under both names: work still editing the old one is a
  # rename/edit conflict, not a stranger.
  prefix=$(git -C "$wd" rev-parse --show-prefix 2>/dev/null) || prefix=""
  if [[ -n $file ]]; then
    if [[ $file == /* ]]; then paths=$(_near_rel "$top" "" "$file"); else paths=$(_near_rel "$top" "$prefix" "$file"); fi
  elif (($#)); then
    paths=$(_near_rel "$top" "$prefix" "$@")
  elif [[ $staged == true ]]; then
    paths=$(git -C "$top" diff --cached --no-renames --name-only -z 2>/dev/null | _near_nul_json)
  else
    paths=$({
      if [[ -n $base_sha ]]; then
        git -C "$top" diff --no-renames --name-only -z "$base_sha" 2>/dev/null || true
      else
        git -C "$top" diff --no-renames --name-only -z HEAD 2>/dev/null || true
      fi
      git -C "$top" ls-files -z -o --exclude-standard 2>/dev/null || true
    } | _near_nul_json)
  fi

  # Co-change reads the cached log of a trunk; the hook, the alert and the
  # one-line form skip it, and nothing here ever builds the log.
  if [[ -n $base ]] && grep -qxF -- "$base" <<<"$trunks"; then
    if [[ $mode != hook && $mode != alert && $mode != line ]]; then
      cochange=$(jq -r '.[]' <<<"$paths" | now_cochange "$NOW_DIR" "$repo" "$base") || cochange=null
    fi
    hf=$(now_log_file "$NOW_DIR" "$repo" "$base" hot)
    if [[ -f $hf ]]; then
      hot=$(jq -c '[.[]? | .path? | strings]' "$hf" 2>/dev/null) || hot='[]'
    fi
  fi

  if [[ -f $DIR/map/repos.json ]]; then
    ws=$(jq -c -L "$ROOT/lib" --arg r "$repo" 'include "now"; if type == "array" then {($r): _now_ws_dirs(.; $r)} else null end' \
      "$DIR/map/repos.json" 2>/dev/null) || ws=null
  fi
  people=$(_now_people)

  # The paths and what is built from them go to jq through files: a branch
  # cut from a trunk it shares no history with changes thousands of files,
  # past what one argument to exec may hold.
  work=$(mktemp -d) || die "could not make a temp dir"
  printf '%s\n' "$paths" >"$work/paths.json"
  printf '%s\n' "$cochange" >"$work/cochange.json"
  if jq -nc --arg repo "$repo" --arg branch "$branch" --arg top "$top" --arg base "$base" \
    --arg src "$base_source" --arg sha "$base_sha" --arg behind "$behind" --arg fa "$fetch_age" \
    --arg refreshed "$refreshed" --slurpfile paths "$work/paths.json" --argjson cfg "$NOW_CFG" \
    --slurpfile cc "$work/cochange.json" '
    def nul: if . == "" then null else . end;
    def num: if . == "" then null else tonumber end;
    {repo: $repo, branch: ($branch | nul), toplevel: $top, base: ($base | nul), base_source: $src,
     base_sha: ($sha | nul), behind: ($behind | num), fetch_age: ($fa | num), paths: $paths[0],
     me: $cfg.me, cochange: $cc[0],
     refreshed: (if $refreshed == "" then null else $refreshed == "true" end)}' >"$work/facts.json" &&
    result=$(jq -n -r -L "$ROOT/lib" --slurpfile reading "$NOW_DIR/now.json" --slurpfile facts "$work/facts.json" \
      --argjson cfg "$NOW_CFG" --argjson people "$people" --argjson workspaces "$ws" --argjson hot "$hot" \
      --argjson now "$(now_epoch)" --arg org "$ORG" --arg mode "$mode" -f "$ROOT/lib/near.jq"); then
    rm -rf "$work"
  else
    rm -rf "$work"
    die "could not read $NOW_DIR/now.json — run: orgami now --refresh"
  fi
  [[ -z $result ]] || printf '%s\n' "$result"
  [[ $hook == false ]] || _near_messages_line "$repo" "$branch"
}

# _near_messages_line <repo> <branch> — for the session start and the edit
# hook, one more line when messages for me are unread (lib/messages.jq):
# counts, PR numbers, logins and ages, never a word of a message. The read
# state is only read here; `orgami messages` is what marks a message read.
_near_messages_line() {
  local f=$NOW_DIR/messages.json st='{"read":{},"sent":{}}' me line
  if [[ -f $f ]] && json_test 'type == "object"' "$f"; then
    st=$(jq -c 'def obj: if type == "object" then . else {} end; {read: (.read | obj), sent: (.sent | obj)}' "$f" 2>/dev/null) ||
      st='{"read":{},"sent":{}}'
  fi
  me=$(jq -r '.me // empty | strings' <<<"$NOW_CFG")
  line=$(jq -r -L "$ROOT/lib" --argjson state "$st" --arg me "$me" --arg repo "$1" --arg branch "$2" \
    --argjson now "$(now_epoch)" 'include "messages"; msg_hook_line($me; $repo; $branch; $state; $now)' \
    "$NOW_DIR/now.json" 2>/dev/null) || return 0
  [[ -z $line ]] || printf '%s\n' "$line"
}

cmd_near() {
  local a hook=false
  for a in "$@"; do
    [[ $a == --hook ]] && hook=true
    [[ $a == -- ]] && break
  done
  # A hook never blocks and never complains: whatever goes wrong, it says
  # nothing and lets the tool call run.
  if [[ $hook == true ]]; then
    (_near_cmd "$@") 2>/dev/null || true
    return 0
  fi
  _near_cmd "$@"
}

_near_cmd() {
  local fmt=text hook=false alert=false brief=false line=false staged=false refresh=false
  local file="" base="" repo="" timeout=60 mode
  local -a paths=()
  while (($#)); do
    case $1 in
      -h | --help) printf 'usage: %s\n' "$NEAR_USAGE"; return 0 ;;
      --json) fmt=json; shift ;;
      --hook) hook=true; shift ;;
      --alert) alert=true; shift ;;
      --brief) brief=true; shift ;;
      --line) line=true; shift ;;
      --staged) staged=true; shift ;;
      --refresh) refresh=true; shift ;;
      --timeout)
        need_arg "$1" $# "--timeout wants seconds, e.g. --timeout 60"
        [[ $2 =~ ^[1-9][0-9]*$ ]] || die "--timeout wants a whole number of seconds, got '$2'"
        timeout=$2; shift 2 ;;
      --file) need_arg "$1" $# "--file wants a path"; file=$2; shift 2 ;;
      --base) need_arg "$1" $# "--base wants a branch, e.g. --base staging"; base=$2; shift 2 ;;
      --repo) need_arg "$1" $# "--repo wants a repository name"; repo=$2; shift 2 ;;
      --) shift; paths+=("$@"); break ;;
      -*) die "unknown flag: $1 — usage: orgami near --help" ;;
      *) paths+=("$1"); shift ;;
    esac
  done
  [[ $alert == false || $hook == true ]] || die "--alert goes with --hook — usage: orgami near --help"
  if [[ $hook == true ]] && { [[ $brief == true || $line == true || $fmt == json || $refresh == true ]]; }; then
    die "--hook prints its own line; it does not go with --brief, --line, --json or --refresh"
  fi
  [[ $line == false || ($brief == false && $fmt == text) ]] || die "--line does not go with --brief or --json"
  [[ -z $file || (${#paths[@]} == 0 && $staged == false) ]] || die "--file is one path; it does not go with other paths or --staged"
  [[ $staged == false || ${#paths[@]} == 0 ]] || die "--staged reads the index; it does not go with named paths"
  if [[ -n $base ]]; then
    git check-ref-format --branch "$base" >/dev/null 2>&1 || die "--base: '$base' is not a branch name"
  fi

  if [[ $hook == true ]]; then
    if [[ $alert == true ]]; then mode=alert; else mode=hook; fi
  elif [[ $line == true ]]; then mode=line
  elif [[ $fmt == json ]]; then mode=json
  elif [[ $brief == true ]]; then mode=brief
  else mode=text; fi

  _near_main "$mode" "$base" "$repo" "$file" "$staged" "$refresh" "$timeout" "${paths[@]}"
}
