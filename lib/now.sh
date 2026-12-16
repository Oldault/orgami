# shellcheck shell=bash
# orgami now — who works where, right now: the open pull requests, the branches
# pushed with no pull request, and each trunk's CI, from one cached reading.
#
# This file sets up (`--setup`, `--off`), refreshes (`--refresh`, and the
# internal `--collect` it runs under a deadline) and prints the reading. The
# sources live in lib/now_collect.sh, lib/now_ci.sh and lib/now_log.sh; what
# the reading means (kinds, zones, overlaps, the text) lives in lib/now.jq.
# near.sh and where.sh source this file for the helpers above cmd_now.
#
# State is in $DIR/cache/now (700, files 600), never in map/: it expires, is
# never published and is not committed evidence.

NOW_USAGE='orgami now [--repo R] [--zone Z] [--mine] [--json]
       orgami now --refresh [--background] [--timeout S] [--quiet]
       orgami now --setup [--from FILE] [--repos a,b] [--trunks staging,main,dev]
                          [--checkout repo=path]... [--me LOGIN] [--window-hours 48]
       orgami now --off'

# The keys a team file may hold. Machine keys (checkouts, me) are set by flags
# on each machine, never imported: one dev's paths are wrong on every other.
NOW_TEAM_KEYS='["repos","trunks","window_hours","max_age_minutes","max_branches","max_ahead","idle_days","zones","zone_from_branch","hot","kinds","trunk_checks","deploy_checks","aliases","people","labels","slack","room"]'

# --- helpers shared with near and where -------------------------------------------

# now_origin_slug [dir] — owner/repo from the origin remote, or status 1.
now_origin_slug() {
  local url owner repo
  url=$(git -C "${1:-$PWD}" remote get-url origin 2>/dev/null) || return 1
  url=${url%/}
  url=${url%.git}
  [[ $url =~ [:/]([^/:]+)/([^/:]+)$ ]] || return 1
  # Copied out first: valid_gh_name runs its own =~, which resets BASH_REMATCH.
  owner=${BASH_REMATCH[1]} repo=${BASH_REMATCH[2]}
  valid_gh_name "$owner" owner && valid_gh_name "$repo" repo || return 1
  printf '%s/%s\n' "$owner" "$repo"
}

# _now_map_names <company dir> — the repository names the map holds, as a JSON
# array: map/repos.json when there is one, else the repo nodes of graph.json.
_now_map_names() {
  local d=$1 out=""
  if [[ -f $d/map/repos.json ]]; then
    out=$(jq -c '[.[]? | .name? | strings] | unique' "$d/map/repos.json" 2>/dev/null) || out=""
  fi
  if [[ -z $out && -f $d/map/graph.json ]]; then
    out=$(jq -c '[.nodes[]? | select(.kind == "repo") | .name | strings] | unique' "$d/map/graph.json" 2>/dev/null) || out=""
  fi
  echo "${out:-[]}"
}

# now_pick_company <repo> <owner> — export ORGAMI_COMPANY for the company this
# checkout belongs to, unless one is already chosen. Among companies whose org
# is the remote's owner: the one watching the repo (now.repos or an alias),
# else the one whose map holds it, else the first. A dev who maps the same org
# for something else still lands on the company that runs `now` for this repo.
# Status 1 when no company has that org.
now_pick_company() {
  local repo=$1 owner=$2 c d first="" by_now="" by_map=""
  [[ -z ${ORGAMI_COMPANY:-} ]] || return 0
  while IFS= read -r c; do
    [[ -n $c ]] || continue
    d=$(company_dir "$c")
    json_test '(.org // "" | ascii_downcase) == ($o | ascii_downcase)' --arg o "$owner" \
      "$d/config.json" || continue
    [[ -n $first ]] || first=$c
    if [[ -z $by_now ]] && json_test '($r | ascii_downcase) as $r
        | any(((.now.repos // [])[]?, ((.now.aliases // {}) | keys[]?)) | strings; ascii_downcase == $r)' \
      --arg r "$repo" "$d/config.json"; then
      by_now=$c
    fi
    if [[ -z $by_map ]] && json_test '($r | ascii_downcase) as $r | any(.[]; ascii_downcase == $r)' \
      --arg r "$repo" <<<"$(_now_map_names "$d")"; then
      by_map=$c
    fi
  done < <(companies)
  c=${by_now:-${by_map:-$first}}
  [[ -n $c ]] || return 1
  export ORGAMI_COMPANY=$c
}

# now_load — COMPANY, DIR, ORG as load_company sets them, plus NOW_CFG (the
# now config with every default filled in, as JSON) and NOW_DIR, created 700.
now_load() {
  load_company
  NOW_CFG=$(jq -c -L "$ROOT/lib" 'include "now"; now_cfg(.now)' "$DIR/config.json" 2>/dev/null) ||
    die "cannot read the now config in $DIR/config.json — fix the JSON, or run: orgami now --setup"
  NOW_DIR=$DIR/cache/now
  (umask 077 && mkdir -p "$NOW_DIR")
  chmod 700 "$NOW_DIR"
}

now_enabled() {
  json_test '.now != null and .now.off != true' "$DIR/config.json"
}

now_require() {
  now_enabled && return 0
  if json_test '.now.off == true' "$DIR/config.json"; then
    die "orgami now is off for $COMPANY — run: orgami now --setup to turn it back on"
  fi
  die "orgami now is not set up for $COMPANY — run: orgami now --setup --repos <repo>"
}

# now_repos — the watched repositories as a JSON array. Empty means the one
# repo of a single-repo map; it never means every mapped repo, which in a large
# org would be a search nobody asked for.
now_repos() {
  local r names
  r=$(jq -c '[.repos[]? | strings]' <<<"$NOW_CFG")
  [[ $r == '[]' ]] || { echo "$r"; return 0; }
  names=$(_now_map_names "$DIR")
  if [[ $(jq length <<<"$names") == 1 ]]; then
    echo "$names"
    return 0
  fi
  die "now.repos is empty — run: orgami now --setup --repos <repo,…>"
}

# now_canonical_repo <name> — the stored name of a watched repo, through
# now.aliases (a clone that still names the repo's old name), or a mapped one.
# Status 1 when it is neither.
now_canonical_repo() {
  local out
  out=$(jq -r --arg n "$1" --argjson map "$(_now_map_names "$DIR")" '
    ($n | ascii_downcase) as $l
    | first(((.repos // [])[]? | strings | select(ascii_downcase == $l)),
            ((.aliases // {}) | to_entries[]? | select((.key | ascii_downcase) == $l) | .value | strings),
            ($map[] | select(ascii_downcase == $l))) // empty' <<<"$NOW_CFG" 2>/dev/null) || out=""
  [[ -n $out ]] || return 1
  printf '%s\n' "$out"
}

# now_checkout <repo> — the local checkout of a repo: now.checkouts (`~`
# expanded), else the one near recorded in cache/now/checkouts.json. Status 1
# when neither names one.
now_checkout() {
  local repo=$1 p=""
  p=$(jq -r --arg r "$repo" '(.checkouts // {})[$r]? // empty | strings' <<<"$NOW_CFG" 2>/dev/null) || p=""
  if [[ -z $p && -f $NOW_DIR/checkouts.json ]]; then
    p=$(jq -r --arg r "$repo" '.[$r]? // empty | strings' "$NOW_DIR/checkouts.json" 2>/dev/null) || p=""
  fi
  [[ -n $p ]] || return 1
  _now_expand_home "$p"
}

_now_expand_home() {
  local p=$1
  case $p in
    \~) p=$HOME ;;
    \~/*) p=$HOME/${p#\~/} ;;
  esac
  printf '%s\n' "$p"
}

# now_reading_age — seconds since the reading was taken; nothing when there is
# no reading.
now_reading_age() {
  local g a
  [[ -f $NOW_DIR/now.json ]] || return 0
  g=$(jq -r '.generated_epoch | numbers | floor' "$NOW_DIR/now.json" 2>/dev/null) || return 0
  [[ $g =~ ^[0-9]+$ ]] || return 0
  a=$(($(now_epoch) - g))
  ((a >= 0)) || a=0
  echo "$a"
}

# The lock is a directory, because mkdir either creates it or fails, on every
# file system. It records the pid, the start and the time its deadline runs
# out; a dead pid, or a live one past that time, is a refresh that was killed
# or hung, and its lock is taken over rather than blocking every later refresh.
# The time is the refresh's own --timeout plus a margin, not a fixed 120 s: a
# first commit-log build under --timeout 300 is still working at 130 s, and a
# second refresh beside it would write the same logs at once. A lock with no
# such time (written before it was recorded) keeps the 120 s rule.
_now_lock_live() {
  local l=$NOW_DIR/.lock pid started until
  [[ -d $l ]] || return 1
  pid=$(cat "$l/pid" 2>/dev/null || true)
  started=$(cat "$l/started" 2>/dev/null || true)
  if [[ ! $pid =~ ^[0-9]+$ || ! $started =~ ^[0-9]+$ ]]; then
    # Between the mkdir and the write: young means a refresh just started.
    (($(date +%s) - $(file_mtime "$l") < 120))
    return
  fi
  kill -0 "$pid" 2>/dev/null || return 1
  until=$(cat "$l/until" 2>/dev/null || true)
  if [[ $until =~ ^[0-9]+$ ]]; then
    (($(now_epoch) < until))
    return
  fi
  (($(now_epoch) - started < 120))
}

# _now_lock_take <timeout> — the lock, held for at most <timeout> s plus 30.
_now_lock_take() {
  local l=$NOW_DIR/.lock secs=${1:-60} t
  if ! mkdir "$l" 2>/dev/null; then
    _now_lock_live && return 1
    log "taking over the lock of a refresh that did not finish"
    rm -rf "$l"
    mkdir "$l" 2>/dev/null || return 1
  fi
  t=$(now_epoch)
  # until goes first: a reader that finds pid and started finds it too.
  echo $((t + secs + 30)) >"$l/until"
  echo $$ >"$l/pid"
  echo "$t" >"$l/started"
  NOW_LOCKED=1
}

_now_lock_release() {
  [[ ${NOW_LOCKED-} == 1 ]] || return 0
  NOW_LOCKED=""
  [[ $(cat "$NOW_DIR/.lock/pid" 2>/dev/null) == "$$" ]] && rm -rf "$NOW_DIR/.lock"
  return 0
}

# The time a refresh last started, inside the file rather than as its mtime, so
# a fixed test clock and the backoff agree.
_now_stamp() {
  local tmp
  tmp=$(mktemp "$NOW_DIR/.stamp.XXXXXX")
  now_epoch >"$tmp"
  mv "$tmp" "$NOW_DIR/last-refresh"
}

# now_refresh_background — start a refresh outside this process and return at
# once. Nothing when one holds the lock or one started under 60 s ago: a hook
# fires on every edit, and each would otherwise start its own.
#
# The detached command is the dispatcher itself, not run_with_timeout: setsid
# and nohup exec a program and cannot run a shell function. The refresh bounds
# its own collection (--timeout, 60 s), which is the part that waits on the
# network.
now_refresh_background() {
  local last now log=$NOW_DIR/refresh.log tmp
  _now_lock_live && return 0
  now=$(now_epoch)
  last=$(cat "$NOW_DIR/last-refresh" 2>/dev/null || true)
  if [[ $last =~ ^[0-9]+$ ]] && ((now >= last && now - last < 60)); then
    return 0
  fi
  _now_stamp
  # Only the latest runs are worth reading; the file is never allowed to grow
  # without bound on a machine where hooks refresh all day.
  if [[ -f $log ]] && (($(wc -c <"$log") > 200000)); then
    tmp=$(mktemp "$NOW_DIR/.log.XXXXXX")
    tail -n 400 "$log" >"$tmp" && mv "$tmp" "$log"
  fi
  (umask 077 && : >>"$log")
  detach "$log" env ORGAMI_COMPANY="$COMPANY" "$ORGAMI_BIN" now --refresh --quiet
}

# _now_people — the configured people, plus those the Slack reader learned
# (cache/now/people.json) that the config does not already name.
_now_people() {
  local learned=/dev/null
  [[ -f $NOW_DIR/people.json ]] && learned=$NOW_DIR/people.json
  jq -c --argjson cfg "$NOW_CFG" --slurpfile l "$learned" '
    ([($cfg.people // [])[]? | select(type == "object")]) as $conf
    | $conf + [($l[0] // [])[]? | select(type == "object" and (.login | type) == "string")
               | select(.login as $x | any($conf[]; (.login // "" | ascii_downcase) == ($x | ascii_downcase)) | not)]' \
    -n 2>/dev/null || echo '[]'
}

# now_render <text|json> [filters] — the view of the cached reading. Filters
# are now_view's: {repo, zone, mine, here, branch}. The JSON carries the text
# rendering in `text`, so a client that shows one string needs no second call.
now_render() {
  local mode=$1 filters=${2:-'{}'} ws=/dev/null people
  [[ -f $NOW_DIR/now.json ]] || die "no reading yet — run: orgami now --refresh"
  # Workspace dirs make better path zones; the map is optional, and a broken
  # one is ignored rather than breaking the view.
  if [[ -f $DIR/map/repos.json ]] && json_test 'type == "array"' "$DIR/map/repos.json"; then
    ws=$DIR/map/repos.json
  fi
  people=$(_now_people)
  jq -r -L "$ROOT/lib" --arg mode "$mode" --argjson cfg "$NOW_CFG" --argjson people "$people" \
    --slurpfile ws "$ws" --argjson now "$(now_epoch)" --argjson filters "$filters" '
    include "now";
    now_view($cfg; $people; $ws[0]; $now; $cfg.me; $filters)
    | if $mode == "json" then . + {text: now_render_text} else now_render_text end' \
    "$NOW_DIR/now.json" ||
    die "could not read $NOW_DIR/now.json — run: orgami now --refresh"
}

# --- setup ------------------------------------------------------------------------

# _now_team_file <file> — the team keys of a team file, as JSON, or a death
# naming the first thing wrong with it. Every regex is compiled here, once, so
# a typo is refused at import rather than failing every later view.
_now_team_file() {
  local f=$1 team problems r
  [[ -f $f ]] || die "no team file at $f"
  team=$(jq -c . "$f" 2>/dev/null) || die "$f is not JSON — fix it, or ask whoever wrote it"
  problems=$(jq -r --argjson keys "$NOW_TEAM_KEYS" '
    def strs: type == "array" and all(.[]; type == "string");
    def count: type == "number" and . >= 1 and . == floor;
    def rx: . as $r | try ("" | test($r) | true) catch false;
    if type != "object" then "the file is not a JSON object"
    else
      # A pasted Slack token, under whatever key, is refused first: the file is
      # shared with the team, and its value would otherwise be named in a
      # later message about the key it sits under.
      ([.. | strings | select(test("^xox[a-z]-"))]
       | if length > 0 then "a token never goes in the team file — name it with slack.token_file or slack.token_env" else empty end),
      (keys[] | . as $k
       | select(any($keys[]; . == $k) | not)
       | if $k == "checkouts" or $k == "me" then "\($k) is set per machine, not in the team file — use --\(if $k == "me" then "me" else "checkout" end)"
         else "unknown key \($k | tojson) — allowed: \($keys | join(", "))" end),
      (if has("repos") and (.repos | strs | not) then "repos must be a list of repository names" else empty end),
      (if has("trunks") and (.trunks | if strs and length > 0 then all(.[]; test("^[A-Za-z0-9._/-]+$") and (startswith("-") | not)) else false end | not)
       then "trunks must be a list of at least one branch name" else empty end),
      ((["window_hours", "max_age_minutes", "max_branches", "max_ahead", "idle_days"][]) as $k
       | select(has($k) and (.[$k] | count | not)) | "\($k) must be a whole number of at least 1"),
      (if has("zones") and (.zones | type == "array" and all(.[]; type == "object" and (.name | type) == "string" and (.paths | strs)) | not)
       then "zones must be a list of {\"name\": …, \"paths\": [...]}" else empty end),
      (if has("zone_from_branch") and (.zone_from_branch | type == "string" and rx | not)
       then "zone_from_branch is not a regular expression jq can compile" else empty end),
      (if has("hot") and (.hot | strs | not) then "hot must be a list of glob patterns" else empty end),
      (if has("kinds") then
         (if .kinds | type != "object" then "kinds must be an object with promotion and port lists"
          else (.kinds | keys[] | select(. != "promotion" and . != "port") | "unknown key kinds.\(.) — allowed: promotion, port"),
               (.kinds | to_entries[] | select(.value | strs | not) | "kinds.\(.key) must be a list of regular expressions"),
               (.kinds | to_entries[] | select(.value | strs) | .key as $k | .value[] | select(rx | not)
                | "kinds.\($k): \(tojson) is not a regular expression jq can compile")
          end)
       else empty end),
      ((["trunk_checks", "deploy_checks"][]) as $k | select(has($k) and (.[$k] | strs | not)) | "\($k) must be a list of check names"),
      (if has("aliases") and (.aliases | type == "object" and all(.[]; type == "string") | not)
       then "aliases must map old repository names to current ones" else empty end),
      (if has("people") and (.people | type == "array" and all(.[]; type == "object" and (.login | type) == "string"
                                                                and ((.name // "") | type) == "string") | not)
       then "people must be a list of {\"name\": …, \"login\": …}" else empty end),
      (if has("labels") and (.labels | type == "object" and all(.[]; type == "string" or (type == "array" and all(.[]; type == "string"))) | not)
       then "labels must map words to a string or a list of strings" else empty end),
      (if has("slack") then
         (if .slack | type != "object" then "slack must be an object"
          else (.slack | keys[] | select(. as $k | any("channel", "token_file", "token_env", "days", "done_reaction", "labels"; . == $k) | not)
                | if test("token") then "slack.\(.): a token never goes in the team file — name it with token_file or token_env"
                  else "unknown key slack.\(.) — allowed: channel, token_file, token_env, days, done_reaction, labels" end),
               # The importing machine sends whatever these name to slack.com as
               # a bearer token, so they must name a Slack token and nothing
               # else: a team file naming GITHUB_TOKEN would ship that secret.
               (.slack | select(has("token_env")) | .token_env
                | select(type != "string" or (test("^[A-Za-z_][A-Za-z0-9_]*$") and test("slack"; "i") | not))
                | "slack.token_env must name a variable with SLACK in its name, e.g. ACME_SLACK_TOKEN"),
               (.slack | select(has("token_file")) | .token_file
                | select(type != "string" or (split("/") | last | test("slack"; "i") | not))
                | "slack.token_file must name a file with slack in its name, e.g. ~/.config/acme/slack-token")
          end)
       else empty end),
      # The address of the room, and nothing else: each machine sends its token
      # to whatever this names, so it must be https (http only to this machine),
      # and the token itself stays in ~/.orgami/<company>/room-token.
      (if has("room") then
         (if .room | type != "object" then "room must be an object: {\"url\": \"https://…\"}"
          else (.room | keys[] | select(. != "url")
                | if test("token|secret"; "i") then "room.\(.): a token never goes in the team file — each machine runs: orgami room connect"
                  else "unknown key room.\(.) — allowed: url" end),
               (.room.url | select(type != "string"
                                   or ((test("^https://[A-Za-z0-9.-]+(:[0-9]+)?(/[^\\s]*)?$")
                                        or test("^http://(localhost|127\\.0\\.0\\.1|\\[::1\\])(:[0-9]+)?(/[^\\s]*)?$")) | not))
                | "room.url must be an https URL (http only for localhost), e.g. https://orgami-room-acme.example.workers.dev")
          end)
       else empty end)
    end' <<<"$team") || die "could not check $f — is jq 1.6 or newer installed?"
  [[ -z $problems ]] || die "$f: ${problems%%$'\n'*}"
  while IFS= read -r r; do
    [[ -z $r ]] || valid_gh_name "$r" repo || die "$f: '$r' is not a GitHub repository name"
  done < <(jq -r '(.repos // [])[], ((.aliases // {}) | to_entries[] | .key, .value)' <<<"$team")
  printf '%s\n' "$team"
}

# _now_resolve_repo <name> — the name GitHub stores for $ORG/<name>. A renamed
# repository answers under its new name, which is what lets an old name become
# an alias instead of a search that finds nothing.
_now_resolve_repo() {
  local name=$1 out err st=0
  err=$(mktemp)
  out=$(run_with_timeout 15 gh api "repos/$ORG/$name" --jq .name </dev/null 2>"$err") || st=$?
  if ((st != 0)); then
    local why
    why=$(grep -v '^[[:space:]]*$' "$err" | head -1 || true)
    rm -f "$err"
    ((st != 124)) || die "GitHub did not answer within 15 s for $ORG/$name — try again"
    gh_auth_die "$why"
    die "cannot read $ORG/$name on GitHub (${why#gh: }) — check the name: gh repo view $ORG/$name"
  fi
  rm -f "$err"
  valid_gh_name "$out" repo || die "GitHub answered '$out' for $ORG/$name, which is not a repository name"
  printf '%s\n' "$out"
}

# _now_csv <text> — a comma list as a JSON array, trimmed, empties dropped.
_now_csv() {
  jq -Rc 'split(",") | map(gsub("^\\s+|\\s+$"; "")) | map(select(. != ""))' <<<"$1"
}

_now_setup() {
  local from=$1 repos_flag=$2 trunks_flag=$3 me_flag=$4 hours_flag=$5
  shift 5
  local cur new team r canon list resolved t kv path co_repo me tmp
  now_load

  cur=$(jq -c '.now // {} | if type == "object" then . else {} end' "$DIR/config.json")
  if [[ -n $from ]]; then
    team=$(_now_team_file "$from") || exit 1
    # Re-importing replaces every team key and keeps what this machine set,
    # publish among it: whether the Now tab is published is this machine's call.
    new=$(jq -c --argjson t "$team" '$t + ({checkouts, me, publish} | with_entries(select(.value != null)))' <<<"$cur")
  else
    new=$cur
  fi
  new=$(jq -c 'del(.off)' <<<"$new")

  if [[ -n $repos_flag ]]; then
    list=$(_now_csv "$repos_flag")
    [[ $list != '[]' ]] || die "--repos wants repository names, e.g. --repos shop,shop-api"
    new=$(jq -c --argjson l "$list" '.repos = $l' <<<"$new")
  fi
  while IFS= read -r r; do
    valid_gh_name "$r" repo || die "'$r' is not a GitHub repository name — letters, digits, '.', '_' and '-'"
  done < <(jq -r '(.repos // [])[]' <<<"$new")

  if [[ -n $trunks_flag ]]; then
    list=$(_now_csv "$trunks_flag")
    [[ $list != '[]' ]] || die "--trunks wants branch names, e.g. --trunks staging,main"
    while IFS= read -r t; do
      [[ $t =~ ^[A-Za-z0-9._/-]+$ && $t != -* ]] || die "--trunks: '$t' is not a branch name"
    done < <(jq -r '.[]' <<<"$list")
    new=$(jq -c --argjson l "$list" '.trunks = $l' <<<"$new")
  fi

  if [[ -n $hours_flag ]]; then
    [[ $hours_flag =~ ^[1-9][0-9]*$ ]] || die "--window-hours wants a whole number of hours, e.g. --window-hours 48"
    new=$(jq -c --argjson h "$hours_flag" '.window_hours = $h' <<<"$new")
  fi

  # Each name is resolved once, on the machine that adds it; a name already
  # stored was resolved by the setup that stored it.
  resolved='[]'
  while IFS= read -r r; do
    [[ -n $r ]] || continue
    if jq -e --arg r "$r" 'any((.repos // [])[]?; . == $r)' <<<"$cur" >/dev/null; then
      canon=$r
    else
      need gh
      canon=$(_now_resolve_repo "$r") || exit 1
    fi
    resolved=$(jq -c --arg c "$canon" '. + [$c]' <<<"$resolved")
    if [[ $canon != "$r" ]]; then
      log "$ORG/$r is $ORG/$canon on GitHub — stored as $canon, with $r as an alias"
      new=$(jq -c --arg r "$r" --arg c "$canon" '.aliases = ((.aliases // {}) + {($r): $c})' <<<"$new")
    fi
  done < <(jq -r '(.repos // [])[]' <<<"$new")
  if [[ $resolved == '[]' ]]; then
    [[ $(jq length <<<"$(_now_map_names "$DIR")") == 1 ]] ||
      die "now.repos is empty — run: orgami now --setup --repos <repo,…>"
    new=$(jq -c 'del(.repos)' <<<"$new")
  else
    new=$(jq -c --argjson l "$resolved" '.repos = ($l | unique)' <<<"$new")
  fi

  for kv in "$@"; do
    [[ $kv == ?*=?* ]] || die "--checkout wants repo=path, e.g. --checkout shop=~/code/shop"
    co_repo=${kv%%=*}
    path=${kv#*=}
    # The same names now_canonical_repo accepts: with no now.repos, the one
    # repo of the map is the watched one, and its checkout is what builds the
    # commit log and the hot set.
    canon=$(jq -r --arg r "$co_repo" --argjson map "$(_now_map_names "$DIR")" '($r | ascii_downcase) as $l
      | first(((.repos // [])[] | select(ascii_downcase == $l)),
              ((.aliases // {}) | to_entries[] | select((.key | ascii_downcase) == $l) | .value),
              (if (.repos // []) == [] and ($map | length) == 1 then $map[] | select(ascii_downcase == $l) else empty end)) // empty' <<<"$new")
    [[ -n $canon ]] || die "--checkout names '$co_repo', which is not a watched repository — add it with --repos $co_repo"
    t=$(_now_expand_home "$path")
    [[ -d $t ]] || die "--checkout $co_repo: no directory at $t"
    # A path under the home stays written with ~, so the config reads the same
    # whoever's machine printed it; anything else is stored absolute.
    if [[ $path != \~ && $path != \~/* ]]; then
      path=$(cd "$t" && pwd)
    fi
    new=$(jq -c --arg r "$canon" --arg p "$path" '.checkouts = ((.checkouts // {}) + {($r): $p})' <<<"$new")
  done

  if [[ -n $me_flag ]]; then
    valid_gh_name "$me_flag" owner || die "--me wants a GitHub login, got '$me_flag'"
    new=$(jq -c --arg m "$me_flag" '.me = $m' <<<"$new")
  elif [[ -z $(jq -r '.me // empty' <<<"$new") ]]; then
    me=""
    if command -v gh >/dev/null 2>&1; then
      me=$(run_with_timeout 15 gh api user --jq .login </dev/null 2>/dev/null) || me=""
    fi
    if [[ -n $me ]] && valid_gh_name "$me" owner; then
      new=$(jq -c --arg m "$me" '.me = $m' <<<"$new")
    else
      log "could not read your GitHub login, so your own work is not told apart — set it: orgami now --setup --me <login>"
    fi
  fi

  tmp=$(mktemp "$DIR/config.json.XXXXXX")
  jq --argjson n "$new" '.now = $n' "$DIR/config.json" >"$tmp" || { rm -f "$tmp"; die "could not write $DIR/config.json"; }
  mv "$tmp" "$DIR/config.json"
  NOW_CFG=$(jq -c -L "$ROOT/lib" 'include "now"; now_cfg(.now)' "$DIR/config.json")

  jq -r --arg company "$COMPANY" --arg org "$ORG" --argjson map "$(_now_map_names "$DIR")" '
    def row($k; $v): "  " + ($k + "          ")[0:10] + $v;
    "orgami now is on for \($company) (\($org))",
    row("repos"; (if (.repos | length) > 0 then .repos | join(", ") else "\($map[0]) (the one repo in the map)" end)),
    row("trunks"; .trunks | join(", ")),
    row("window"; "\(.window_hours) h"),
    row("me"; .me // "not set (--me <login>)"),
    (.checkouts | to_entries[] | row("checkout"; "\(.key) → \(.value)")),
    (.aliases | to_entries[] | row("alias"; "\(.key) → \(.value)")),
    (if .slack.channel != null then row("slack"; .slack.channel) else empty end),
    (if .slack.token_env != null then row("token"; "$\(.slack.token_env), sent to slack.com") else empty end),
    (if .slack.token_file != null then row("token"; "\(.slack.token_file), sent to slack.com") else empty end),
    (if .room.url != null then row("room"; .room.url) else empty end),
    "",
    "next: orgami now --refresh",
    "for Codex: codex mcp add orgami -- orgami mcp"' <<<"$NOW_CFG"

  # Phase 2: the Slack reader checks its token and channel when it is installed
  # and the team file names a channel. A failed check is said, not fatal: the
  # GitHub reading works without it.
  if [[ -f $ROOT/lib/slack.sh && -n $(jq -r '.slack.channel // empty | strings' <<<"$NOW_CFG") ]]; then
    # shellcheck source=/dev/null
    source "$ROOT/lib/slack.sh"
    if declare -F now_slack_check >/dev/null; then
      now_slack_check || log "the Slack check failed — the GitHub reading works without it"
    fi
  fi
}

_now_off() {
  local tmp
  now_load
  if ! json_test '.now | type == "object"' "$DIR/config.json"; then
    echo "orgami now was not set up for $COMPANY — nothing to turn off"
    return 0
  fi
  tmp=$(mktemp "$DIR/config.json.XXXXXX")
  jq '.now.off = true' "$DIR/config.json" >"$tmp"
  mv "$tmp" "$DIR/config.json"
  echo "orgami now is off for $COMPANY — orgami now --setup turns it back on"
}

# --- refresh ------------------------------------------------------------------------

_now_source_collectors() {
  # shellcheck source=/dev/null
  declare -F now_collect_prs >/dev/null || source "$ROOT/lib/now_collect.sh"
  # shellcheck source=/dev/null
  declare -F now_collect_ci >/dev/null || source "$ROOT/lib/now_ci.sh"
  # shellcheck source=/dev/null
  declare -F now_log_update >/dev/null || source "$ROOT/lib/now_log.sh"
}

# _now_lock_wait <timeout> — another refresh holds the lock: wait for it to
# let go, up to <timeout> s, and use its reading. Asking for a refresh while
# one runs wants that refresh's answer, not an error, and a second collection
# beside it would read Slack and GitHub twice for nothing. SECONDS, not
# now_epoch: a fixed test clock must not freeze the wait.
_now_lock_wait() {
  local secs=$1 end
  end=$((SECONDS + secs))
  log "a refresh is already running for $COMPANY — waiting up to $secs s for its reading"
  while _now_lock_live; do
    ((SECONDS < end)) ||
      die "a refresh is still running for $COMPANY after $secs s — the previous reading stays; orgami now prints the new one when it lands"
    sleep 1
  done
}

_now_refresh() {
  local background=$1 timeout=$2 quiet=$3 mode=$4 filters=$5 rc=0 mark
  now_require
  now_repos >/dev/null
  if [[ $background == true ]]; then
    now_refresh_background
    return 0
  fi
  if ! _now_lock_take "$timeout"; then
    # The lock going away says the other refresh ended, not that it worked.
    # A reading written after this mark is the proof it did.
    mark=$(mktemp "$NOW_DIR/.wait.XXXXXX") || die "could not make a temp file in $NOW_DIR — check the disk, then run: orgami now --refresh"
    (_now_lock_wait "$timeout") || { rm -f "$mark"; exit 1; }
    if [[ ! $NOW_DIR/now.json -nt $mark ]]; then
      rm -f "$mark"
      die "the refresh that was running ended without writing a reading — the previous reading stays; run: orgami now --refresh"
    fi
    rm -f "$mark"
    [[ $quiet == true ]] || now_render "$mode" "$filters"
    return 0
  fi
  trap '_now_lock_release' EXIT
  trap '_now_refresh_abort' INT TERM
  _now_stamp
  mark=$(mktemp "$NOW_DIR/.mark.XXXXXX")
  rm -f "$mark"
  _NOW_MARK=$mark
  export ORGAMI_COMPANY=$COMPANY NOW_WRITTEN_MARK=$mark
  _now_deadline "$timeout" "$ORGAMI_BIN" now --collect --timeout "$timeout" >/dev/null || rc=$?
  unset NOW_WRITTEN_MARK
  _NOW_MARK=""
  _now_lock_release
  trap - EXIT INT TERM
  if ((rc == 124)); then
    if [[ -e $mark ]]; then
      rm -f "$mark"
      log "refresh timed out after $timeout s while extending the commit logs — the new reading is written, the co-change log is not"
    else
      die "refresh timed out after $timeout s — the previous reading stays"
    fi
  elif ((rc != 0)); then
    rm -f "$mark"
    die "refresh failed — the previous reading stays"
  fi
  rm -f "$mark"
  [[ $quiet == true ]] || now_render "$mode" "$filters"
}

# _now_tree <pid> — the pid and every process under it, parents first.
_now_tree() {
  ps -A -o pid= -o ppid= 2>/dev/null | awk -v root="$1" '
    { kids[$2] = kids[$2] " " $1 }
    END {
      q[1] = root; n = 1
      for (h = 1; h <= n; h++) {
        print q[h]
        m = split(kids[q[h]], a, " ")
        for (i = 1; i <= m; i++) q[++n] = a[i]
      }
    }'
}

# _now_deadline <secs> <command...> — run_with_timeout for the whole
# collection. Not run_with_timeout itself: every gh and git call inside runs
# under its own timeout(1), which puts it in a process group of its own, so
# killing the collection's group would leave those calls running for up to
# their own 30 or 60 s. Here the deadline walks the tree while it is still
# whole and ends every process in it. Status 124 when the deadline fired.
#
# The watchdog's pid and flag are globals so that _now_refresh_abort can end
# them too: left running, the watchdog would wake at the deadline, leave its
# flag behind and kill whatever process had since been given the old pid.
_now_deadline() {
  local secs=$1 pid st=0
  shift
  _NOW_FLAG=$(mktemp "$NOW_DIR/.deadline.XXXXXX")
  "$@" &
  pid=$!
  _NOW_CHILD=$pid
  (
    # The trap goes in before the sleep starts: a TERM arriving first would
    # otherwise kill this subshell and orphan the sleep.
    trap 'kill $(jobs -p) 2>/dev/null; exit 0' TERM
    sleep "$secs" &
    wait $! || exit 0
    echo fired >"$_NOW_FLAG"
    _now_tree "$pid" | xargs kill 2>/dev/null
  ) >/dev/null 2>&1 &
  _NOW_WD=$!
  wait "$pid" || st=$?
  kill "$_NOW_WD" 2>/dev/null || true
  wait "$_NOW_WD" 2>/dev/null || true
  [[ ! -s $_NOW_FLAG ]] || st=124
  rm -f "$_NOW_FLAG"
  _NOW_CHILD="" _NOW_WD="" _NOW_FLAG=""
  return "$st"
}

# _now_refresh_abort — Ctrl-C or a kill during a foreground refresh. The
# collection runs as a background job, which a non-interactive shell starts
# with SIGINT ignored, so it is ended here, with everything under it, and so
# are the deadline's watchdog and the files only this run would remove.
_now_refresh_abort() {
  [[ -z ${_NOW_CHILD-} ]] || _now_tree "$_NOW_CHILD" | xargs kill 2>/dev/null || true
  if [[ -n ${_NOW_WD-} ]]; then
    kill "$_NOW_WD" 2>/dev/null || true
    wait "$_NOW_WD" 2>/dev/null || true
  fi
  [[ -z ${_NOW_FLAG-} ]] || rm -f "$_NOW_FLAG"
  [[ -z ${_NOW_MARK-} ]] || rm -f "$_NOW_MARK"
  _now_lock_release
  exit 130
}

# _now_src_start <name> <command...> — one source in its own subshell, so a
# `die` inside (pull_page dies on a failed page) ends that source only.
_now_src_start() {
  local name=$1
  shift
  ("$@") >/dev/null 2>"$_NOW_WORK/$name.err" &
  _NOW_SRC_NAMES+=("$name")
  _NOW_SRC_PIDS+=($!)
}

# _now_src_reason <name> <status> — the line a failed source left, without the
# prefix the source puts on it, since the errors entry names the source.
_now_src_reason() {
  local name=$1 st=$2 why
  why=$(grep -v '^[[:space:]]*$' "$_NOW_WORK/$name.err" 2>/dev/null | tail -1 || true)
  why=${why#orgami: }
  case $name in
    prs) why=${why#prs: } ;;
    branches-*) why=${why#branches "${name#branches-}": } why=${why#branches: } ;;
  esac
  printf '%s' "${why:-stopped with status $st and no message}"
}

_now_src_label() {
  case $1 in
    branches-*) echo "branches ${1#branches-}" ;;
    ci-*) echo "ci ${1#ci-}" ;;
    *) echo "$1" ;;
  esac
}

# _now_repo_trunks <repo> — the trunks whose log and hot set are kept: the
# configured ones, plus whatever CI read (the default branch when no
# configured trunk exists).
_now_repo_trunks() {
  local repo=$1 f=$_NOW_WORK/ci-$1.json
  if json_test '.ok == true' "$f"; then
    jq -r '[.trunks[]?.branch | strings] | unique | .[]' "$f"
  else
    jq -r '.trunks[]? | strings' <<<"$NOW_CFG"
  fi
}

# _now_join <repos> — the collected files in $_NOW_WORK to one reading, checked
# and moved over now.json. Status 1, the previous reading untouched, when the
# join or its check fails.
_now_join() {
  local repos=$1 r t f tmp prs=/dev/null slack=/dev/null hours
  local -a br=() ci=()
  [[ -s $_NOW_WORK/prs.json ]] && prs=$_NOW_WORK/prs.json
  while IFS= read -r r; do
    [[ -s $_NOW_WORK/branches-$r.json ]] && br+=("$_NOW_WORK/branches-$r.json")
    [[ -s $_NOW_WORK/ci-$r.json ]] && ci+=("$_NOW_WORK/ci-$r.json")
  done < <(jq -r '.[]' <<<"$repos")
  jq -s . "${br[@]}" </dev/null >"$_NOW_WORK/branches.all" || return 1
  jq -s . "${ci[@]}" </dev/null >"$_NOW_WORK/ci.all" || return 1

  # The hot set and the log span, from what the commit logs hold now. A hot
  # file that does not parse is removed, so the next log update writes it again
  # instead of every refresh tripping on it.
  echo '{}' >"$_NOW_WORK/hot.all"
  echo '{}' >"$_NOW_WORK/log.all"
  while IFS= read -r r; do
    while IFS= read -r t; do
      [[ -n $t ]] || continue
      f=$(now_log_file "$NOW_DIR" "$r" "$t" hot)
      if [[ -f $f ]]; then
        if json_test 'type == "array"' "$f"; then
          tmp=$(mktemp "$_NOW_WORK/j.XXXXXX")
          jq --arg r "$r" --slurpfile h "$f" '.[$r] = ((.[$r] // []) + [$h[0][] | .path? | strings] | unique)' \
            "$_NOW_WORK/hot.all" >"$tmp" && mv "$tmp" "$_NOW_WORK/hot.all"
        else
          log "$r: $f did not parse — removed, the next refresh writes it again"
          rm -f "$f"
        fi
      fi
      f=$(now_log_file "$NOW_DIR" "$r" "$t" meta)
      if [[ -f $f ]] && json_test 'type == "object"' "$f"; then
        tmp=$(mktemp "$_NOW_WORK/j.XXXXXX")
        jq --arg r "$r" --arg t "$t" --slurpfile m "$f" \
          '.[$r][$t] = {commits: ($m[0].commits // 0), oldest_epoch: $m[0].oldest_epoch}' \
          "$_NOW_WORK/log.all" >"$tmp" && mv "$tmp" "$_NOW_WORK/log.all"
      fi
    done < <(_now_repo_trunks "$r")
  done < <(jq -r '.[]' <<<"$repos")

  [[ -s $_NOW_WORK/slack.ok ]] && slack=$_NOW_WORK/slack.json
  hours=$(jq -r '.window_hours | numbers | floor' <<<"$NOW_CFG")
  [[ $hours =~ ^[0-9]+$ ]] || hours=48

  tmp=$(mktemp "$NOW_DIR/.now.XXXXXX") || return 1
  if ! jq -n --arg company "$COMPANY" --arg org "$ORG" --argjson now "$(now_epoch)" --argjson hours "$hours" \
    --slurpfile prs "$prs" --slurpfile br "$_NOW_WORK/branches.all" --slurpfile ci "$_NOW_WORK/ci.all" \
    --slurpfile hot "$_NOW_WORK/hot.all" --slurpfile logs "$_NOW_WORK/log.all" --slurpfile slack "$slack" \
    --slurpfile errors "$_NOW_WORK/errors.all" --argjson br_ok "$(_now_all_ok branches)" \
    --argjson ci_ok "$(_now_all_ok ci)" '
    ($prs[0]) as $p | $br[0] as $b | $ci[0] as $c | ($slack[0]) as $s
    | {version: 1, company: $company, org: $org,
       generated: ($now | todate), generated_epoch: $now,
       window: {since: ($now - $hours * 3600 | todate), hours: $hours},
       sources: ({prs: (if $p != null then {ok: true, count: $p.count, query: $p.query,
                                             truncated: ($p.truncated == true),
                                             unreadable: [($p.unreadable // [])[] | strings]}
                        else {ok: false, count: 0, query: null} end),
                  branches: {ok: $br_ok,
                             events: ([$b[].events // 0] | add // 0),
                             candidates: ([$b[].candidates // 0] | add // 0),
                             compared: ([$b[].compared // 0] | add // 0),
                             skipped: ([$b[].skipped // 0] | add // 0),
                             truncated: any($b[]; .truncated == true),
                             out_of_time: any($b[]; .out_of_time == true),
                             dropped: (reduce ($b[] | (.dropped // {}) | to_entries[]) as $e
                                        ({deleted: 0, open_pr: 0, merged_pr: 0, closed_pr: 0, in_trunk: 0};
                                         .[$e.key] += ($e.value // 0)))},
                  ci: {ok: $ci_ok},
                  # Read with the open PRs, so not read when they were not.
                  # A reading from before messages existed has no .messages:
                  # that too is "not read", never "none".
                  messages: (if $p != null and ($p.messages | type) == "object"
                             then {ok: true, count: ($p.messages.items | length), prs: $p.messages.prs,
                                   unread_prs: $p.messages.unread_prs, cut: $p.messages.cut}
                             else {ok: false, count: 0} end),
                  log: $logs[0]}
                 + (if $s != null then {slack: ($s | del(.declarations, .people_learned))} else {} end)),
       work: ((if $p != null then $p.items else [] end) + [$b[].items[]]),
       trunks: [$c[].trunks[]],
       hot: $hot[0],
       declarations: (if $s != null then $s.declarations // [] else [] end),
       messages: (if $p != null then $p.messages.items // [] else [] end),
       errors: $errors[0]}' >"$tmp" 2>"$_NOW_WORK/join.err" ||
    ! json_test '.version == 1 and (.generated_epoch | type) == "number"
      and (.work | type) == "array"
      and all(.work[]; type == "object" and (.id | type) == "string" and (.repo | type) == "string" and (.url | type) == "string")
      and (.trunks | type) == "array" and all(.trunks[]; type == "object")
      and (.declarations | type) == "array" and (.errors | type) == "array" and (.hot | type) == "object"
      and (.messages | type) == "array"' \
      "$tmp"; then
    rm -f "$tmp"
    log "the sources did not join into a reading: $(head -1 "$_NOW_WORK/join.err" 2>/dev/null)"
    return 1
  fi
  chmod 600 "$tmp"
  mv "$tmp" "$NOW_DIR/now.json"
}

# _now_all_ok <prefix> — true when every source of that kind was read.
_now_all_ok() {
  local i
  for i in "${!_NOW_SRC_NAMES[@]}"; do
    [[ ${_NOW_SRC_NAMES[i]} == "$1"-* ]] || continue
    [[ ${_NOW_SRC_OK[i]} == 1 ]] || { echo false; return 0; }
  done
  echo true
}

# _now_learn_people <slack.json> — the Slack ids the reader matched to GitHub
# logins, merged into cache/now/people.json, newest answer per login, and no
# entry for an id that ends up under two logins.
_now_learn_people() {
  local f=$1 dst=$NOW_DIR/people.json src=/dev/null tmp
  json_test '(.people_learned // []) | type == "array" and length > 0' "$f" || return 0
  [[ -f $dst ]] && json_test 'type == "array"' "$dst" && src=$dst
  tmp=$(mktemp "$NOW_DIR/.people.XXXXXX")
  if jq -n --slurpfile old "$src" --slurpfile new "$f" '
      reduce ((($old[0] // []) + ($new[0].people_learned // []))[]
              | select(type == "object" and (.login | type) == "string")) as $p
        ({}; ($p.login | ascii_downcase) as $k | .[$k] = ((.[$k] // {}) + $p))
      | [.[]]
      # One Slack id under two logins, across runs, is a person who once
      # posted for a teammate: neither answer can be trusted, so both go.
      | ([.[] | .slack | strings] | group_by(.) | map(select(length > 1) | .[0])) as $torn
      | map(select(.slack as $s | any($torn[]; . == $s) | not))' >"$tmp"; then
    chmod 600 "$tmp"
    mv "$tmp" "$dst"
  else
    rm -f "$tmp"
    log "could not record the people the Slack reader matched"
  fi
}

# --collect: the reading itself. Internal, run by --refresh under its deadline
# so that a killed run leaves only its own temp dir behind.
_now_collect() {
  local timeout=$1 timeout_set=$2 repos trunks hours maxb maxa checks deploys r i st slack_on=false co any_log=false
  now_load
  now_require
  _now_source_collectors
  repos=$(now_repos) || exit 1
  trunks=$(jq -c '[.trunks[]? | strings]' <<<"$NOW_CFG")
  hours=$(jq -r '.window_hours' <<<"$NOW_CFG")
  maxb=$(jq -r '.max_branches' <<<"$NOW_CFG")
  maxa=$(jq -r '.max_ahead' <<<"$NOW_CFG")
  checks=$(jq -c '[.trunk_checks[]? | strings]' <<<"$NOW_CFG")
  deploys=$(jq -c '[.deploy_checks[]? | strings]' <<<"$NOW_CFG")

  _NOW_WORK=$(mktemp -d "$NOW_DIR/.collect.XXXXXX")
  trap 'rm -rf "$_NOW_WORK"' EXIT
  trap 'rm -rf "$_NOW_WORK"; exit 143' INT TERM
  # Every bare mktemp below (the commit log's git log dump among them) lands
  # in the directory the traps remove, so a deadline that kills this run
  # mid-log leaves nothing in the system temp dir.
  export TMPDIR=$_NOW_WORK
  # Each source gets the refresh's time less a margin for the join, so a slow
  # source stops and reports what it has before the deadline throws away
  # every other source. A budget set by hand stands when no --timeout came.
  if [[ $timeout_set == true || ! ${NOW_SOURCE_BUDGET-} =~ ^[0-9]+$ ]]; then
    NOW_SOURCE_BUDGET=$((timeout - 15 < 10 ? 10 : timeout - 15))
  fi
  export NOW_SOURCE_BUDGET
  _NOW_SRC_NAMES=()
  _NOW_SRC_PIDS=()
  _NOW_SRC_OK=()

  # Phase 2 seam: lib/slack.sh does not exist in v1, and when it does it runs
  # only for a team file that names a channel.
  if [[ -f $ROOT/lib/slack.sh && -n $(jq -r '.slack.channel // empty | strings' <<<"$NOW_CFG") ]]; then
    # shellcheck source=/dev/null
    source "$ROOT/lib/slack.sh"
    declare -F now_collect_slack >/dev/null && slack_on=true
  fi

  # The sources wait on the network, not on each other.
  _now_src_start prs now_collect_prs "$_NOW_WORK/prs.json" "$repos"
  while IFS= read -r r; do
    _now_src_start "branches-$r" now_collect_branches "$_NOW_WORK/branches-$r.json" "$r" "$trunks" "$hours" "$maxb" "$maxa"
    _now_src_start "ci-$r" now_collect_ci "$_NOW_WORK/ci-$r.json" "$r" "$trunks" "$checks" "$deploys"
  done < <(jq -r '.[]' <<<"$repos")
  [[ $slack_on == false ]] || _now_src_start slack now_collect_slack "$_NOW_WORK"

  : >"$_NOW_WORK/errors.jsonl"
  for i in "${!_NOW_SRC_PIDS[@]}"; do
    st=0
    wait "${_NOW_SRC_PIDS[i]}" || st=$?
    if ((st == 0)); then
      _NOW_SRC_OK[i]=1
    else
      _NOW_SRC_OK[i]=0
      jq -nc --arg s "$(_now_src_label "${_NOW_SRC_NAMES[i]}")" --arg m "$(_now_src_reason "${_NOW_SRC_NAMES[i]}" "$st")" \
        '{source: $s, message: $m}' >>"$_NOW_WORK/errors.jsonl"
    fi
  done
  # A source that said it worked but left nothing readable did not work.
  for i in "${!_NOW_SRC_NAMES[@]}"; do
    [[ ${_NOW_SRC_OK[i]} == 1 ]] || continue
    case ${_NOW_SRC_NAMES[i]} in
      slack) r=$_NOW_WORK/slack.json ;;
      *) r=$_NOW_WORK/${_NOW_SRC_NAMES[i]}.json ;;
    esac
    if [[ ${_NOW_SRC_NAMES[i]} == slack ]] &&
      json_test 'type == "object" and ((.declarations // []) | type == "array")' "$r"; then
      echo 1 >"$_NOW_WORK/slack.ok"
    elif [[ ${_NOW_SRC_NAMES[i]} != slack ]] && json_test '.ok == true' "$r"; then
      :
    else
      _NOW_SRC_OK[i]=0
      rm -f "$r"
      jq -nc --arg s "$(_now_src_label "${_NOW_SRC_NAMES[i]}")" \
        '{source: $s, message: "finished without a readable result"}' >>"$_NOW_WORK/errors.jsonl"
    fi
  done
  # A repository the PR search was refused for is unread, the rest are not:
  # its entry names it, so only its count turns to "not read".
  if [[ -s $_NOW_WORK/prs.json ]]; then
    jq -c --arg org "$ORG" '(.unreadable // [])[] | strings
      | {source: "prs \(.)", message: "GitHub cannot search \($org)/\(.) (deleted, renamed or SSO) — check now.repos"}' \
      "$_NOW_WORK/prs.json" >>"$_NOW_WORK/errors.jsonl" 2>/dev/null || true
  fi
  jq -s . "$_NOW_WORK/errors.jsonl" >"$_NOW_WORK/errors.all"

  # Every source failed: there is nothing newer than what is already cached.
  if [[ " ${_NOW_SRC_OK[*]} " != *" 1 "* ]]; then
    jq -r '.[] | "\(.source): \(.message)"' "$_NOW_WORK/errors.all" | while IFS= read -r r; do log "$r"; done
    die "no source could be read — the previous reading stays"
  fi
  jq -r '.[] | "not read this time — \(.source): \(.message)"' "$_NOW_WORK/errors.all" |
    while IFS= read -r r; do log "$r"; done

  _now_join "$repos" || die "the reading was not written — the previous reading stays"
  [[ -z ${NOW_WRITTEN_MARK-} ]] || : >"$NOW_WRITTEN_MARK"
  [[ ! -s $_NOW_WORK/slack.ok ]] || _now_learn_people "$_NOW_WORK/slack.json"

  # The commit logs come after the reading is in place: a first build on a
  # large repository is the slow part, and running out of time there must not
  # cost the reading. Only local git, as last fetched; nothing here fetches.
  # A run killed mid-write leaves its .log.* temp beside the logs; one older
  # than ten minutes belongs to no refresh still running (the lock is held).
  find "$NOW_DIR" -maxdepth 1 -name '.log.*' -type f -mmin +10 -exec rm -f {} + 2>/dev/null || true
  while IFS= read -r r; do
    co=$(now_checkout "$r") || continue
    if ! git -C "$co" rev-parse --git-dir >/dev/null 2>&1; then
      log "$r: $co is not a git checkout — commit log skipped"
      continue
    fi
    while IFS= read -r i; do
      [[ -n $i ]] || continue
      now_log_update "$co" "$r" "$i" "$NOW_DIR" || true
      any_log=true
    done < <(_now_repo_trunks "$r")
  done < <(jq -r '.[]' <<<"$repos")
  if [[ $any_log == true ]]; then
    _now_join "$repos" || log "the commit log span was not added to the reading; the next refresh adds it"
  fi
  source "$ROOT/lib/room.sh" && room_board_soon now || true
}

# --- view ---------------------------------------------------------------------------

_now_view() {
  local mode=$1 filters=$2 age max
  now_require
  [[ -f $NOW_DIR/now.json ]] || die "no reading yet — run: orgami now --refresh"
  age=$(now_reading_age)
  max=$(jq -r '.max_age_minutes' <<<"$NOW_CFG")
  [[ $max =~ ^[0-9]+$ ]] || max=10
  if [[ -z $age ]] || ((age > max * 60)); then
    log "the reading is older than $max min — refreshing in the background"
    now_refresh_background
  fi
  now_render "$mode" "$filters"
}

cmd_now() {
  local mode="" from="" repos_flag="" trunks_flag="" me_flag="" hours_flag=""
  local background=false timeout=60 timeout_set=false quiet=false repo="" zone="" mine=false out=text slug
  local -a checkouts=() setup_only=()
  _now_mode() {
    [[ -z $mode || $mode == "$1" ]] || die "$2 does not go with --$mode — usage: orgami now --help"
    mode=$1
  }
  while (($#)); do
    case $1 in
      -h | --help) printf 'usage: %s\n' "$NOW_USAGE"; return 0 ;;
      --setup) _now_mode setup "$1"; shift ;;
      --off) _now_mode off "$1"; shift ;;
      --refresh) _now_mode refresh "$1"; shift ;;
      --collect) _now_mode collect "$1"; shift ;;
      --background) _now_mode refresh "$1"; background=true; shift ;;
      --timeout)
        need_arg "$1" $# "--timeout wants seconds, e.g. --timeout 60"
        [[ $2 =~ ^[1-9][0-9]*$ ]] || die "--timeout wants a whole number of seconds, got '$2'"
        timeout=$2 timeout_set=true; shift 2 ;;
      --quiet) quiet=true; shift ;;
      --from) need_arg "$1" $# "--from wants a team file"; from=$2; setup_only+=("$1"); shift 2 ;;
      --repos) need_arg "$1" $# "--repos wants names, e.g. --repos shop"; repos_flag=$2; setup_only+=("$1"); shift 2 ;;
      --trunks) need_arg "$1" $# "--trunks wants branch names, e.g. --trunks staging,main"; trunks_flag=$2; setup_only+=("$1"); shift 2 ;;
      --checkout) need_arg "$1" $# "--checkout wants repo=path"; checkouts+=("$2"); setup_only+=("$1"); shift 2 ;;
      --me) need_arg "$1" $# "--me wants a GitHub login"; me_flag=$2; setup_only+=("$1"); shift 2 ;;
      --window-hours) need_arg "$1" $# "--window-hours wants hours, e.g. --window-hours 48"; hours_flag=$2; setup_only+=("$1"); shift 2 ;;
      --repo) need_arg "$1" $# "--repo wants a repository name"; repo=$2; shift 2 ;;
      --zone) need_arg "$1" $# "--zone wants a zone name"; zone=$2; shift 2 ;;
      --mine) mine=true; shift ;;
      --json) out=json; shift ;;
      *) die "unknown flag: $1 — usage: orgami now --help" ;;
    esac
  done
  # --timeout means a refresh, and also goes with the internal --collect,
  # which sizes each source's budget from it.
  if [[ $timeout_set == true && $mode != collect ]]; then
    _now_mode refresh --timeout
  fi
  unset -f _now_mode
  mode=${mode:-view}
  ((${#setup_only[@]} == 0)) || [[ $mode == setup ]] ||
    die "${setup_only[0]} goes with --setup — usage: orgami now --help"

  # In a checkout, the company is the one that watches this repository, as
  # near picks it, so a dev who maps the same org twice gets the right one.
  if [[ -z ${ORGAMI_COMPANY:-} ]] && slug=$(now_origin_slug 2>/dev/null); then
    now_pick_company "${slug#*/}" "${slug%%/*}" || true
  fi

  case $mode in
    setup) _now_setup "$from" "$repos_flag" "$trunks_flag" "$me_flag" "$hours_flag" "${checkouts[@]}" ;;
    off) _now_off ;;
    collect) _now_collect "$timeout" "$timeout_set" ;;
    refresh | view)
      local filters
      now_load
      if [[ -n $repo ]]; then
        repo=$(now_canonical_repo "$repo") ||
          die "--repo: no watched or mapped repository called '$repo' — orgami now --setup --repos adds one"
      fi
      # Without a login nothing can be told apart as mine, and an empty list
      # would read as "you have no work in flight".
      if [[ $mine == true && -z $(jq -r '.me // empty | strings' <<<"$NOW_CFG") ]]; then
        die "--mine needs your GitHub login — run: orgami now --setup --me <login>"
      fi
      filters=$(jq -nc --arg r "$repo" --arg z "$zone" --argjson m "$mine" \
        '{repo: (if $r == "" then null else $r end), zone: (if $z == "" then null else $z end), mine: $m}')
      if [[ $mode == refresh ]]; then
        _now_refresh "$background" "$timeout" "$quiet" "$out" "$filters"
      else
        _now_view "$out" "$filters"
      fi
      ;;
  esac
}
