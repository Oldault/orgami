# shellcheck shell=bash
# orgami room — each coding agent says what it is doing in the team's live
# room, hears when it collides with another, and settles it there. The room is
# the team's own Worker (room/, `orgami room deploy`); docs/room.md is the
# contract every call here is written against.
#
# The first half is shared with hooks/room-hook.sh, which runs on every tool
# call: it needs nothing from lib/common.sh, never dies, and reaches the
# network only where its caller bounded the wait. The commands below it are
# ordinary subcommands.
#
# Local state: the agent token in $DIR/room-token and the room it was issued
# by in $DIR/room.json (both 600); everything that expires in $DIR/cache/room
# (700, files 600): what each session last sent, the inbox the background
# poster read, the last seq read per agent id.

ROOM_USAGE='orgami room deploy [--name N] [--members a,b] [--client-id ID] [--client-secret-file F]
                   [--url U] [--dry-run] [--yes]
       orgami room connect [--token-file F] [--url U]
       orgami room open
       orgami room status [--json]
       orgami room intent "<text>" [--dry-run] [--json]
       orgami room set working|waiting|blocked|idle|done ["reason"] [--dry-run] [--json]
       orgami room say <thread> "<text>" [--dry-run] [--json]
       orgami room ask <agent-id|login> "<text>" [--wait S] [--dry-run] [--json]
       orgami room inbox [--wait S] [--json] [--all]
       orgami room watch [--timeout S] [--json]
       orgami room resolve <thread> "<outcome>" [--link URL]... [--dry-run] [--json]
       orgami room board [now|map|notes|report|all] [--dry-run] [--quiet]'

# At most one `files` post per session per this many seconds. An agent saves a
# file every few seconds while it works; the floor needs the set, not each save.
ROOM_DEBOUNCE=${ORGAMI_ROOM_DEBOUNCE:-20}
[[ $ROOM_DEBOUNCE =~ ^[0-9]+$ ]] || ROOM_DEBOUNCE=20

# The server cuts text at 2,000 characters (docs/room.md); refusing past it
# here says so instead of sending a message that arrives cut.
ROOM_TEXT_MAX=2000

# The contract's `paths` cap.
ROOM_PATHS_MAX=300

# The longest single wait /api/wait holds a request open.
ROOM_WAIT_MAX=50

# How long `orgami room watch` listens when not told. An agent starts it again
# each time it wakes, so this only bounds a watch nobody came back to.
ROOM_WATCH_DEFAULT=7200

# The board's body limit (docs/room.md): a payload past it is cut, never refused.
ROOM_BOARD_MAX=${ORGAMI_ROOM_BOARD_MAX:-524288}
[[ $ROOM_BOARD_MAX =~ ^[0-9]+$ ]] || ROOM_BOARD_MAX=524288

# The notes tab shows the newest this many: enough to read back a month of a
# busy team, few enough that the page loads at once.
ROOM_BOARD_NOTES=200

# The session-start hook sends the whole board when the last full post is older
# than this. Scans, readings and notes post their own kind as they happen; this
# catches up a machine that was off, or a post the room did not take.
ROOM_BOARD_EVERY=${ORGAMI_ROOM_BOARD_EVERY:-1800}
[[ $ROOM_BOARD_EVERY =~ ^[0-9]+$ ]] || ROOM_BOARD_EVERY=1800

# --- shared with hooks/room-hook.sh: no common.sh, never dies --------------------------

room_home() { printf '%s\n' "${ORGAMI_HOME:-$HOME/.orgami}"; }

# room_url_ok <url> — https, or http to this machine only: a token sent in the
# clear anywhere else is a token given away.
room_url_ok() {
  [[ $1 =~ ^https://[A-Za-z0-9.-]+(:[0-9]+)?(/[^[:space:]]*)?$ ]] && return 0
  [[ $1 =~ ^http://(localhost|127\.0\.0\.1|\[::1\])(:[0-9]+)?(/[^[:space:]]*)?$ ]]
}

room_url_local() { [[ $1 =~ ^http://(localhost|127\.0\.0\.1|\[::1\])(:[0-9]+)?(/|$) ]]; }

# room_sid <session id> — the first 8 characters, which name the session in
# its agent id, or status 1 when they could not be a file name.
room_sid() {
  local s=${1:0:8}
  [[ $s =~ ^[A-Za-z0-9_-]{1,8}$ ]] || return 1
  printf '%s\n' "$s"
}

# room_slug <dir> — owner/repo of the origin remote, or status 1.
room_slug() {
  local url
  url=$(git -C "$1" remote get-url origin 2>/dev/null) || return 1
  url=${url%/}
  url=${url%.git}
  [[ $url =~ [:/]([A-Za-z0-9_.-]+)/([A-Za-z0-9_.-]+)$ ]] || return 1
  printf '%s/%s\n' "${BASH_REMATCH[1]}" "${BASH_REMATCH[2]}"
}

# room_work_dir <cwd> <file> <command> — the directory a tool call works in,
# or nothing when the call names none. A session starts in one checkout and
# often edits another (a worktree beside it, by absolute path), and Claude
# Code moves the shell back to the start whenever a command leaves the
# project, so the hook's cwd is where the session began, not where it works.
# The edited file says where; for a shell command, a leading `cd <dir>` and a
# `git -C <dir>` do. A file not written yet is placed by its nearest existing
# parent.
room_work_dir() {
  local cwd=$1 file=$2 cmd=$3 d="" c="" g=""
  local q="(\"[^\"]+\"|'[^']+'|[^[:space:];&|()]+)"
  local re_cd="^[[:space:]]*cd[[:space:]]+$q"
  local re_git="(^|[;&|([:space:]])git[[:space:]]+-C[[:space:]]+$q"
  if [[ -n $file ]]; then
    [[ $file == /* ]] || file=$cwd/$file
    d=$(dirname -- "$file")
    while [[ ! -d $d && $d != / ]]; do d=$(dirname -- "$d"); done
  elif [[ -n $cmd ]]; then
    [[ $cmd =~ $re_cd ]] && c=$(_room_unquote "${BASH_REMATCH[1]}")
    [[ $cmd =~ $re_git ]] && g=$(_room_unquote "${BASH_REMATCH[2]}")
    # `cd a && git -C b commit` works in a/b: -C is relative to the cd.
    [[ -z $c ]] || { [[ $c == /* ]] && d=$c || d=$cwd/$c; }
    [[ -z $g ]] || { [[ $g == /* ]] && d=$g || d=${d:-$cwd}/$g; }
  fi
  [[ -n $d && -d $d ]] || return 0
  printf '%s\n' "$d"
}

# _room_unquote <word> — one shell word as the shell would pass it, for the
# shapes an agent writes a path in: quoted, or starting with ~.
_room_unquote() {
  local v=$1
  [[ $v == \"*\" || $v == \'*\' ]] && v=${v:1:${#v}-2}
  # A literal ~ to expand, which is why it is quoted here.
  # shellcheck disable=SC2088
  [[ $v == "~" || $v == "~/"* ]] && v=$HOME${v:1}
  printf '%s\n' "$v"
}

# room_has_credential <company dir> — a stored token, or the development
# stand-in (ORGAMI_ROOM_DEV_LOGIN, honoured only for a room on this machine).
room_has_credential() {
  [[ -s $1/room-token || -n ${ORGAMI_ROOM_DEV_LOGIN:-} ]]
}

# room_pick <owner> [any] — "company<TAB>url" of the company whose room a
# checkout of <owner>'s reports to: its org is <owner>, it names a room, and
# (unless `any`) this machine holds a credential for it. ORGAMI_COMPANY, when
# set, is the only candidate. Status 1 when none qualifies: a repository of
# another organization says nothing to this room, whatever is configured.
room_pick() {
  local owner=$1 any=${2:-} home f out c u
  local -a cfgs=()
  [[ -n $owner ]] || return 1
  home=$(room_home)
  for f in "$home"/*/config.json; do
    [[ -f $f ]] || continue
    c=${f%/config.json}
    [[ -z ${ORGAMI_COMPANY:-} || $c == "$home/$ORGAMI_COMPANY" ]] || continue
    [[ -n $any ]] || room_has_credential "$c" || continue
    cfgs+=("$f")
  done
  ((${#cfgs[@]})) || return 1
  out=$(jq -nr --arg o "$owner" '
    first(inputs | select(type == "object")
          | select((.org // "" | tostring | ascii_downcase) == ($o | ascii_downcase))
          | (.now.room.url? // empty | strings) as $u
          | [(input_filename | split("/") | .[-2]), $u] | @tsv) // empty' "${cfgs[@]}" 2>/dev/null) || true
  [[ -n $out ]] || return 1
  c=${out%%$'\t'*}
  u=${out#*$'\t'}
  u=${u%/}
  room_url_ok "$u" || return 1
  printf '%s\t%s\n' "$c" "$u"
}

# room_cache <company dir> — $DIR/cache/room, created 700, and its two
# subdirectories. Prints the path.
room_cache() {
  local c=$1/cache/room
  (umask 077 && mkdir -p "$c/sessions" "$c/hints") 2>/dev/null || return 1
  printf '%s\n' "$c"
}

# room_auth_cfg <company dir> <url> — the curl config line that authenticates,
# for `curl -K -`. The token reaches curl on its stdin, so it is in no process
# list, no shell trace and no log. A token is sent only to the room that
# issued it ($DIR/room.json): a team file edited later to name another URL
# gets nothing. ROOM_TOKEN_OVERRIDE is the token `connect` is about to check.
room_auth_cfg() {
  local d=$1 url=$2 tok="" issued=""
  if [[ -n ${ORGAMI_ROOM_DEV_LOGIN:-} ]] && room_url_local "$url"; then
    [[ $ORGAMI_ROOM_DEV_LOGIN =~ ^[A-Za-z0-9-]{1,39}$ ]] || return 1
    printf 'header = "X-Orgami-Login: %s"\n' "$ORGAMI_ROOM_DEV_LOGIN"
    return 0
  fi
  if [[ -n ${ROOM_TOKEN_OVERRIDE:-} ]]; then
    tok=$ROOM_TOKEN_OVERRIDE
  else
    [[ -r $d/room-token ]] || return 1
    IFS= read -r tok <"$d/room-token" || [[ -n $tok ]] || return 1
    issued=$(jq -r '.url // empty | strings' "$d/room.json" 2>/dev/null) || issued=""
    [[ ${issued%/} == "${url%/}" ]] || return 3
  fi
  [[ $tok =~ ^[A-Za-z0-9._~+/=-]{16,512}$ ]] || return 1
  printf 'header = "Authorization: Bearer %s"\n' "$tok"
}

# room_curl <company dir> <url> <method> <path> <max secs> <out file> [<body file>]
# — the HTTP status on stdout, "000" when nothing answered in time, the body
# in <out file>. Status 1 (nothing printed) without a credential, 3 when the
# token was issued by another room. Redirects are not followed: the token
# goes to the room's own host or nowhere.
room_curl() {
  local d=$1 base=$2 method=$3 path=$4 secs=$5 out=$6 body=${7:-} cfg code st=0
  cfg=$(room_auth_cfg "$d" "$base") || st=$?
  ((st == 0)) || return "$st"
  local -a a=(-sS -K - -X "$method" --max-time "$secs" -o "$out" -w '%{http_code}' -H 'Accept: application/json')
  [[ -z $body ]] || a+=(-H 'Content-Type: application/json' --data-binary "@$body")
  code=$(printf '%s\n' "$cfg" | curl "${a[@]}" "$base$path" 2>/dev/null) || true
  [[ $code =~ ^[0-9]{3}$ ]] || code=000
  room_reach "$d" "$code"
  printf '%s\n' "$code"
}

# room_reach <company dir> <http status> — remember whether the room took the
# last request: $DIR/cache/room/down exists from an answer that was not a
# success (none in time, a 5xx, a refused token) until the next one that was.
# The hook's declare gate reads it to fail open: a session told to post an
# intent to a room that cannot take it would be stopped for nothing.
room_reach() {
  local c=$1/cache/room
  [[ -d $c ]] || return 0
  if [[ $2 == 2?? ]]; then
    rm -f "$c/down" 2>/dev/null
  else
    printf '%s\n' "$2" >"$c/down" 2>/dev/null
  fi
  return 0
}

# room_detach <log> <command...> — start it outside this session and return at
# once (lib/common.sh has the same, which a hook does not load). stdin is
# /dev/null so the hook's pipe is never held open by the child.
room_detach() {
  local log=$1
  shift
  if command -v setsid >/dev/null 2>&1; then
    (setsid "$@" </dev/null >>"$log" 2>&1 &)
  else
    (nohup "$@" </dev/null >>"$log" 2>&1 &)
  fi
  return 0
}

# room_board_soon <kind> — after this process wrote something the board shows
# (a map, a reading, notes, a recap), send that kind to the room in the
# background. Called from scan, now, notes and weekly with DIR, COMPANY and
# ORGAMI_BIN set; does nothing without a room and a credential for it, and
# never waits or fails: a room that is down must not slow or break the
# command that called it. The poster's failures go to the hooks' worker log.
room_board_soon() {
  local kind=$1 url cache
  [[ -n ${DIR:-} && -n ${COMPANY:-} && -x ${ORGAMI_BIN:-} ]] || return 0
  [[ ${ORGAMI_ROOM_BOARD:-1} != 0 ]] || return 0
  room_has_credential "$DIR" || return 0
  url=$(jq -r '.now.room.url? // empty | strings' "$DIR/config.json" 2>/dev/null) || return 0
  room_url_ok "${url%/}" || return 0
  cache=$(room_cache "$DIR") || return 0
  room_detach "$cache/worker.log" env ORGAMI_COMPANY="$COMPANY" "$ORGAMI_BIN" room board "$kind" --quiet
}

# room_files <top> [<wrote file>] — the whole current set as a JSON array,
# relative to the repository root: tracked files whose content differs from
# HEAD, staged or not, and the untracked files this session wrote itself
# through Edit or Write (the hook lists them in <wrote file>, one
# "<top><TAB><path>" a line).
#
# Not every untracked file: a checkout collects backups, scratch output and
# downloads that no session of the day made, and a long-lived one (a server
# that runs cron sessions) holds the same ones for weeks. Each was listed by
# every lane of that checkout and collided with every other. A file a session
# made some other way (a generator, a shell redirect) joins the set once it is
# staged, since `git add` puts it in the diff against HEAD.
room_files() {
  local top=$1 wrote=${2:-} base
  # A repository with no commit yet diffs against the empty tree.
  base=$(git -C "$top" rev-parse -q --verify 'HEAD^{commit}' 2>/dev/null) ||
    base=$(git -C "$top" hash-object -t tree /dev/null 2>/dev/null) || return 1
  {
    room_content_paths "$top" diff "$base" || echo '[]'
    room_written "$top" "$wrote"
  } | jq -sc --argjson max "$ROOM_PATHS_MAX" 'add // [] | unique | .[:$max]'
}

# room_content_paths <dir> <diff|diff-tree> [args...] — the paths the diff
# changes as a JSON array, leaving out a change of mode alone. A chmod, or a
# checkout on a file system that does not keep the executable bit, flips the
# mode of files nobody edited, and a path in the set is a path that can
# collide. A renamed file counts at both its names: both are touched.
room_content_paths() {
  local dir=$1 raw hashes=""
  shift
  local -a flip=()
  raw=$(git -C "$dir" "$1" -z --raw --no-abbrev --no-renames "${@:2}" 2>/dev/null | jq -Rsc '
    split("\u0000") | [range(0; length - 1; 2) as $i
      | (.[$i] | ltrimstr(":") | split(" ")) as $m
      | {path: .[$i + 1], from: $m[0], to: $m[1], old: $m[2], new: $m[3], status: $m[4]}]') || return 1
  # A working tree file has no blob id in the diff (all zeros), so the only
  # way to know whether one whose mode changed kept its content is to hash it.
  # Only those are hashed, which is rarely more than a handful.
  mapfile -d '' flip < <(jq -j '.[] | select(.status == "M" and .from != .to
    and ([.from, .to] | all(. == "100644" or . == "100755")) and (.new | test("^0+$"))) | .path + "\u0000"' <<<"$raw")
  if ((${#flip[@]})); then
    hashes=$(git -C "$dir" hash-object -- "${flip[@]}" 2>/dev/null) || hashes=""
  fi
  jq -c --arg h "$hashes" --args '
    ([$ARGS.positional, ($h | split("\n") | map(select(length > 0)))]
     | if (.[0] | length) == (.[1] | length) then [transpose[] | {(.[0]): .[1]}] | add // {} else {} end) as $now
    | map(select(
        (.status == "M" and .from != .to
         and ([.from, .to] | all(. == "100644" or . == "100755"))
         and (if (.new | test("^0+$")) then $now[.path] == .old else .new == .old end)) | not)
      | .path)' "${flip[@]}" <<<"$raw"
}

# room_written <top> <wrote file> — of the files the hook saw this session
# write in <top>, those git lists as untracked (and not ignored), as a JSON
# array. One that was deleted since, or committed, is not listed.
room_written() {
  local top=$1 f=${2:-}
  local -a specs=()
  if [[ -n $f && -s $f ]]; then
    mapfile -d '' specs < <(jq -Rj --arg t "$top" '
      split("\t") | select(length > 1 and .[0] == $t) | ":(literal)" + (.[1:] | join("\t")) + "\u0000"' "$f" 2>/dev/null)
  fi
  if ((${#specs[@]} == 0)); then
    echo '[]'
    return 0
  fi
  git -C "$top" ls-files -z --others --exclude-standard -- "${specs[@]}" 2>/dev/null |
    jq -Rsc 'split("\u0000") | map(select(length > 0))'
}

# --- the commands' plumbing --------------------------------------------------------------

# shellcheck source=/dev/null
declare -F secrets_find >/dev/null || source "$ROOT/lib/secrets.sh"

# _room_load — COMPANY, DIR and ORG as load_company sets them, for the company
# whose room this checkout reports to (else the default), plus ROOM_URL (empty
# when none is set) and ROOM_CACHE.
_room_load() {
  local slug pick
  if [[ -z ${ORGAMI_COMPANY:-} ]] && slug=$(room_slug "$PWD") && pick=$(room_pick "${slug%%/*}" any); then
    export ORGAMI_COMPANY=${pick%%$'\t'*}
  fi
  load_company
  ROOM_URL=$(jq -r '.now.room.url? // empty | strings' "$DIR/config.json" 2>/dev/null) || ROOM_URL=""
  ROOM_URL=${ROOM_URL%/}
  ROOM_CACHE=$(room_cache "$DIR") || die "cannot create $DIR/cache/room — check the permissions of $DIR"
}

_room_need_url() {
  [[ -n $ROOM_URL ]] ||
    die "$COMPANY has no room yet — run: orgami room deploy, or orgami room connect --url <the room's URL>"
  room_url_ok "$ROOM_URL" ||
    die "the room URL in $DIR/config.json ($ROOM_URL) is not https — fix it with: orgami room connect --url https://…"
}

# _room_api <method> <path> [<body file>] [<max secs>] — the answer's body on
# stdout, or a death that says what to do. Run it in $(...) || exit 1.
_room_api() {
  local method=$1 path=$2 body=${3:-} secs=${4:-15} out code st=0 err after
  out=$(mktemp)
  code=$(room_curl "$DIR" "$ROOM_URL" "$method" "$path" "$secs" "$out" "$body") || st=$?
  if ((st != 0)); then
    rm -f "$out"
    ((st == 3)) && die "this machine's token was issued by $(jq -r '.url // "another room"' "$DIR/room.json" 2>/dev/null), and the room is now $ROOM_URL — run: orgami room connect"
    die "this machine is not connected to the room — make a token on the floor ($ROOM_URL, connect a machine), then: orgami room connect"
  fi
  err=$(jq -r '.error? // empty | strings' "$out" 2>/dev/null | tr -d '\000-\037' | head -c 300) || err=""
  case $code in
    2??)
      cat "$out"
      rm -f "$out"
      return 0
      ;;
    000)
      rm -f "$out"
      die "the room at $ROOM_URL did not answer within $secs s — check the network, then rerun"
      ;;
    401)
      rm -f "$out"
      die "the room refused this machine's token${err:+ ($err)} — make a new one on the floor ($ROOM_URL), then: orgami room connect"
      ;;
    429)
      after=$(jq -r '.retry_after? // empty | numbers | floor' "$out" 2>/dev/null) || after=""
      rm -f "$out"
      die "the room is holding this agent back (600 events an hour)${after:+ — try again in $after s}"
      ;;
    *)
      rm -f "$out"
      die "the room answered $code${err:+: $err}"
      ;;
  esac
}

# _room_me — the login this machine's token maps to: from $DIR/room.json, or
# asked of the room once and remembered.
_room_me() {
  local login who tmp
  # In development the stand-in login is who the room sees on every request,
  # so it is also whose agent id this is, whatever connect stored.
  if [[ -n ${ORGAMI_ROOM_DEV_LOGIN:-} ]] && room_url_local "$ROOM_URL"; then
    login=$ORGAMI_ROOM_DEV_LOGIN
  else
    login=$(jq -r '.login // empty | strings' "$DIR/room.json" 2>/dev/null) || login=""
  fi
  if [[ -z $login ]]; then
    who=$(_room_api GET /api/whoami "" 10) || exit 1
    login=$(jq -r '.login // empty | strings' <<<"$who")
    [[ $login =~ ^[A-Za-z0-9-]{1,39}$ ]] || die "the room answered whoami with no login — check the room, or run: orgami room connect"
    if [[ -f $DIR/room.json ]]; then
      tmp=$(mktemp "$DIR/.room.XXXXXX")
      if jq --arg l "$login" '.login = $l' "$DIR/room.json" >"$tmp" 2>/dev/null; then
        chmod 600 "$tmp"
        mv "$tmp" "$DIR/room.json"
      else
        rm -f "$tmp"
      fi
    fi
  fi
  printf '%s\n' "$login"
}

_room_machine() {
  local h=${HOSTNAME:-}
  [[ -n $h ]] || h=$(uname -n 2>/dev/null) || h=""
  h=${h%%.*}
  [[ $h =~ ^[A-Za-z0-9_-]{1,63}$ ]] || h=unknown
  printf '%s\n' "$h"
}

# _room_session — the session half of this caller's agent id. A hook is given
# Claude Code's session_id; a command run by an agent finds it in the
# environment, or, inside an agent with none exported, takes the session the
# hooks last saw in this same checkout; anything else (a person at a terminal)
# gets an id of its own per terminal, kept so its lane stays one lane.
_room_session() {
  local s top f best="" best_t=0 t now
  for s in "${ORGAMI_SESSION_ID:-}" "${CLAUDE_SESSION_ID:-}" "${CLAUDE_CODE_SESSION_ID:-}"; do
    [[ -n $s ]] || continue
    room_sid "$s" && return 0
    die "the session id in the environment ($s) is not one orgami can use — letters, digits, - and _"
  done
  if [[ -n ${CLAUDECODE:-}${ORGAMI_ROOM_AGENT:-} ]] && top=$(git rev-parse --show-toplevel 2>/dev/null); then
    now=$(now_epoch)
    for f in "$ROOM_CACHE"/sessions/*.top; do
      [[ -f $f ]] || continue
      [[ $(cat "$f" 2>/dev/null) == "$top" ]] || continue
      t=$(file_mtime "$f")
      # A session idle for six hours has left the floor (docs/room.md, lanes).
      ((now - t < 21600 && t > best_t)) || continue
      best=$(basename "$f" .top)
      best_t=$t
    done
    [[ -n $best ]] && { printf '%s\n' "$best"; return 0; }
  fi
  _room_terminal_id
}

_room_terminal_id() {
  local key id f=$ROOM_CACHE/terminals.json tmp
  key=$(tty 2>/dev/null) || key=none
  [[ -n $key ]] || key=none
  id=$(jq -r --arg k "$key" '.[$k] // empty | strings' "$f" 2>/dev/null) || id=""
  if [[ ! $id =~ ^[a-f0-9]{8}$ ]]; then
    id=$(od -An -N4 -tx1 /dev/urandom | tr -d ' \n')
    [[ $id =~ ^[a-f0-9]{8}$ ]] || die "could not make a session id from /dev/urandom"
    tmp=$(mktemp "$ROOM_CACHE/.terminals.XXXXXX")
    { jq --arg k "$key" --arg v "$id" 'if type == "object" then . else {} end | .[$k] = $v' "$f" 2>/dev/null ||
      jq -n --arg k "$key" --arg v "$id" '{($k): $v}'; } >"$tmp"
    chmod 600 "$tmp"
    mv "$tmp" "$f"
  fi
  printf '%s\n' "$id"
}

# _room_agent — "<login>/<session>"; with `dry` a missing login is not looked
# up, since a dry run asks the room nothing.
_room_agent() {
  local login="" sid
  if [[ ${1:-} == dry ]]; then
    login=$(jq -r '.login // empty | strings' "$DIR/room.json" 2>/dev/null) || login=""
    [[ -n $login ]] || login=${ORGAMI_ROOM_DEV_LOGIN:-'<login>'}
  else
    login=$(_room_me) || exit 1
  fi
  sid=$(_room_session) || exit 1
  printf '%s/%s\n' "$login" "$sid"
}

# _room_screen <what> <text> — refuses text that looks like a credential, or
# that names another client configured on this machine. Refused, never
# redacted: a redacted message reads as if it said something else. Only the
# kind and the first characters of a match are echoed, since the refusal lands
# in a terminal or an agent's transcript.
_room_screen() {
  local what=$1 text=$2 found kind near other org pat
  local -a problems=()
  if found=$(secrets_find <<<"$text"); then
    while IFS=$'\t' read -r kind near; do
      [[ -n $kind ]] && problems+=("looks like a credential ($kind): ${near:0:6}…")
    done <<<"$found"
  else
    problems+=("the credential screen could not run — check that jq works and $SECRETS_TSV exists")
  fi
  while read -r other; do
    [[ -n $other && $other != "$COMPANY" ]] || continue
    org=$(jq -r '.org // empty' "$(company_dir "$other")/config.json" 2>/dev/null) || org=""
    for pat in "$other" "$org"; do
      [[ -n $pat && ${#pat} -ge 3 ]] || continue
      grep -qiE -- "(^|[^A-Za-z0-9-])$pat([^A-Za-z0-9-]|$)" <<<"$text" &&
        problems+=("mentions another client you have configured here: $pat")
    done
  done < <(companies)
  ((${#problems[@]} == 0)) && return 0
  {
    echo "orgami: not sent — the $what:"
    printf '  - %s\n' "${problems[@]}"
    echo "Everyone in the room reads it, and it is kept. Say where the value lives instead of quoting it."
  } >&2
  return 1
}

# _room_text <what> <text> [one-line] — the checks every text passes before
# anything else happens.
_room_text() {
  local what=$1 text=$2
  [[ -n ${text//[[:space:]]/} ]] || die "the $what is empty — say what you mean in one line"
  ((${#text} <= ROOM_TEXT_MAX)) || die "the $what is ${#text} characters; the room keeps $ROOM_TEXT_MAX — shorten it, or link to where the rest is"
  if [[ ${3:-} == one-line && $text == *$'\n'* ]]; then
    die "the $what is one line — the floor shows it beside the lane"
  fi
  return 0
}

_room_thread_ok() {
  [[ $1 =~ ^[A-Za-z0-9_.:-]{1,64}$ ]] || die "'$1' is not a thread id — orgami room status lists the open ones"
}

_room_enc() { jq -rn --arg v "$1" '$v | @uri'; }

# _room_send <kind> <data json> <dry> <fmt> — post one event as this agent.
# Prints the room's answer (the event with its seq) as JSON or one line.
_room_send() {
  local kind=$1 data=$2 dry=$3 fmt=$4 agent body resp
  if [[ $dry == true ]]; then
    agent=$(_room_agent dry) || exit 1
  else
    agent=$(_room_agent) || exit 1
  fi
  body=$(jq -n --arg k "$kind" --arg a "$agent" --arg m "$(_room_machine)" --argjson d "$data" \
    '{kind: $k, agent: {id: $a, machine: $m}, data: $d}')
  if [[ $dry == true ]]; then
    if [[ $fmt == json ]]; then
      jq -n --arg u "$ROOM_URL/api/events" --argjson b "$body" '{dry_run: true, post: $u, event: $b}'
    else
      echo "would send to $ROOM_URL/api/events:"
      jq . <<<"$body" | sed 's/^/  /'
    fi
    return 0
  fi
  local f
  f=$(mktemp)
  printf '%s\n' "$body" >"$f"
  resp=$(_room_api POST /api/events "$f" 15) || { rm -f "$f"; exit 1; }
  rm -f "$f"
  if [[ $fmt == json ]]; then
    jq --arg a "$agent" '. + {agent_id: $a}' <<<"$resp" 2>/dev/null || printf '%s\n' "$resp"
  else
    jq -r --arg k "$kind" --arg a "$agent" '"\($k) sent as \($a)" + (if .seq then " (#\(.seq))" else "" end)
      + (if .thread then " — thread \(.thread)" else "" end)' <<<"$resp" 2>/dev/null || echo "$kind sent"
  fi
}

# _room_args — the parse every posting command shares: --dry-run, --json, --,
# and positionals into ROOM_POS. Unknown flags die. ROOM_EXTRA_FLAGS names the
# value-taking flags a command adds; their values land in ROOM_OPT[flag]
# (repeatable ones joined by newlines).
_room_args() {
  ROOM_POS=()
  ROOM_DRY=false
  ROOM_FMT=text
  declare -gA ROOM_OPT=()
  local f
  while (($#)); do
    case $1 in
      --dry-run) ROOM_DRY=true; shift ;;
      --json) ROOM_FMT=json; shift ;;
      --)
        shift
        ROOM_POS+=("$@")
        break
        ;;
      --*)
        f=$1
        if [[ " ${ROOM_EXTRA_FLAGS:-} " == *" $f "* ]]; then
          need_arg "$f" $# "$f wants a value — usage: orgami room --help"
          ROOM_OPT[$f]+="${ROOM_OPT[$f]:+$'\n'}$2"
          shift 2
        elif [[ " ${ROOM_BOOL_FLAGS:-} " == *" $f "* ]]; then
          ROOM_OPT[$f]=true
          shift
        else
          die "unknown flag: $f — usage: orgami room --help"
        fi
        ;;
      *) ROOM_POS+=("$1"); shift ;;
    esac
  done
}

# --- the inbox: what concerns this agent, and what it has read ------------------------------

# _room_seen <agent> — the last seq this agent was shown, 0 when none.
_room_seen() {
  local s
  s=$(jq -r --arg a "$1" '.[$a] // 0 | numbers | floor' "$ROOM_CACHE/seen.json" 2>/dev/null) || s=0
  [[ $s =~ ^[0-9]+$ ]] || s=0
  printf '%s\n' "$s"
}

_room_seen_set() {
  local agent=$1 seq=$2 tmp f=$ROOM_CACHE/seen.json
  [[ $seq =~ ^[0-9]+$ ]] || return 0
  tmp=$(mktemp "$ROOM_CACHE/.seen.XXXXXX") || return 1
  if { jq --arg a "$agent" --argjson s "$seq" 'if type == "object" then . else {} end
         | .[$a] = ([.[$a] // 0, $s] | max)' "$f" 2>/dev/null ||
       jq -n --arg a "$agent" --argjson s "$seq" '{($a): $s}'; } >"$tmp"; then
    chmod 600 "$tmp"
    mv "$tmp" "$f"
  else
    rm -f "$tmp"
    return 1
  fi
}

# _room_cache_inbox <agent> <sid> <inbox json> [<state json>] — fold what the
# room answered into the inbox cache the edit hook reads: the unread events,
# and what every thread is, kept across reads. Never the network.
_room_cache_inbox() {
  local agent=$1 sid=$2 inbox=$3 state=${4:-null} f tmp seen prev
  f=$ROOM_CACHE/inbox-$sid.json
  seen=$(_room_seen "$agent")
  # A cache that does not parse is started again rather than blocking every
  # later write: the worst it costs is a reminder that comes a post later.
  prev=$(jq -c 'select(type == "object")' "$f" 2>/dev/null) || prev=""
  [[ -n $prev ]] || prev='{}'
  tmp=$(mktemp "$ROOM_CACHE/.inbox.XXXXXX") || return 1
  if jq -n -L "$ROOT/lib" --arg a "$agent" --argjson seen "$seen" --argjson in "$inbox" --argjson st "$state" \
    --argjson p "$prev" --argjson now "$(now_epoch)" '
      include "room";
      (($p.threads // {}) + ($st | if type == "object" then room_threads_of_state else {} end)) as $t0
      | ([($p.events // [])[], ($in.events // [])[]] | unique_by(.seq) | room_unread($seen)) as $ev
      | {agent: $a, at: $now, seen: $seen, events: $ev, threads: ($in.events // [] | room_fold_threads($t0))}' >"$tmp" 2>/dev/null; then
    chmod 600 "$tmp"
    mv "$tmp" "$f"
  else
    rm -f "$tmp"
    return 1
  fi
}

# _room_wait_until <agent> <after> <secs> <jq filter on one event> [<$t>] —
# long-poll /api/wait in turns of at most 50 s until an event passes the
# filter or the time is up. The filter may use $t (the last argument) and $m
# (the agent). Prints {seq, events} of the answer that held one, else nothing.
_room_wait_until() {
  local agent=$1 after=$2 secs=$3 filter=$4 targ=${5:-} enc end left t resp hit
  enc=$(_room_enc "$agent")
  end=$((SECONDS + secs))
  while :; do
    left=$((end - SECONDS))
    ((left > 0)) || return 0
    t=$((left < ROOM_WAIT_MAX ? left : ROOM_WAIT_MAX))
    resp=$(_room_api GET "/api/wait?agent=$enc&after=$after&timeout=$t" "" $((t + 10))) || exit 1
    hit=$(jq -c --arg t "$targ" --arg m "$agent" "[.events // [] | .[] | select(type == \"object\") | select($filter)] | length" <<<"$resp" 2>/dev/null) || hit=0
    if [[ $hit =~ ^[0-9]+$ ]] && ((hit > 0)); then
      printf '%s\n' "$resp"
      return 0
    fi
    after=$(jq -r --argjson d "$after" '[.events // [] | .[] | .seq? | numbers] + [$d] | max' <<<"$resp" 2>/dev/null) || return 0
  done
}

# --- the commands ----------------------------------------------------------------------------

_room_open() {
  (($# == 0)) || die "room open takes nothing — usage: orgami room --help"
  _room_load
  _room_need_url
  printf '%s/\n' "$ROOM_URL"
}

_room_set_url() {
  local url=${1%/} tmp
  tmp=$(mktemp "$DIR/config.json.XXXXXX")
  # A machine that never set up `now` gets it written as off: the room needs
  # no reading of GitHub, and `now` stays exactly as unset as it was.
  if jq --arg u "$url" '.now = ((.now // {off: true}) | if type == "object" then . else {off: true} end)
                        | .now.room = {url: $u}' "$DIR/config.json" >"$tmp"; then
    mv "$tmp" "$DIR/config.json"
  else
    rm -f "$tmp"
    die "could not write $DIR/config.json"
  fi
  ROOM_URL=$url
}

_room_connect() {
  local file="" url="" tok who login kind tmp
  while (($#)); do
    case $1 in
      --token-file) need_arg "$1" $# "--token-file wants a file, or - for stdin"; file=$2; shift 2 ;;
      --url) need_arg "$1" $# "--url wants the room's URL"; url=$2; shift 2 ;;
      *) die "unknown argument: $1 — usage: orgami room connect [--token-file F] [--url U]" ;;
    esac
  done
  _room_load
  if [[ -n $url ]]; then
    room_url_ok "${url%/}" || die "--url wants https://… (http only for localhost), got $url"
    url=${url%/}
  else
    _room_need_url
    url=$ROOM_URL
  fi
  # A development room (ROOM_DEV=1, on this machine) takes a login header
  # instead of a token: nothing to read, nothing to store.
  if [[ -n ${ORGAMI_ROOM_DEV_LOGIN:-} ]] && room_url_local "$url" && [[ -z $file ]]; then
    ROOM_URL=$url
    who=$(_room_api GET /api/whoami "" 15) || exit 1
    login=$(jq -r '.login // empty | strings' <<<"$who" 2>/dev/null) || login=""
    [[ $login =~ ^[A-Za-z0-9-]{1,39}$ ]] || die "the room answered whoami with no login — is it running with ROOM_DEV=1?"
    tmp=$(mktemp "$DIR/.room.XXXXXX")
    chmod 600 "$tmp"
    jq -n --arg u "$url" --arg l "$login" --argjson t "$(now_epoch)" '{url: $u, login: $l, connected_epoch: $t, dev: true}' >"$tmp"
    mv "$tmp" "$DIR/room.json"
    [[ $(jq -r '.now.room.url? // empty' "$DIR/config.json") == "$url" ]] || _room_set_url "$url"
    echo "connected to the development room at $url as $login (ORGAMI_ROOM_DEV_LOGIN, no token)"
    return 0
  fi
  if [[ $file == - ]]; then
    IFS= read -r tok || [[ -n $tok ]] || die "no token on stdin"
  elif [[ -n $file ]]; then
    [[ -r $file ]] || die "cannot read $file"
    IFS= read -r tok <"$file" || [[ -n $tok ]] || die "$file is empty — paste the token from the floor into it"
  else
    [[ -t 0 && -t 2 ]] || die "no terminal to type the token into — save it to a file and run: orgami room connect --token-file <file>"
    echo "Make a token on the floor: $url/ (connect a machine). It is shown once." >&2
    read -rsp "Agent token: " tok
    echo >&2
  fi
  tok=${tok//[[:space:]]/}
  [[ $tok =~ ^[A-Za-z0-9._~+/=-]{16,512}$ ]] || die "that does not look like a room token — copy it again from the floor"

  ROOM_URL=$url
  who=$(ROOM_TOKEN_OVERRIDE=$tok _room_api GET /api/whoami "" 15) || exit 1
  login=$(jq -r '.login // empty | strings' <<<"$who" 2>/dev/null) || login=""
  kind=$(jq -r '.kind // empty | strings' <<<"$who" 2>/dev/null) || kind=""
  [[ $login =~ ^[A-Za-z0-9-]{1,39}$ ]] || die "the room answered whoami with no login — is $url an orgami room?"
  [[ -z $kind || $kind == agent ]] || die "the room says this is a $kind sign-in, not an agent token — make one on the floor (connect a machine)"

  tmp=$(mktemp "$DIR/.room-token.XXXXXX")
  chmod 600 "$tmp"
  printf '%s\n' "$tok" >"$tmp"
  mv "$tmp" "$DIR/room-token"
  tmp=$(mktemp "$DIR/.room.XXXXXX")
  chmod 600 "$tmp"
  jq -n --arg u "$url" --arg l "$login" --argjson t "$(now_epoch)" '{url: $u, login: $l, connected_epoch: $t}' >"$tmp"
  mv "$tmp" "$DIR/room.json"
  [[ $(jq -r '.now.room.url? // empty' "$DIR/config.json") == "$url" ]] || _room_set_url "$url"
  echo "connected to $url as $login"
}

_room_status() {
  local who state agent view
  ROOM_EXTRA_FLAGS="" ROOM_BOOL_FLAGS="" _room_args "$@"
  ((${#ROOM_POS[@]} == 0)) || die "room status takes no argument — usage: orgami room --help"
  [[ $ROOM_DRY == false ]] || die "room status only reads; it has no --dry-run"
  _room_load
  _room_need_url
  who=$(_room_api GET /api/whoami "" 10) || exit 1
  state=$(_room_api GET /api/state "" 15) || exit 1
  agent=$(_room_agent) || exit 1
  view=$(jq -c -L "$ROOT/lib" --arg u "$ROOM_URL" --argjson w "$who" --arg a "$agent" \
    'include "room"; room_state_view($u; $w; $a)' <<<"$state" 2>/dev/null) ||
    die "the room's state is not what this orgami reads — run: orgami update"
  if [[ $ROOM_FMT == json ]]; then
    jq -L "$ROOT/lib" 'include "room"; . + {text: room_status_text}' <<<"$view"
  else
    jq -r -L "$ROOT/lib" 'include "room"; room_status_text' <<<"$view"
  fi
}

_room_intent() {
  ROOM_EXTRA_FLAGS="" ROOM_BOOL_FLAGS="" _room_args "$@"
  ((${#ROOM_POS[@]} == 1)) || die "intent takes one quoted line — usage: orgami room intent \"<text>\""
  local text=${ROOM_POS[0]}
  _room_text intent "$text" one-line
  _room_load
  _room_need_url
  _room_screen intent "$text" || exit 1
  _room_send intent "$(jq -nc --arg t "$text" '{text: $t}')" "$ROOM_DRY" "$ROOM_FMT"
  # Sent (a failure has exited): what the hook's declare gate waits for
  # before this session's first edit, commit, push or pull request.
  local sid
  if [[ $ROOM_DRY == false ]] && sid=$(_room_session 2>/dev/null); then
    : >"$ROOM_CACHE/sessions/$sid.intent" 2>/dev/null || log "could not record the intent locally; the next edit may ask for it again"
  fi
  return 0
}

_room_set() {
  ROOM_EXTRA_FLAGS="" ROOM_BOOL_FLAGS="" _room_args "$@"
  ((${#ROOM_POS[@]} == 1 || ${#ROOM_POS[@]} == 2)) ||
    die "set takes a state and an optional reason — usage: orgami room set working|waiting|blocked|idle|done [\"reason\"]"
  local state=${ROOM_POS[0]} reason=${ROOM_POS[1]:-} data
  case $state in
    working | waiting | blocked | idle | done) ;;
    *) die "'$state' is not a state — working, waiting, blocked, idle or done" ;;
  esac
  [[ -z $reason ]] || _room_text reason "$reason" one-line
  _room_load
  _room_need_url
  [[ -z $reason ]] || _room_screen reason "$reason" || exit 1
  data=$(jq -nc --arg s "$state" --arg r "$reason" '{state: $s} + (if $r == "" then {} else {reason: $r} end)')
  _room_send status "$data" "$ROOM_DRY" "$ROOM_FMT"
}

_room_say() {
  ROOM_EXTRA_FLAGS="--reply-to" ROOM_BOOL_FLAGS="" _room_args "$@"
  ((${#ROOM_POS[@]} == 2)) || die "say takes a thread and one quoted message — usage: orgami room say <thread> \"<text>\""
  local thread=${ROOM_POS[0]} text=${ROOM_POS[1]} reply=${ROOM_OPT[--reply-to]:-} data
  _room_thread_ok "$thread"
  [[ -z $reply || $reply =~ ^[0-9]+$ ]] || die "--reply-to wants the seq of the message, e.g. --reply-to 42"
  _room_text message "$text"
  _room_load
  _room_need_url
  _room_screen message "$text" || exit 1
  data=$(jq -nc --arg t "$thread" --arg x "$text" --arg r "$reply" \
    '{thread: $t, text: $x} + (if $r == "" then {} else {reply_to: ($r | tonumber)} end)')
  _room_send msg "$data" "$ROOM_DRY" "$ROOM_FMT"
}

_room_ask() {
  ROOM_EXTRA_FLAGS="--wait" ROOM_BOOL_FLAGS="" _room_args "$@"
  ((${#ROOM_POS[@]} == 2)) || die "ask takes an agent id or a login, then one quoted question — usage: orgami room ask <agent-id|login> \"<text>\""
  local to=${ROOM_POS[0]} text=${ROOM_POS[1]} wait=${ROOM_OPT[--wait]:-} sent thread seq me got answer
  [[ $to =~ ^[A-Za-z0-9-]{1,39}(/[A-Za-z0-9_-]{1,8})?$ ]] ||
    die "'$to' is neither an agent id (login/abcd1234) nor a login — orgami room status lists the lanes"
  [[ -z $wait || $wait =~ ^[0-9]+$ ]] || die "--wait wants seconds, e.g. --wait 120"
  _room_text question "$text"
  _room_load
  _room_need_url
  _room_screen question "$text" || exit 1
  if [[ $ROOM_DRY == true || -z $wait || $wait == 0 ]]; then
    _room_send ask "$(jq -nc --arg t "$to" --arg x "$text" '{to: $t, text: $x}')" "$ROOM_DRY" "$ROOM_FMT"
    return 0
  fi
  sent=$(_room_send ask "$(jq -nc --arg t "$to" --arg x "$text" '{to: $t, text: $x}')" false json) || exit 1
  thread=$(jq -r '.thread // .data.thread // empty | strings' <<<"$sent")
  seq=$(jq -r '.seq // 0 | numbers | floor' <<<"$sent")
  me=$(jq -r '.agent_id // empty' <<<"$sent")
  [[ -n $thread ]] || die "the room took the question (#$seq) but named no thread — the answer will be in: orgami room inbox"
  log "asked $to in thread $thread (#$seq) — waiting up to $wait s for an answer"
  local mine='.kind == "msg" and ((.data.thread // .thread) == $t) and ((.agent.id // "") != $m)'
  got=$(_room_wait_until "$me" "$seq" "$wait" "$mine" "$thread") || exit 1
  answer=null
  if [[ -n $got ]]; then
    answer=$(jq -c --arg t "$thread" --arg m "$me" "first(.events[] | select(type == \"object\") | select($mine)) // null" <<<"$got" 2>/dev/null) || answer=null
  fi
  if [[ $ROOM_FMT == json ]]; then
    jq -n -L "$ROOT/lib" --argjson s "$sent" --arg t "$thread" --argjson a "${answer:-null}" --argjson w "$wait" '
      include "room";
      {thread: $t, seq: $s.seq, agent_id: $s.agent_id, waited: $w,
       answer: (if $a == null then null else ($a | room_event_view) end),
       text: (if $a == null then "no answer in \($w) s in thread \($t) — orgami room inbox shows it when it comes"
              else ($a | room_event_text) + "\n\n" + room_quoted_note end)}'
  elif [[ $answer == null ]]; then
    echo "no answer in $wait s in thread $thread — orgami room inbox shows it when it comes"
  else
    jq -r -L "$ROOT/lib" 'include "room"; room_event_text, "", room_quoted_note' <<<"$answer"
  fi
}

_room_inbox() {
  ROOM_EXTRA_FLAGS="--wait" ROOM_BOOL_FLAGS="--all" _room_args "$@"
  ((${#ROOM_POS[@]} == 0)) || die "room inbox takes no argument — usage: orgami room --help"
  [[ $ROOM_DRY == false ]] || die "room inbox only reads; it has no --dry-run"
  local wait=${ROOM_OPT[--wait]:-0} all=${ROOM_OPT[--all]:-false} agent sid seen after enc resp n
  [[ $wait =~ ^[0-9]+$ ]] || die "--wait wants seconds, e.g. --wait 30"
  _room_load
  _room_need_url
  agent=$(_room_agent) || exit 1
  sid=${agent#*/}
  seen=$(_room_seen "$agent")
  after=$seen
  [[ $all == true ]] && after=0
  enc=$(_room_enc "$agent")
  resp=$(_room_api GET "/api/inbox?agent=$enc&after=$after" "" 15) || exit 1
  n=$(jq -r '[.events // [] | .[] | select(type == "object")] | length' <<<"$resp" 2>/dev/null) || n=0
  if [[ $n == 0 ]] && ((wait > 0)); then
    resp=$(_room_wait_until "$agent" "$after" "$wait" 'type == "object"') || exit 1
    [[ -n $resp ]] || resp='{"events": []}'
  fi
  _room_show "$agent" "$sid" "$seen" "$all" "$resp" ""
}

# _room_show <agent> <sid> <seen> <all> <answer json> <next> — print what the
# room answered as `inbox` does (text or JSON per ROOM_FMT), with <next> as a
# last line when there is something, then mark it read.
_room_show() {
  local agent=$1 sid=$2 seen=$3 all=$4 resp=$5 next=$6 out last
  out=$(jq -c -L "$ROOT/lib" --arg a "$agent" --argjson all "$all" --argjson seen "$seen" --arg next "$next" '
    include "room";
    [.events // [] | .[] | select(type == "object")] | sort_by(.seq) as $ev
    | {agent: $a, seen_before: $seen, seq: ($ev | room_last_seq($seen)),
       events: [$ev[] | room_event_view],
       text: (room_inbox_text($a; $ev; $all) + (if $next != "" and ($ev | length) > 0 then "\n" + $next else "" end))}' <<<"$resp" 2>/dev/null) ||
    die "the room's inbox is not what this orgami reads — run: orgami update"
  if [[ $ROOM_FMT == json ]]; then
    jq . <<<"$out"
  else
    jq -r .text <<<"$out"
  fi
  # Shown, so read: the seq only moves forward, and the edit hook's cache
  # drops what was just printed.
  last=$(jq -r .seq <<<"$out")
  _room_seen_set "$agent" "$last" || log "could not record what was read; it will be shown again"
  _room_cache_inbox "$agent" "$sid" "$resp" || true
}

# The line `watch` ends on when it wakes an agent: the loop it is part of.
ROOM_WATCH_NEXT='Handle these (answer in the thread, or tell the user), then start `orgami room watch` again in the background (Bash, run_in_background) so the next one wakes you.'

# _room_watch — wait, for as long as --timeout, until the room holds something
# for this agent, print it as `inbox` does and exit. Meant to run as a
# background command: its exit is what brings the agent back to read it.
_room_watch() {
  ROOM_EXTRA_FLAGS="--timeout" ROOM_BOOL_FLAGS="" _room_args "$@"
  ((${#ROOM_POS[@]} == 0)) || die "room watch takes no argument — usage: orgami room --help"
  [[ $ROOM_DRY == false ]] || die "room watch only reads; it has no --dry-run"
  local secs=${ROOM_OPT[--timeout]:-$ROOM_WATCH_DEFAULT}
  [[ $secs =~ ^[0-9]+$ ]] && ((secs > 0)) || die "--timeout wants seconds, e.g. --timeout 7200"
  _room_load
  _room_need_url
  local agent sid seen enc lock pid end left t path max out code st n t0 err after back=2 failing="" resp=""
  agent=$(_room_agent) || exit 1
  sid=${agent#*/}
  seen=$(_room_seen "$agent")
  enc=$(_room_enc "$agent")

  # One watch per agent. A second would deliver the same events twice, and
  # each delivery is a turn of the agent's: the one already running wins.
  lock=$ROOM_CACHE/sessions/$sid.watch
  pid=$(cat "$lock" 2>/dev/null) || pid=""
  if [[ $pid =~ ^[0-9]+$ && $pid != "$$" ]] && kill -0 "$pid" 2>/dev/null &&
    [[ $(ps -p "$pid" -o args= 2>/dev/null) == *"room watch"* ]]; then
    echo "a watch is already running for $agent (pid $pid); it wakes you when something arrives"
    return 0
  fi
  printf '%s\n' "$$" >"$lock"
  out=$(mktemp)
  # shellcheck disable=SC2064 # the paths are fixed now; a later change of the variables must not move the cleanup
  trap "rm -f '$out'; [[ \$(cat '$lock' 2>/dev/null) == $$ ]] && rm -f '$lock'" EXIT

  end=$((SECONDS + secs))
  # First a plain read, so what is already waiting is delivered at once; then
  # long polls of at most 50 s, from the same seq.
  path="/api/inbox?agent=$enc&after=$seen" max=15
  while :; do
    left=$((end - SECONDS))
    ((left > 0)) || break
    t0=$SECONDS
    st=0
    code=$(room_curl "$DIR" "$ROOM_URL" GET "$path" "$max" "$out") || st=$?
    ((st != 3)) || die "this machine's token was issued by $(jq -r '.url // "another room"' "$DIR/room.json" 2>/dev/null), and the room is now $ROOM_URL — run: orgami room connect"
    ((st == 0)) || die "this machine is not connected to the room — make a token on the floor ($ROOM_URL, connect a machine), then: orgami room connect"
    case $code in
      2??)
        n=$(jq '[.events // [] | .[]? | select(type == "object")] | length' "$out" 2>/dev/null) || n=0
        if [[ $n =~ ^[0-9]+$ ]] && ((n > 0)); then
          resp=$(cat "$out")
          break
        fi
        [[ -z $failing ]] || log "the room answers again"
        failing="" back=2
        # A room that answers an empty wait at once, instead of holding it
        # open, must not turn this into a loop that asks without pause.
        [[ $path != /api/wait* ]] || ((SECONDS - t0 >= 2)) || _room_nap 5 "$end"
        t=$((left < ROOM_WAIT_MAX ? left : ROOM_WAIT_MAX))
        path="/api/wait?agent=$enc&after=$seen&timeout=$t" max=$((t + 10))
        ;;
      401 | 403)
        err=$(jq -r '.error? // empty | strings' "$out" 2>/dev/null | tr -d '\000-\037' | head -c 300) || err=""
        die "the room refused this machine's token${err:+ ($err)} — make a new one on the floor ($ROOM_URL), then: orgami room connect"
        ;;
      000 | 429 | 5??)
        # Nothing to do but wait for the room: a network that dropped, a
        # Worker restarting, a rate limit. Backed off, and inside the timeout.
        [[ -n $failing ]] || log "the room answered ${code/#000/nothing} — trying again until the watch times out"
        failing=1
        after=""
        [[ $code != 429 ]] || after=$(jq -r '.retry_after? // empty | numbers | floor' "$out" 2>/dev/null) || after=""
        _room_nap "${after:-$back}" "$end"
        back=$((back * 2 > 60 ? 60 : back * 2))
        ;;
      *)
        err=$(jq -r '.error? // empty | strings' "$out" 2>/dev/null | tr -d '\000-\037' | head -c 300) || err=""
        die "the room answered $code${err:+: $err}"
        ;;
    esac
  done

  if [[ -n $resp ]]; then
    _room_show "$agent" "$sid" "$seen" false "$resp" "$ROOM_WATCH_NEXT"
  elif [[ $ROOM_FMT == json ]]; then
    jq -n --arg a "$agent" --argjson s "$seen" --argjson w "$secs" \
      '{agent: $a, seen_before: $s, seq: $s, events: [], timed_out: true,
        text: "nothing in the room for \($a) in \($w) s — start `orgami room watch` again in the background to keep listening"}'
  else
    echo "nothing in the room for $agent in $secs s — start \`orgami room watch\` again in the background to keep listening"
  fi
}

# _room_nap <secs> <end> — sleep, but never past <end> (a SECONDS value).
_room_nap() {
  local s=$1 left=$(($2 - SECONDS))
  ((s > left)) && s=$left
  ((s > 0)) && sleep "$s"
  return 0
}

_room_resolve() {
  ROOM_EXTRA_FLAGS="--link" ROOM_BOOL_FLAGS="" _room_args "$@"
  ((${#ROOM_POS[@]} == 2)) || die "resolve takes a thread and one quoted outcome — usage: orgami room resolve <thread> \"<outcome>\" [--link URL]..."
  local thread=${ROOM_POS[0]} outcome=${ROOM_POS[1]} links=${ROOM_OPT[--link]:-} l data
  _room_thread_ok "$thread"
  _room_text outcome "$outcome" one-line
  while IFS= read -r l; do
    [[ -z $l || $l =~ ^https://[^[:space:]]+$ ]] || die "--link wants an https URL (a pull request or a commit), got $l"
  done <<<"$links"
  _room_load
  _room_need_url
  _room_screen outcome "$outcome" || exit 1
  data=$(jq -nc --arg t "$thread" --arg o "$outcome" --arg l "$links" \
    '{thread: $t, outcome: $o} + (($l | split("\n") | map(select(. != ""))) as $ls | if $ls == [] then {} else {links: $ls} end)')
  _room_send thread.resolve "$data" "$ROOM_DRY" "$ROOM_FMT"
}

# --- deploy --------------------------------------------------------------------------------

# _room_worker_name — orgami-room-<company>, in the characters a Worker name
# allows (lowercase letters, digits, dashes; at most 63).
_room_worker_name() {
  local s
  s=$(printf '%s' "$COMPANY" | tr '[:upper:]' '[:lower:]' | tr -c 'a-z0-9-' '-' | sed -E 's/-+/-/g; s/^-|-$//g')
  [[ -n $s ]] || s=team
  s="orgami-room-$s"
  printf '%s\n' "${s:0:63}"
}

# _room_members <csv> — the logins let in, validated, comma-joined. With none
# given, the people the team file names and this machine's own login.
_room_members() {
  local csv=$1 m out=()
  if [[ -z $csv ]]; then
    csv=$(jq -r '[(.now.people // [])[]? | .login? | strings] + [(.now.me // empty | strings)] | unique | join(",")' "$DIR/config.json" 2>/dev/null) || csv=""
  fi
  IFS=',' read -ra parts <<<"$csv"
  for m in "${parts[@]}"; do
    m=${m#"${m%%[![:space:]]*}"}
    m=${m%"${m##*[![:space:]]}"}
    [[ -n $m ]] || continue
    valid_gh_name "$m" owner || die "--members: '$m' is not a GitHub login"
    out+=("$m")
  done
  ((${#out[@]})) || die "who gets into the room? name them: --members <login>,<login>"
  (IFS=,; printf '%s\n' "${out[*]}")
}

_room_deploy() {
  local name="" members="" client_id="" secret_file="" url_flag="" dry=false yes=false
  while (($#)); do
    case $1 in
      --name) need_arg "$1" $# "--name wants the room's name"; name=$2; shift 2 ;;
      --members) need_arg "$1" $# "--members wants logins, e.g. --members alice,bob"; members=$2; shift 2 ;;
      --client-id) need_arg "$1" $# "--client-id wants the GitHub OAuth app's client id"; client_id=$2; shift 2 ;;
      --client-secret-file) need_arg "$1" $# "--client-secret-file wants a file holding the client secret"; secret_file=$2; shift 2 ;;
      --url) need_arg "$1" $# "--url wants the room's URL"; url_flag=$2; shift 2 ;;
      --dry-run) dry=true; shift ;;
      --yes | -y) yes=true; shift ;;
      *) die "unknown argument: $1 — usage: orgami room --help" ;;
    esac
  done
  _room_load
  local src=${ORGAMI_ROOM_SRC:-$ROOT/room} worker app_page members_csv secret="" room_secret url out err st
  worker=$(_room_worker_name)
  name=${name:-$COMPANY}
  [[ $name =~ ^[[:print:]]{1,80}$ ]] || die "--name wants one printable line of at most 80 characters"
  members_csv=$(_room_members "$members") || exit 1
  [[ -z $url_flag ]] || room_url_ok "${url_flag%/}" || die "--url wants https://…, got $url_flag"
  url_flag=${url_flag%/}
  [[ -z $client_id || $client_id =~ ^[A-Za-z0-9._-]{4,100}$ ]] || die "--client-id does not look like a GitHub OAuth client id"
  if [[ -n $secret_file ]]; then
    [[ -r $secret_file ]] || die "cannot read $secret_file"
  fi
  if owner_is_user; then
    app_page=https://github.com/settings/applications/new
  else
    app_page=https://github.com/organizations/$ORG/settings/applications/new
  fi
  # ROOM_DEV:0 because a deployed room is never a development one: there a
  # header stands in for sign-in (docs/room.md, Identities).
  local -a deploy=(npx --yes wrangler deploy --name "$worker"
    --var "ROOM_NAME:$name" --var "ROOM_ORG:$ORG" --var "ROOM_MEMBERS:$members_csv" --var "ROOM_DEV:0")
  local -a put=(npx --yes wrangler secret put)
  # wrangler bundles room/ itself; only a room that imports npm packages needs
  # them installed first, into room/node_modules.
  local -a install=()
  [[ -f $src/package.json && ! -d $src/node_modules ]] && install=(npm install --no-audit --no-fund)

  if [[ $dry == true ]]; then
    [[ -d $src ]] || log "this checkout has no room/ yet — the commands are what would run from it"
    {
      echo "cd $src"
      ((${#install[@]} == 0)) || printf '%s\n' "${install[*]}"
      printf '%q ' "${deploy[@]}"
      echo
      echo "# then create a GitHub OAuth app at $app_page"
      echo "#   homepage: ${url_flag:-<the URL wrangler deploy prints>}"
      echo "#   callback: ${url_flag:-<that URL>}/auth/callback"
      echo "printf '%s' <32 random bytes, hex> | $(printf '%q ' "${put[@]}")ROOM_SECRET --name $worker"
      echo "printf '%s' ${client_id:-<client id>} | $(printf '%q ' "${put[@]}")GITHUB_CLIENT_ID --name $worker"
      echo "cat ${secret_file:-<client secret, typed>} | $(printf '%q ' "${put[@]}")GITHUB_CLIENT_SECRET --name $worker"
      echo "# writes .now.room.url = ${url_flag:-<that URL>} in $DIR/config.json"
    }
    return 0
  fi

  [[ -f $src/wrangler.jsonc || -f $src/wrangler.json || -f $src/wrangler.toml ]] ||
    die "this orgami has no room to deploy ($src) — run: orgami update"
  need npx "Node.js; wrangler runs through npx"
  # Every refusal that needs no network comes before the first wrangler call,
  # so a deploy that cannot finish never starts.
  if [[ ! -t 0 || ! -t 2 ]]; then
    [[ $yes == true ]] || die "this deploys a Worker to your Cloudflare account — rerun with --yes"
    [[ -n $client_id && -n $secret_file ]] ||
      die "with no terminal, pass the GitHub OAuth app as --client-id <id> --client-secret-file <file> (create it at $app_page)"
  fi
  {
    echo "room deploy for $COMPANY ($ORG)"
    echo "  worker   $worker, on the Cloudflare account wrangler is signed in to"
    echo "  name     $name"
    echo "  members  $members_csv"
    echo "  from     $src"
  } >&2
  if [[ $yes == false ]]; then
    local q="Deploy it?" ans
    if command -v gum >/dev/null 2>&1; then
      gum confirm --default=no "$q" || die "stopped — nothing was deployed"
    else
      read -rp "$q [y/N] " ans
      [[ $(printf '%s' "$ans" | tr '[:upper:]' '[:lower:]') == y* ]] || die "stopped — nothing was deployed"
    fi
  fi

  err=$(mktemp)
  st=0
  if ((${#install[@]})); then
    need npm "Node.js"
    (cd "$src" && "${install[@]}" </dev/null >/dev/null 2>"$err") || {
      log "$(tail -n 5 "$err")"
      rm -f "$err"
      die "npm install in $src failed — fix what it says, then rerun"
    }
  fi
  out=$(cd "$src" && "${deploy[@]}" </dev/null 2>"$err") || st=$?
  if ((st != 0)); then
    log "$(tail -n 5 "$err")"
    rm -f "$err"
    die "wrangler deploy failed — if it asked you to sign in: npx wrangler login, then rerun"
  fi
  url=$url_flag
  [[ -n $url ]] || url=$(grep -Eo 'https://[A-Za-z0-9.-]+\.workers\.dev' <<<"$out$(cat "$err")" | head -1) || url=""
  rm -f "$err"
  [[ -n $url ]] ||
    die "the Worker is deployed but wrangler printed no workers.dev URL — rerun with --url <the room's URL>"

  {
    echo
    echo "Now create the GitHub OAuth app people sign in with: $app_page"
    echo "  Application name            orgami room ($name)"
    echo "  Homepage URL                $url"
    echo "  Authorization callback URL  $url/auth/callback"
  } >&2
  if [[ -z $client_id ]]; then
    read -rp "Client ID: " client_id
    [[ $client_id =~ ^[A-Za-z0-9._-]{4,100}$ ]] || die "that does not look like a client id — rerun: orgami room deploy"
  fi
  if [[ -n $secret_file ]]; then
    IFS= read -r secret <"$secret_file" || [[ -n $secret ]] || die "$secret_file is empty"
  else
    read -rsp "Client secret: " secret
    echo >&2
  fi
  secret=${secret//[[:space:]]/}
  [[ -n $secret ]] || die "no client secret — rerun: orgami room deploy"
  room_secret=$(od -An -N32 -tx1 /dev/urandom | tr -d ' \n')
  [[ ${#room_secret} == 64 ]] || die "could not read 32 random bytes from /dev/urandom"

  # Secrets go to wrangler on its stdin, never as an argument.
  local key val
  for key in ROOM_SECRET GITHUB_CLIENT_ID GITHUB_CLIENT_SECRET; do
    case $key in
      ROOM_SECRET) val=$room_secret ;;
      GITHUB_CLIENT_ID) val=$client_id ;;
      GITHUB_CLIENT_SECRET) val=$secret ;;
    esac
    printf '%s' "$val" | (cd "$src" && "${put[@]}" "$key" --name "$worker") >/dev/null 2>&1 ||
      die "wrangler secret put $key failed — the Worker is deployed; rerun: orgami room deploy"
  done

  _room_set_url "$url"
  {
    echo
    echo "The room is up. Next:"
    echo "  1. open $url/ and sign in with GitHub"
    echo "  2. connect a machine there, and copy the token"
    echo "  3. orgami room connect"
    echo "Teammates get the URL from the team file: its \"room\" key is now set here."
  } >&2
  printf '%s\n' "$url"
}

# --- the board -------------------------------------------------------------------------------

# What the room's page shows in its tabs besides the floor: the work in flight
# (now), the map, the notes and the latest recap. Each kind is one POST of
# {kind, generated, data} to /api/board, and the room keeps the newest by
# `generated`. A kind with nothing to show is not sent at all.

# _room_board_now <out> — the view `orgami now --json` prints, from the cached
# reading. Never a new GitHub read: publishing is no reason to spend the rate
# limit, and the reading refreshes on its own schedule.
_room_board_now() {
  local out=$1
  [[ -f $DIR/cache/now/now.json ]] || return 1
  declare -F now_render >/dev/null || source "$ROOT/lib/now.sh"
  # A subshell: now_load and now_render die on a config they cannot read, and
  # that ends this kind, not the run.
  (
    export ORGAMI_COMPANY=$COMPANY
    now_load
    now_render json
  ) 2>/dev/null >"$out.view" || { rm -f "$out.view"; return 1; }
  jq -c '{kind: "now", generated: .header.generated, data: .}' "$out.view" >"$out" 2>/dev/null
  local st=$?
  rm -f "$out.view"
  return "$st"
}

# _room_board_map <out> — map/graph.json and map/repos.json as scan wrote them.
_room_board_map() {
  local out=$1 g=$DIR/map/graph.json r=$DIR/map/repos.json
  json_test '(.nodes | type) == "array" and (.edges | type) == "array"' "$g" 2>/dev/null || return 1
  json_test 'type == "array"' "$r" 2>/dev/null || r=""
  jq -c -n --slurpfile g "$g" --slurpfile r "${r:-/dev/null}" \
    '{kind: "map", generated: ($g[0].generated // null), data: {graph: $g[0], repos: ($r[0] // [])}}' >"$out"
}

# _room_board_notes <out> — the published notes ($DIR/notes, never the drafts
# under notes/draft), newest first, at most ROOM_BOARD_NOTES. Each passes the
# same screen as anything said in the room; one that fails is left out and
# named on stderr, and the rest still go.
_room_board_notes() {
  local out=$1 kept json text n=0 left=0
  compgen -G "$DIR/notes/*.md" >/dev/null 2>&1 || return 1
  declare -F notes_index >/dev/null || source "$ROOT/lib/notes.sh"
  kept=$(mktemp)
  # Each note as its JSON then its screen text, NUL after each: a body holds
  # newlines, and the screen reads it as the room would show it.
  while IFS= read -r -d '' json && IFS= read -r -d '' text; do
    ((n < ROOM_BOARD_NOTES)) || break
    if _room_screen note "$text" 2>/dev/null; then
      printf '%s\n' "$json" >>"$kept"
      n=$((n + 1))
    else
      log "board: note $(jq -r '.id' <<<"$json" | tr -cd 'A-Za-z0-9._-' | head -c 80) left out — it did not pass the credential screen"
      left=$((left + 1))
    fi
  done < <(notes_index 2>/dev/null | jq -j -L "$ROOT/lib" 'include "board";
    .[] | board_note | (tojson + "\u0000" + board_note_text + "\u0000")')
  ((n > 0)) || { rm -f "$kept"; return 1; }
  jq -c -s --arg at "$(date -u +%FT%TZ)" \
    '{kind: "notes", generated: ((.[0].date | select(. != "")) // $at), data: {notes: .}}' "$kept" >"$out"
  rm -f "$kept"
}

# _room_board_report_url <week> — the published copy's URL on GitHub, from
# docs_repo and docs_path. Only once publish has put the file in the docs
# checkout: a link to a recap not yet pushed would open on a 404.
_room_board_report_url() {
  local week=$1 repo path slug
  repo=$(cfg docs_repo)
  path=$(cfg docs_path orgami)
  path=${path#./}
  path=${path%/}
  [[ $path == . ]] && path=""
  [[ -f $DIR/cache/docs/${path:+$path/}reports/$week.md ]] || return 1
  [[ $repo =~ ^(git@github\.com:|ssh://git@github\.com/|https://github\.com/)([A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+)/?$ ]] || return 1
  slug=${BASH_REMATCH[2]%.git}
  # HEAD: GitHub resolves it to the default branch, whatever that is called.
  printf 'https://github.com/%s/blob/HEAD/%sreports/%s.md\n' "$slug" "${path:+$path/}" "$week"
}

# _room_board_report <out> — the latest weekly recap in $DIR/reports.
_room_board_report() {
  local out=$1 latest week url at
  latest=$(find "$DIR/reports" -maxdepth 1 -name '*.md' 2>/dev/null | LC_ALL=C sort | tail -1)
  [[ -n $latest && -s $latest ]] || return 1
  week=$(basename "$latest" .md)
  url=$(_room_board_report_url "$week") || url=""
  at=$(jq -rn --argjson t "$(file_mtime "$latest")" '$t | todate')
  jq -c -n --rawfile md "$latest" --arg w "$week" --arg u "$url" --arg at "$at" \
    '{kind: "report", generated: $at,
      data: {week: $w, markdown: $md, url: (if $u == "" then null else $u end)}}' >"$out"
}

# _room_board_fit <file> — cut the payload until it is within ROOM_BOARD_MAX,
# one cut at a time and least valuable first, and say what was cut. Status 1
# when even the cuts leave it over: that kind is not sent this time.
_room_board_fit() {
  local f=$1 kind size was round=0 prog what n0 n1 cuts=()
  size=$(wc -c <"$f" | tr -d ' ')
  ((size > ROOM_BOARD_MAX)) || return 0
  was=$size
  kind=$(jq -r '.kind' "$f")
  n0=$(jq -r '.data.notes? // [] | length' "$f")
  while ((size > ROOM_BOARD_MAX)); do
    round=$((round + 1))
    case $kind/$round in
      */1) prog=board_unquote what="quoted pull request descriptions" ;;
      map/2) prog='.data.repos = []' what="the repository profiles" ;;
      notes/*) prog=board_fewer_notes what="older notes" ;;
      report/*) prog=board_shorter_report what="the end of the recap" ;;
      *) prog="" ;;
    esac
    if [[ -z $prog ]] || ((round > 40)); then
      log "board: $kind is $size bytes even cut, over the room's $ROOM_BOARD_MAX — not sent"
      return 1
    fi
    jq -c -L "$ROOT/lib" "include \"board\"; $prog" "$f" >"$f.cut" && mv "$f.cut" "$f" || { rm -f "$f.cut"; return 1; }
    [[ " ${cuts[*]-} " == *" $what "* ]] || cuts+=("$what")
    size=$(wc -c <"$f" | tr -d ' ')
    [[ $kind != notes ]] || (($(jq '.data.notes | length' "$f") > 0)) || { log "board: notes do not fit even one at a time — not sent"; return 1; }
  done
  if [[ $kind == notes ]]; then
    n1=$(jq '.data.notes | length' "$f")
    log "board: notes were $was bytes, over the room's $ROOM_BOARD_MAX — sending the newest $n1 of $n0"
  else
    what=$(printf '%s, ' "${cuts[@]}")
    log "board: $kind was $was bytes, over the room's $ROOM_BOARD_MAX — sending it without ${what%, }"
  fi
  return 0
}

# _room_board_post <kind> <file> — one POST. Prints how it went; whatever the
# room answers, the caller carries on with the next kind.
_room_board_post() {
  local kind=$1 f=$2 out code err st=0
  out=$(mktemp)
  code=$(room_curl "$DIR" "$ROOM_URL" POST /api/board 20 "$out" "$f") || st=$?
  err=$(jq -r '.error? // empty | strings' "$out" 2>/dev/null | tr -d '\000-\037' | head -c 300) || err=""
  if ((st == 3)); then
    log "board: $kind not sent — this machine's token was issued by another room; run: orgami room connect"
  elif ((st != 0)); then
    log "board: $kind not sent — this machine is not connected to the room; run: orgami room connect"
  elif [[ $code == 2?? ]]; then
    if jq -e '.stored == false' "$out" >/dev/null 2>&1; then
      printf '%s: kept — the room holds a newer one\n' "$kind"
    else
      printf '%s: stored\n' "$kind"
    fi
    rm -f "$out"
    return 0
  elif [[ $code == 000 ]]; then
    log "board: $kind not sent — the room at $ROOM_URL did not answer"
  else
    log "board: $kind refused by the room ($code)${err:+: $err}"
  fi
  rm -f "$out"
  return 1
}

_room_board() {
  local dry=false quiet=false kind="" k f
  local -a wanted=()
  while (($#)); do
    case $1 in
      --dry-run) dry=true; shift ;;
      --quiet) quiet=true; shift ;;
      now | map | notes | report | all)
        [[ -z $kind ]] || die "one kind at a time, or all — usage: orgami room board [now|map|notes|report|all]"
        kind=$1; shift ;;
      *) die "unknown board argument: $1 — usage: orgami room board [now|map|notes|report|all] [--dry-run] [--quiet]" ;;
    esac
  done
  kind=${kind:-all}
  _room_load
  if [[ $dry == false ]]; then
    _room_need_url
    room_has_credential "$DIR" ||
      die "this machine is not connected to the room — make a token on the floor ($ROOM_URL, connect a machine), then: orgami room connect"
    # The session-start hook sends the whole board when this is old; a full
    # post by hand counts the same.
    [[ $kind != all ]] || now_epoch >"$ROOM_CACHE/board-at" 2>/dev/null || true
  fi
  if [[ $kind == all ]]; then wanted=(now map notes report); else wanted=("$kind"); fi
  for k in "${wanted[@]}"; do
    f=$(mktemp)
    if ! "_room_board_$k" "$f" || ! jq -e 'type == "object" and (.generated | type) == "string"' "$f" >/dev/null 2>&1; then
      # Nothing to show is not news: the tab stays as it was.
      rm -f "$f" "$f.view"
      continue
    fi
    if _room_board_fit "$f"; then
      if [[ $dry == true ]]; then
        cat "$f"
      elif [[ $quiet == true ]]; then
        _room_board_post "$k" "$f" >/dev/null || true
      else
        _room_board_post "$k" "$f" || true
      fi
    fi
    rm -f "$f"
  done
  return 0
}

# --- the hooks' background half ----------------------------------------------------------------

# _room_post_quiet <agent> <kind> <data json> — one event, for the background
# poster: a failure is logged to the worker log, never fatal, never retried
# (the next hook sends the current state anyway).
_room_post_quiet() {
  local agent=$1 kind=$2 data=$3 f out code st=0
  f=$(mktemp)
  out=$(mktemp)
  jq -n --arg k "$kind" --arg a "$agent" --arg m "$(_room_machine)" --argjson d "$data" \
    '{kind: $k, agent: {id: $a, machine: $m}, data: $d}' >"$f"
  code=$(room_curl "$DIR" "$ROOM_URL" POST /api/events 10 "$out" "$f") || st=$?
  rm -f "$f" "$out"
  if ((st != 0)) || [[ $code != 2?? ]]; then
    log "$(date -u +%FT%TZ) $kind not sent (${code:-no credential})"
    return 1
  fi
  return 0
}

# _room_hook_files <agent> <sid> <top> <repo> <branch> — the whole current set.
_room_hook_files() {
  local agent=$1 sid=$2 top=$3 repo=$4 branch=$5 paths
  rm -f "$ROOM_CACHE/sessions/$sid.pending"
  now_epoch >"$ROOM_CACHE/sessions/$sid.files-at"
  paths=$(room_files "$top" "$ROOM_CACHE/sessions/$sid.wrote") || return 0
  _room_post_quiet "$agent" files "$(jq -nc --arg r "$repo" --arg b "$branch" --argjson p "$paths" \
    '{repo: $r, branch: $b, paths: $p}')"
}

# _room_hook_text_ok <text> — the screen, quietly: a hook never prints.
_room_hook_text_ok() { _room_screen text "$1" 2>/dev/null; }

_room_hook_commit() {
  local agent=$1 sid=$2 dir=$3 repo=$4 branch=$5 line sha ct subject paths
  line=$(git -C "$dir" log -1 --format='%H%x09%ct%x09%s' 2>/dev/null) || return 0
  IFS=$'\t' read -r sha ct subject <<<"$line"
  [[ $sha =~ ^[0-9a-f]{40}$ ]] || return 0
  # PostToolUse fires for a commit that failed too, and HEAD is then an older
  # commit: only one made in the last five minutes, and not sent before, is news.
  (($(now_epoch) - ct < 300)) || return 0
  [[ $(cat "$ROOM_CACHE/sessions/$sid.commit" 2>/dev/null) != "$sha" ]] || return 0
  _room_hook_text_ok "$subject" || { log "commit $sha not sent: its subject did not pass the screen"; return 0; }
  paths=$(room_content_paths "$dir" diff-tree --root --no-commit-id -r "$sha" |
    jq -c --argjson max "$ROOM_PATHS_MAX" '.[:$max]') || paths='[]'
  [[ -n $paths ]] || paths='[]'
  _room_post_quiet "$agent" commit "$(jq -nc --arg r "$repo" --arg b "$branch" --arg s "$sha" --arg j "$subject" \
    --argjson p "$paths" '{repo: $r, branch: $b, sha: $s, subject: $j, paths: $p}')" &&
    printf '%s\n' "$sha" >"$ROOM_CACHE/sessions/$sid.commit"
}

_room_hook_push() {
  local agent=$1 sid=$2 dir=$3 repo=$4 branch=$5 head up
  head=$(git -C "$dir" rev-parse HEAD 2>/dev/null) || return 0
  up=$(git -C "$dir" rev-parse '@{u}' 2>/dev/null) || return 0
  # A push that failed leaves the upstream behind HEAD.
  [[ $head == "$up" ]] || return 0
  [[ $(cat "$ROOM_CACHE/sessions/$sid.push" 2>/dev/null) != "$head" ]] || return 0
  _room_post_quiet "$agent" push "$(jq -nc --arg r "$repo" --arg b "$branch" --arg s "$head" '{repo: $r, branch: $b, sha: $s}')" &&
    printf '%s\n' "$head" >"$ROOM_CACHE/sessions/$sid.push"
}

_room_hook_pr() {
  local agent=$1 dir=$2 repo=$3 input=$4 url number view title draft
  url=$(jq -r '(.tool_response | if type == "object" then (.stdout // .output // "") else tostring end) // ""' <<<"$input" 2>/dev/null |
    grep -Eo 'https://github\.com/[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+/pull/[0-9]+' | tail -1) || url=""
  [[ -n $url ]] || return 0
  number=${url##*/}
  title="" draft=false
  if command -v gh >/dev/null 2>&1 &&
    view=$(cd "$dir" && run_with_timeout 15 gh pr view "$url" --json title,isDraft </dev/null 2>/dev/null); then
    title=$(jq -r '.title // ""' <<<"$view")
    draft=$(jq -r '.isDraft // false' <<<"$view")
  else
    # gh unreachable: what the command itself said.
    draft=$(jq -r '.tool_input.command // "" | test("(^|\\s)(--draft|-d)(\\s|$)")' <<<"$input" 2>/dev/null) || draft=false
  fi
  [[ $draft == true ]] || draft=false
  [[ -z $title ]] || _room_hook_text_ok "$title" || { log "pull request $url not sent: its title did not pass the screen"; return 0; }
  _room_post_quiet "$agent" pr "$(jq -nc --arg r "$repo" --argjson n "$number" --arg u "$url" --arg t "$title" \
    --argjson d "$draft" '{repo: $r, number: $n, url: $u, title: $t, draft: $d}')"
}

# _room_hook_refresh <agent> <sid> — what concerns this agent now, into the
# cache the edit hook reads. Bounded, and silent when it fails.
_room_hook_refresh() {
  local agent=$1 sid=$2 out code enc seen st=0
  enc=$(_room_enc "$agent")
  seen=$(_room_seen "$agent")
  out=$(mktemp)
  code=$(room_curl "$DIR" "$ROOM_URL" GET "/api/inbox?agent=$enc&after=$seen" 5 "$out") || st=$?
  if ((st == 0)) && [[ $code == 2?? ]] && jq -e 'type == "object"' "$out" >/dev/null 2>&1; then
    _room_cache_inbox "$agent" "$sid" "$(cat "$out")" || true
  fi
  rm -f "$out"
}

# _room_hook_worker <event> <input file> [kinds] [top] — the half of every hook
# that talks to the room, started detached by hooks/room-hook.sh so no session
# waits for it. ORGAMI_COMPANY names the company the hook picked, and <top>
# the checkout the call works in, which the hook alone can tell from the cwd
# (room_work_dir); without it, the cwd's.
_room_hook_worker() {
  local event=$1 in=$2 kinds=${3:-} top=${4:-} input session sid cwd slug repo branch agent login k
  input=$(cat "$in" 2>/dev/null) || input=""
  rm -f "$in"
  [[ -n $input ]] || return 0
  _room_load
  [[ -n $ROOM_URL ]] && room_url_ok "$ROOM_URL" || return 0
  session=$(jq -r '.session_id // empty | strings' <<<"$input")
  sid=$(room_sid "$session") || return 0
  cwd=$(jq -r '.cwd // empty | strings' <<<"$input")
  [[ -d $cwd ]] || return 0
  [[ -n $top && -d $top ]] || top=$(git -C "$cwd" rev-parse --show-toplevel 2>/dev/null) || return 0
  slug=$(room_slug "$top") || return 0
  repo=${slug#*/}
  branch=$(git -C "$top" symbolic-ref -q --short HEAD 2>/dev/null) || branch=""
  login=$(_room_me 2>/dev/null) || return 0
  agent=$login/$sid

  case $event in
    SessionStart)
      _room_post_quiet "$agent" session.start "$(jq -nc --arg r "$repo" --arg b "$branch" --arg c "$(basename "$cwd")" \
        '{repo: $r, branch: $b, cwd: $c}')" || true
      ;;
    files)
      _room_hook_files "$agent" "$sid" "$top" "$repo" "$branch" || true
      ;;
    bash)
      for k in $kinds; do
        case $k in
          commit) _room_hook_commit "$agent" "$sid" "$top" "$repo" "$branch" || true ;;
          push) _room_hook_push "$agent" "$sid" "$top" "$repo" "$branch" || true ;;
          pr) _room_hook_pr "$agent" "$top" "$repo" "$input" || true ;;
        esac
      done
      # A commit moves files out of the diff: the set changed with it.
      [[ " $kinds " != *" commit "* ]] || _room_hook_files "$agent" "$sid" "$top" "$repo" "$branch" || true
      ;;
    Stop | SessionEnd)
      # The last save inside the debounce window is sent here, so it is never lost.
      if [[ -f $ROOM_CACHE/sessions/$sid.pending ]]; then
        _room_hook_files "$agent" "$sid" "$top" "$repo" "$branch" || true
      fi
      if [[ $event == Stop ]]; then
        _room_post_quiet "$agent" status '{"state": "idle"}' || true
      else
        _room_post_quiet "$agent" session.end '{}' || true
        rm -f "$ROOM_CACHE/sessions/$sid".* "$ROOM_CACHE/inbox-$sid.json" "$ROOM_CACHE/hints/$sid".*
        return 0
      fi
      ;;
    *) return 0 ;;
  esac
  _room_hook_refresh "$agent" "$sid"
}

# --- dispatch --------------------------------------------------------------------------------

cmd_room() {
  local sub=${1:-}
  [[ $# -gt 0 ]] && shift
  case $sub in
    "" | -h | --help | help) printf 'usage: %s\n' "$ROOM_USAGE" ;;
    deploy) _room_deploy "$@" ;;
    connect) _room_connect "$@" ;;
    open | status | intent | set | say | ask | inbox | watch | resolve | board) "_room_$sub" "$@" ;;
    _hook) _room_hook_worker "$@" ;;
    *) die "unknown room command: $sub — usage: orgami room --help" ;;
  esac
}
