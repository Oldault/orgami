# shellcheck shell=bash
# orgami declare — say what I am working on where the team already looks: a
# draft pull request for this branch, with the intent and the zone in an
# orgami block of its description (design §8). The path that needs no Slack.
#
# It writes to GitHub: it pushes the branch and opens or edits a pull request.
# So it runs only by hand. No hook and no MCP tool calls it, now or later: a
# hook fires on an agent's every edit and an MCP tool is one the agent picks by
# itself, and neither is a person deciding to publish work in progress.
#
# It never creates a commit, empty or not. An empty commit breaks the
# `git cherry-pick A..B` ports teams use, so the draft PR waits for the first
# real commit, and until then the command says so and stops.

# shellcheck source=/dev/null
declare -F _near_rel >/dev/null || source "$ROOT/lib/near.sh"

DECLARE_USAGE='orgami declare "<intent>" [--zone <path>]... [--base <trunk>] [--yes] [--dry-run] [--json]'

DECLARE_OPEN='<!-- orgami:declare -->'
DECLARE_CLOSE='<!-- /orgami:declare -->'

# _declare_block <intent> <zones json> — the block that goes in the PR body,
# with no newline after its closing marker so a splice adds nothing around it.
_declare_block() {
  jq -nj --arg intent "$1" --argjson zones "$2" --arg open "$DECLARE_OPEN" --arg close "$DECLARE_CLOSE" '
    [$open, $intent,
     (if ($zones | length) > 0 then "Zone: " + ($zones | map("`" + . + "`") | join(", ")) else empty end),
     "Declared with orgami — the conversation happens in this PR'"'"'s comments.",
     $close]
    | .[0] + "\n" + (.[1:-1] | join("\n\n")) + "\n" + .[-1]'
}

# _declare_splice <block> < body — the body with its orgami block replaced, or
# the block appended when it has none. Everything outside the block comes back
# byte for byte (`-j`: no newline added), so a teammate's edits to the rest of
# the description survive any number of declares. Split, not index: jq 1.6
# counts index() in bytes but slices in code points.
_declare_splice() {
  jq -Rsj --arg block "$1" --arg open "$DECLARE_OPEN" --arg close "$DECLARE_CLOSE" '
    split($open) as $p
    | if ($p | length) == 1 then
        if . == "" then $block
        elif endswith("\n\n") then . + $block
        elif endswith("\n") then . + "\n" + $block
        else . + "\n\n" + $block end
      else
        ($p[1:] | join($open) | split($close)) as $q
        | if ($q | length) == 1 then error("unclosed") else
            $p[0] + $block + ($q[1:] | join($close)) end
      end'
}

# _declare_title <intent> — its first line that is not blank, at most 72
# characters. Not blank: a pasted intent often opens with an empty line, and
# GitHub takes no PR without a title. In jq, which counts code points: bash
# under LANG=C counts bytes and would cut a character in half.
_declare_title() {
  jq -rn --arg i "$1" '
    [$i | split("\n")[] | sub("^\\s+"; "") | sub("\\s+$"; "") | select(. != "")][0] // ""
    | if length > 72 then .[:71] | sub("\\s+$"; "") + "…" else . end'
}

# _declare_rel <cwd prefix> <path> — a relative path from the toplevel, as a
# one-element JSON array; empty when it climbs out of the checkout. Its own
# rather than _near_rel, which lets a `..` above the top cancel a later one.
_declare_rel() {
  jq -nc --arg p "$1$2" '
    reduce ($p | split("/")[]) as $s ({p: [], out: false};
      if $s == "" or $s == "." then .
      elif $s == ".." then (if (.p | length) == 0 then .out = true else .p |= .[:-1] end)
      else .p += [$s] end)
    | if .out or (.p | length) == 0 then [] else [.p | join("/")] end'
}

# _declare_trunks <toplevel> — the branches never to declare from: now.trunks
# and the default branch origin names, one per line.
_declare_trunks() {
  local head
  jq -r '.trunks[]? | strings' <<<"$NOW_CFG"
  head=$(git -C "$1" symbolic-ref -q --short refs/remotes/origin/HEAD 2>/dev/null) || head=""
  [[ -z $head ]] || echo "${head#origin/}"
}

# _declare_nearest <toplevel> <trunks> — the trunk this branch has the fewest
# own commits on top of, as near chooses it; nothing when none is close enough.
_declare_nearest() {
  local top=$1 t lr behind ahead best="" best_n="" best_b="" max
  max=$(jq -r '.max_ahead' <<<"$NOW_CFG")
  [[ $max =~ ^[0-9]+$ ]] || max=100
  while IFS= read -r t; do
    [[ -n $t ]] || continue
    git -C "$top" rev-parse --verify -q "refs/remotes/origin/$t^{commit}" >/dev/null 2>&1 || continue
    lr=$(git -C "$top" rev-list --left-right --count "refs/remotes/origin/$t...HEAD" 2>/dev/null) || continue
    read -r behind ahead <<<"$lr"
    ((ahead <= max)) || continue
    if [[ -z $best_n ]] || ((ahead < best_n)) || ((ahead == best_n && behind < best_b)); then
      best=$t best_n=$ahead best_b=$behind
    fi
  done <<<"$2"
  [[ -z $best ]] || echo "$best"
}

# _declare_require_commit <toplevel> <base> — die unless a commit that changes
# something is ahead of the base. A branch of empty commits has nothing for a
# PR to show, and making one here is exactly what declare must never do.
_declare_require_commit() {
  local top=$1 base=$2 ref mb
  ref=$(_near_ref "$top" "$base") ||
    die "the base $base is not known here — run: git fetch origin, or pass --base <trunk>"
  mb=$(git -C "$top" merge-base HEAD "$ref" 2>/dev/null) ||
    die "this branch shares no history with $base — pass the trunk it is cut from: --base <trunk>"
  if [[ $(git -C "$top" rev-list --count "$mb..HEAD") == 0 ]] || git -C "$top" diff --quiet "$mb" HEAD --; then
    die "declare after your first commit — the draft PR needs one"
  fi
}

# _declare_push_state <toplevel> <branch> <remote sha> — whether origin needs
# this branch: "push missing", "push behind" or "same". Never a force push:
# when origin holds commits this checkout lacks, it stops and says so.
_declare_push_state() {
  local top=$1 branch=$2 remote=$3 head
  head=$(git -C "$top" rev-parse HEAD)
  if [[ -z $remote ]]; then echo "push missing"; return 0; fi
  if [[ $remote == "$head" ]]; then echo same; return 0; fi
  if git -C "$top" cat-file -e "$remote^{commit}" 2>/dev/null; then
    if git -C "$top" merge-base --is-ancestor "$remote" HEAD 2>/dev/null; then
      echo "push behind"
      return 0
    fi
    # The PR shows origin's branch; my HEAD already being in it is enough.
    if git -C "$top" merge-base --is-ancestor HEAD "$remote" 2>/dev/null; then
      echo same
      return 0
    fi
  fi
  die "origin/$branch has commits this checkout does not — run: git pull --rebase, then declare again"
}

# _declare_git <seconds> <toplevel> <git args...> — git against origin with no
# way to ask anything. Under timeout(1) on Linux git runs outside the
# terminal's foreground group, so reading a passphrase, a host-key answer or an
# https password stops it until the deadline, which then reads as a network
# failure. With prompts off a missing credential fails at once, in git's words.
# The ssh command keeps whatever the user set, BatchMode added, in the order
# git itself picks one; GIT_SSH and a non-ssh client (plink) take no -o, and
# are left as they are.
_declare_git() {
  local secs=$1 top=$2 ssh
  shift 2
  ssh=${GIT_SSH_COMMAND:-}
  [[ -n $ssh ]] || ssh=$(git -C "$top" config --get core.sshCommand 2>/dev/null) || ssh=""
  [[ -n $ssh || -n ${GIT_SSH:-} ]] || ssh=ssh
  local first=${ssh%%[[:space:]]*}
  first=${first##*/}
  if [[ $first == ssh || $first == ssh.exe ]]; then
    GIT_SSH_COMMAND="$ssh -o BatchMode=yes" GIT_TERMINAL_PROMPT=0 run_with_timeout "$secs" git -C "$top" "$@"
  else
    GIT_TERMINAL_PROMPT=0 run_with_timeout "$secs" git -C "$top" "$@"
  fi
}

# _declare_pr_lookup <repo> <branch> — the open PR for this branch from GitHub,
# as {number,url,base,body}, or nothing. Only a PR whose head is in the org:
# a fork's branch of the same name is somebody else's work.
_declare_pr_lookup() {
  local repo=$1 branch=$2 out err st=0
  err=$(mktemp)
  out=$(run_with_timeout 30 gh pr list --repo "$ORG/$repo" --head "$branch" --state open \
    --json number,url,body,baseRefName,headRefName,headRepositoryOwner --limit 20 </dev/null 2>"$err") || st=$?
  if ((st != 0)); then
    local e
    e=$(head -c 2000 "$err")
    rm -f "$err"
    ((st == 124)) && die "gh pr list did not answer in 30 s — check the network, then rerun"
    gh_auth_die "$e"
    die "could not list the open PRs of $ORG/$repo: $(head -1 <<<"$e") — check: gh auth status"
  fi
  rm -f "$err"
  jq -c --arg b "$branch" --arg org "$ORG" '
    first(.[]? | select(.headRefName == $b
                        and ((.headRepositoryOwner.login // $org) | ascii_downcase) == ($org | ascii_downcase)))
    | {number, url, base: .baseRefName, body: (.body // "")}' <<<"$out" 2>/dev/null ||
    die "gh pr list answered something that is not a PR list — rerun, or check: gh --version"
}

# _declare_pr_body <repo> <number> — the PR's description as GitHub holds it
# this moment, byte for byte. Read again just before the edit: the one from the
# lookup is as old as the confirmation prompt and the push, and a teammate's
# or a bot's change in between would be written over.
_declare_pr_body() {
  local out err st=0 e
  err=$(mktemp)
  out=$(run_with_timeout 30 gh pr view "$2" --repo "$ORG/$1" --json body </dev/null 2>"$err") || st=$?
  if ((st != 0)); then
    e=$(head -c 2000 "$err")
    rm -f "$err"
    ((st == 124)) && die "gh pr view did not answer in 30 s — rerun: orgami declare"
    gh_auth_die "$e"
    die "could not read #$2's description: $(grep -m1 '[^[:space:]]' <<<"$e") — rerun: orgami declare"
  fi
  rm -f "$err"
  jq -je '.body // "" | strings' <<<"$out" 2>/dev/null ||
    die "gh pr view answered something that is not a PR — rerun, or check: gh --version"
}

# _declare_reading_pr <repo> <branch> — the open PR for this branch as the
# cached reading knows it, for --dry-run, which asks GitHub nothing. A fork's
# PR is somebody else's work, as in the live lookup; a reading that does not
# record it has no cross_repo and matches as before.
_declare_reading_pr() {
  [[ -f $NOW_DIR/now.json ]] || return 0
  jq -c --arg r "$1" --arg b "$2" '
    first(.work[]? | select(.type == "pr" and .repo == $r and .branch == $b and .cross_repo != true))
    | {number, url, base, body: null}' "$NOW_DIR/now.json" 2>/dev/null || true
}

cmd_declare() {
  local intent="" base="" yes=false dry=false fmt=text have_intent=false
  local -a zones=()
  while (($#)); do
    case $1 in
      -h | --help) printf 'usage: %s\n' "$DECLARE_USAGE"; return 0 ;;
      --yes | -y) yes=true; shift ;;
      --dry-run) dry=true; shift ;;
      --json) fmt=json; shift ;;
      --zone) need_arg "$1" $# "--zone wants a path, e.g. --zone api/sav"; zones+=("$2"); shift 2 ;;
      --base) need_arg "$1" $# "--base wants a branch, e.g. --base staging"; base=$2; shift 2 ;;
      --)
        shift
        (($# <= 1)) || die "declare takes one intent — quote it: orgami declare \"<intent>\""
        (($# == 0)) || { intent=$1; have_intent=true; }
        break ;;
      -*) die "unknown flag: $1 — usage: orgami declare --help" ;;
      *)
        [[ $have_intent == false ]] || die "declare takes one intent — quote it: orgami declare \"<intent>\""
        intent=$1 have_intent=true
        shift ;;
    esac
  done
  [[ -n ${intent//[[:space:]]/} && -n $(_declare_title "$intent") ]] ||
    die "say what you are doing — usage: $DECLARE_USAGE"
  [[ $intent != *"<!-- orgami:declare"* && $intent != *"<!-- /orgami:declare"* ]] ||
    die "the intent cannot hold orgami's own block markers"
  if [[ -n $base ]]; then
    git check-ref-format --branch "$base" >/dev/null 2>&1 || die "--base: '$base' is not a branch name"
  fi
  # A subshell, so the temp file's trap is this command's own and a die
  # anywhere inside still removes it.
  (_declare_main "$intent" "$base" "$yes" "$dry" "$fmt" "${zones[@]}")
}

_declare_main() {
  local intent=$1 base_flag=$2 yes=$3 dry=$4 fmt=$5
  shift 5
  local top slug owner rname repo branch prefix zones z trunks base="" pr="" pr_base remote="" state
  local title block work action number="" url="" plan push=false reason="" n out st e
  need git

  local outside="not a checkout of a repo in now.repos — cd into one, or add it: orgami now --setup --repos <repo>"
  top=$(git rev-parse --show-toplevel 2>/dev/null) || die "$outside"
  slug=$(now_origin_slug "$top") || die "$outside"
  owner=${slug%%/*}
  rname=${slug#*/}
  now_pick_company "$rname" "$owner" || true
  now_load
  now_require
  [[ $(tr '[:upper:]' '[:lower:]' <<<"$ORG") == "$(tr '[:upper:]' '[:lower:]' <<<"$owner")" ]] || die "$outside"
  repo=$(now_canonical_repo "$rname") || die "$outside"
  jq -e --arg r "$repo" 'any(.[]; . == $r)' <<<"$(now_repos)" >/dev/null || die "$outside"

  branch=$(git -C "$top" symbolic-ref -q --short HEAD 2>/dev/null) ||
    die "HEAD is detached — declare from your work branch: git switch -c <branch>"
  trunks=$(_declare_trunks "$top" | awk 'NF && !seen[$0]++')
  if grep -qxF -- "$branch" <<<"$trunks"; then
    die "$branch is a trunk — declare from your work branch: git switch -c <branch>"
  fi

  # Zones are paths in the repository, named from where I stand, as near reads them.
  prefix=$(git rev-parse --show-prefix 2>/dev/null) || prefix=""
  zones='[]'
  for z in "$@"; do
    [[ $z != *'`'* && $z != *$'\n'* ]] || die "--zone '$z': a path with a backtick or a newline cannot be quoted"
    if [[ $z == /* ]]; then
      n=$(_near_rel "$top" "" "$z")
    else
      n=$(_declare_rel "$prefix" "$z")
    fi
    [[ $n != '[]' ]] || die "--zone '$z' is not a path inside this checkout"
    zones=$(jq -c --argjson n "$n" '. + $n | unique' <<<"$zones")
  done

  # The base before any network: what I said, else the base of the PR the
  # reading knows for this branch, else the nearest trunk.
  if [[ $dry == true || -z $base_flag ]]; then
    pr=$(_declare_reading_pr "$repo" "$branch")
  fi
  pr_base=""
  [[ -z $pr ]] || pr_base=$(jq -r '.base // empty' <<<"$pr")
  base=${base_flag:-${pr_base:-$(_declare_nearest "$top" "$trunks")}}
  # An open PR keeps its base: the plan, the JSON and the commit check all
  # describe the base it has, whatever --base said.
  if [[ -n $base_flag && -n $pr_base && $pr_base != "$base_flag" ]]; then
    log "#$(jq -r .number <<<"$pr") targets $pr_base, not $base_flag — its base is left as it is"
    base=$pr_base
  fi
  [[ -n $base ]] || die "could not tell which trunk $branch is cut from — pass it: --base <trunk>"
  _declare_require_commit "$top" "$base"

  # Without a terminal nobody can answer the question, and an agent's Bash
  # tool would hang on it or feed it a yes. Checked before any network call,
  # so a refusal costs nothing and changes nothing.
  if [[ $dry == false && $yes == false ]] && [[ ! -t 0 || ! -t 2 ]]; then
    die "this pushes and opens a draft PR — rerun with --yes"
  fi

  if [[ $dry == false ]]; then
    work=$(mktemp -d)
    # shellcheck disable=SC2064 # the path is fixed now; expanding it later would find it unset
    trap "rm -rf '$work'" EXIT
  fi

  if [[ $dry == true ]]; then
    remote=$(git -C "$top" rev-parse --verify -q "refs/remotes/origin/$branch^{commit}" 2>/dev/null) || remote=""
  else
    need gh
    pr=$(_declare_pr_lookup "$repo" "$branch") || exit 1
    if [[ -n $pr ]]; then
      pr_base=$(jq -r '.base // empty' <<<"$pr")
      if [[ -n $pr_base && $pr_base != "$base" ]]; then
        [[ -z $base_flag ]] || log "#$(jq -r .number <<<"$pr") targets $pr_base, not $base_flag — its base is left as it is"
        base=$pr_base
        _declare_require_commit "$top" "$base"
      fi
    fi
    st=0
    remote=$(_declare_git 30 "$top" ls-remote --heads origin "refs/heads/$branch" </dev/null 2>"$work/err") || st=$?
    if ((st == 124)); then
      die "git ls-remote did not answer in 30 s — check the network, then rerun"
    elif ((st != 0)); then
      die "could not ask origin whether it has $branch: $(grep -m1 '[^[:space:]]' "$work/err") — declare asks for no password or passphrase; load the key (ssh-add) or a credential helper, then rerun"
    fi
    remote=${remote%%[[:space:]]*}
  fi
  state=$(_declare_push_state "$top" "$branch" "$remote") || exit 1
  case $state in
    "push missing") push=true reason="origin does not have $branch" ;;
    "push behind") push=true reason="origin/$branch is behind this checkout" ;;
  esac
  [[ $dry == false ]] || [[ -z $reason ]] || reason+=" (as of the last fetch)"

  title=$(_declare_title "$intent")
  block=$(_declare_block "$intent" "$zones")
  if [[ -n $pr ]]; then
    action=edit
    number=$(jq -r '.number' <<<"$pr")
    url=$(jq -r '.url // empty' <<<"$pr")
  else
    action=create
  fi

  # The plan: the result of a dry run, a preview on stderr otherwise.
  plan=$(
    echo "declare $repo · $branch → draft PR into $base"
    [[ $push == false ]] || echo "  git push -u origin $branch    # $reason"
    if [[ $action == create ]]; then
      printf '  gh pr create --draft --base %s --head %s --title "%s"\n' "$base" "$branch" "$title"
    else
      printf '  gh pr edit %s    # replace the orgami block in #%s'"'"'s description, the rest unchanged\n' "$number" "$number"
      [[ $dry == false ]] || echo "  (#$number is from the cached reading; GitHub is asked only without --dry-run)"
    fi
    echo "the block:"
    sed 's/^/  | /' <<<"$block"
  )

  if [[ $dry == true ]]; then
    if [[ $fmt == json ]]; then
      _declare_json "$repo" "$branch" "$base" "$action" "$push" "$number" "$url" "$title" "$zones" "$block" true
    else
      printf '%s\n' "$plan"
    fi
    return 0
  fi
  printf '%s\n' "$plan" >&2

  if [[ $yes == false ]]; then
    local q
    if [[ $action == create ]]; then q="Push $branch and open a draft PR into $base?"; else q="Update the orgami block of #$number?"; fi
    [[ $push == false || $action == create ]] || q="Push $branch and update the orgami block of #$number?"
    if command -v gum >/dev/null 2>&1; then
      gum confirm --default=no "$q" || die "stopped — nothing was pushed or changed"
    else
      local ans
      read -rp "$q [y/N] " ans
      [[ $(printf '%s' "$ans" | tr '[:upper:]' '[:lower:]') == y* ]] || die "stopped — nothing was pushed or changed"
    fi
  fi

  # The lookup's body is checked before the push, so a block that cannot be
  # spliced stops the run with nothing pushed; the edit splices a fresh read.
  local unclosed="#$number's description opens an orgami block it never closes — fix it on GitHub, then declare again"
  if [[ $action == create ]]; then
    printf '%s' "$block" >"$work/body"
  else
    jq -j '.body // ""' <<<"$pr" | _declare_splice "$block" >/dev/null 2>&1 || die "$unclosed"
  fi

  if [[ $push == true ]]; then
    log "pushing $branch"
    st=0
    _declare_git 120 "$top" push -u origin "$branch" >&2 2>"$work/err" </dev/null || st=$?
    if ((st != 0)); then
      ((st == 124)) && die "git push did not finish in 120 s — nothing was opened; check the network, then rerun"
      die "could not push $branch: $(grep -m1 '[^[:space:]]' "$work/err") — nothing was opened; declare asks for no password or passphrase, so load the key (ssh-add) or a credential helper first"
    fi
  fi

  if [[ $action == edit ]]; then
    if ! (_declare_pr_body "$repo" "$number") >"$work/live"; then
      [[ $push == false ]] || log "$branch is pushed; rerunning declare will not push it again"
      exit 1
    fi
    if ! _declare_splice "$block" <"$work/live" >"$work/body" 2>/dev/null; then
      [[ $push == false ]] || log "$branch is pushed; rerunning declare will not push it again"
      die "$unclosed"
    fi
  fi

  st=0
  if [[ $action == create ]]; then
    log "opening a draft PR into $base"
    out=$(run_with_timeout 60 gh pr create --repo "$ORG/$repo" --draft --base "$base" --head "$branch" \
      --title "$title" --body-file "$work/body" </dev/null 2>"$work/err") || st=$?
  else
    log "updating #$number"
    out=$(run_with_timeout 60 gh pr edit "$number" --repo "$ORG/$repo" --body-file "$work/body" </dev/null 2>"$work/err") || st=$?
  fi
  if ((st != 0)); then
    e=$(head -c 2000 "$work/err")
    [[ $push == false ]] || log "$branch is pushed; rerunning declare will not push it again"
    ((st == 124)) && die "gh pr $action did not answer in 60 s — rerun: orgami declare"
    gh_auth_die "$e"
    die "gh pr $action failed: $(grep -m1 '[^[:space:]]' <<<"$e") — rerun once it is fixed"
  fi
  if [[ $action == create ]]; then
    url=$(grep -E '^https://' <<<"$out" | tail -1) || url=""
    [[ $url =~ /pull/([0-9]+)$ ]] && number=${BASH_REMATCH[1]}
  fi

  if [[ $fmt == json ]]; then
    _declare_json "$repo" "$branch" "$base" "$action" "$push" "$number" "$url" "$title" "$zones" "$block" false
  elif [[ -n $url ]]; then
    printf '%s\n' "$url"
  else
    log "gh did not print the PR's URL — see it with: gh pr view $branch --repo $ORG/$repo"
  fi
}

# _declare_json <repo> <branch> <base> <action> <push> <number> <url> <title> <zones> <block> <dry>
_declare_json() {
  jq -n --arg repo "$1" --arg branch "$2" --arg base "$3" --arg action "$4" --argjson push "$5" \
    --arg number "$6" --arg url "$7" --arg title "$8" --argjson zones "$9" --arg block "${10}" --argjson dry "${11}" '
    {repo: $repo, branch: $branch, base: $base, action: $action, push: $push,
     number: (if $number == "" then null else ($number | tonumber) end),
     url: (if $url == "" then null else $url end),
     title: $title, zones: $zones, block: $block, dry_run: $dry}'
}
