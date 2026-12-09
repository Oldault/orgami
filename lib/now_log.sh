# shellcheck shell=bash
# The commit log of a trunk, kept in the cache for co-change and hot files
# (design §3.4, §4.6). Only the refresh builds or extends it, only from a local
# checkout's `origin/<trunk>` as last fetched: nothing here fetches, and
# now_cochange never writes.
#
# cache/now/log-<repo>-<trunk>.tsv   sha \t author email \t epoch \t path, newest first
# cache/now/log-<repo>-<trunk>.meta.json  {trunk, head, oldest_epoch, newest_epoch, commits}
# cache/now/hot-<repo>-<trunk>.json  [{path, authors, commits, share}]

# now_log_file <cachedir> <repo> <trunk> <tsv|meta|hot> — the cache path. A
# trunk such as `release/2` holds a slash, which would make a directory out of
# a file name, so it is spelled %2F in the name.
now_log_file() {
  local dir=$1 repo=$2 trunk=${3//\//%2F} kind=$4
  case $kind in
    tsv) echo "$dir/log-$repo-$trunk.tsv" ;;
    meta) echo "$dir/log-$repo-$trunk.meta.json" ;;
    hot) echo "$dir/hot-$repo-$trunk.json" ;;
  esac
}

# _now_log_read <checkout> <out> <cutoff> <max> [range] — git log turned into
# TSV lines. Merges are left out: a merge re-lists every file of the branch it
# brings in, which would make every file look changed with every other. A path
# git still quotes with core.quotepath=off holds a tab, a newline, a quote or a
# backslash; it cannot sit in a tab-separated line, so it is dropped.
_now_log_read() {
  local checkout=$1 out=$2 cutoff=$3 max=$4 range=$5 raw
  # Beside <out>, under the .log. prefix now_log_update sweeps: the raw log
  # holds every author's email, and a deadline kill leaves it behind.
  raw=$(mktemp "$(dirname "$out")/.log.XXXXXX")
  if ! run_with_timeout 60 git -C "$checkout" -c core.quotepath=off log --no-merges \
    --name-only --format='C%x09%H%x09%aE%x09%ct' --since="@$cutoff" -n "$max" \
    "$range" -- >"$raw" 2>/dev/null; then
    rm -f "$raw"
    return 1
  fi
  awk -F '\t' '
    /^C\t/ && NF == 4 { sha = $2; email = $3; epoch = $4; next }
    $0 == "" || sha == "" { next }
    /^"/ { next }
    { print sha "\t" email "\t" epoch "\t" $0 }
  ' "$raw" >"$out"
  rm -f "$raw"
}

# now_log_update <checkout> <repo> <trunk> <cachedir> — build or extend the log
# of origin/<trunk>, then the hot set. Status 1 (with a log line) when git
# fails, for the caller to collect; one repo's failure is not the run's.
now_log_update() {
  local checkout=$1 repo=$2 trunk=$3 dir=$4
  local tsv meta hot head old now cutoff max days new tmp
  tsv=$(now_log_file "$dir" "$repo" "$trunk" tsv)
  meta=$(now_log_file "$dir" "$repo" "$trunk" meta)
  hot=$(now_log_file "$dir" "$repo" "$trunk" hot)

  head=$(git -C "$checkout" rev-parse --verify -q "refs/remotes/origin/$trunk^{commit}" 2>/dev/null) || {
    log "$repo: no origin/$trunk in $checkout, commit log skipped"
    return 0
  }

  # The refresh's deadline kills this mid-build on a large repository, and a
  # killed shell runs no cleanup: scratch left by an earlier run goes here.
  # An hour is far past any live build, which the same deadline bounds.
  [[ ! -d $dir ]] || find "$dir" -maxdepth 1 -type f -name '.log.*' -mmin +60 -exec rm -f {} + 2>/dev/null || true
  old=""
  if [[ -s $meta && -f $tsv ]]; then
    old=$(jq -r '.head // empty' "$meta" 2>/dev/null) || old=""
  fi
  [[ -n $old && $old == "$head" && -f $hot ]] && return 0

  (umask 077 && mkdir -p "$dir")
  now=$(now_epoch)
  days=${NOW_LOG_MAX_DAYS:-90}
  max=${NOW_LOG_MAX_COMMITS:-4000}
  cutoff=$((now - days * 86400))

  new=$(mktemp "$dir/.log.XXXXXX")
  tmp=$(mktemp "$dir/.log.XXXXXX")
  # Old head still in the new history: only what came since is read, and put
  # in front of what is kept. Anything else (a reset or rewritten trunk, an old
  # head git no longer has) is a rebuild.
  if [[ -n $old && $old != "$head" ]] &&
    git -C "$checkout" merge-base --is-ancestor "$old" "$head" 2>/dev/null; then
    if ! _now_log_read "$checkout" "$new" "$cutoff" "$max" "$old..$head"; then
      rm -f "$new" "$tmp"
      log "$repo: git log $old..origin/$trunk failed or timed out in $checkout"
      return 1
    fi
    cat "$new" "$tsv" | _now_log_bound "$cutoff" "$max" >"$tmp"
  elif [[ -n $old && $old == "$head" ]]; then
    _now_log_bound "$cutoff" "$max" <"$tsv" >"$tmp"
  else
    if ! _now_log_read "$checkout" "$new" "$cutoff" "$max" "$head"; then
      rm -f "$new" "$tmp"
      log "$repo: git log origin/$trunk failed or timed out in $checkout"
      return 1
    fi
    _now_log_bound "$cutoff" "$max" <"$new" >"$tmp"
  fi
  rm -f "$new"
  chmod 600 "$tmp"
  mv "$tmp" "$tsv"

  tmp=$(mktemp "$dir/.log.XXXXXX")
  awk -F '\t' '
    $1 != last { n++; last = $1 }
    NR == 1 || $3 < lo { lo = $3 }
    NR == 1 || $3 > hi { hi = $3 }
    END { print n + 0 "\t" lo "\t" hi }
  ' "$tsv" | jq -R --arg trunk "$trunk" --arg head "$head" '
    split("\t") as [$n, $lo, $hi]
    | {trunk: $trunk, head: $head,
       oldest_epoch: (if $lo == "" then null else ($lo | tonumber) end),
       newest_epoch: (if $hi == "" then null else ($hi | tonumber) end),
       commits: ($n | tonumber)}
  ' >"$tmp"
  chmod 600 "$tmp"
  mv "$tmp" "$meta"

  # Hot: a file touched in the last 30 days by at least 5 people and in at
  # least 3% of the commits. Such a file is a registry everyone appends to; two
  # pieces of work both touching it says nothing about them being related.
  tmp=$(mktemp "$dir/.log.XXXXXX")
  awk -F '\t' -v since=$((now - 30 * 86400)) '
    $3 < since { next }
    $1 != last { total++; last = $1 }
    { count[$4]++ }
    !(($4, $2) in seen) { seen[$4, $2] = 1; authors[$4]++ }
    END {
      for (p in count)
        if (authors[p] >= 5 && count[p] >= 0.03 * total)
          print count[p] "\t" authors[p] "\t" total "\t" p
    }
  ' "$tsv" | jq -R -s '
    [split("\n")[] | select(. != "") | split("\t")
     | {path: .[3:] | join("\t"), authors: (.[1] | tonumber), commits: (.[0] | tonumber),
        share: (((.[0] | tonumber) / (.[2] | tonumber) * 1000 + 0.5 | floor) / 1000)}]
    | sort_by(-.commits, .path)
  ' >"$tmp"
  chmod 600 "$tmp"
  mv "$tmp" "$hot"
}

# _now_log_bound <cutoff> <max> — no line older than the cutoff, and only the
# newest <max> commits. A commit's lines sit together, so a change of sha is a
# new commit. It reads to the end rather than exit at the cap: it is fed by a
# pipe, and quitting early would kill the writer with SIGPIPE, which pipefail
# turns into a failed refresh once the kept log outgrows the pipe buffer.
_now_log_bound() {
  awk -F '\t' -v cutoff="$1" -v max="$2" '
    $3 < cutoff || n > max { next }
    $1 != last { n++; last = $1 }
    n <= max { print }
  '
}

# now_cochange <cachedir> <repo> <trunk> — the files usually changed with the
# paths on stdin (one per line), from the cached log. Never builds or extends
# it: with no log it prints {"missing": true} and the caller says so.
# Thresholds: NOW_COCHANGE_MIN_COMMITS, _MIN_SHARE, _MIN_AUTHORS, _SAMPLES.
now_cochange() {
  local dir=$1 repo=$2 trunk=$3 tsv meta inputs span
  tsv=$(now_log_file "$dir" "$repo" "$trunk" tsv)
  meta=$(now_log_file "$dir" "$repo" "$trunk" meta)
  if [[ ! -f $tsv ]]; then
    cat >/dev/null
    jq -n '{missing: true}'
    return 0
  fi
  inputs=$(mktemp)
  cat >"$inputs"
  if [[ -s $meta ]]; then
    span=$(jq -c --arg trunk "$trunk" \
      '{commits: (.commits // 0), oldest_epoch, trunk: (.trunk // $trunk)}' "$meta" 2>/dev/null) || span=""
  fi
  [[ -n ${span-} ]] || span=$(jq -nc --arg trunk "$trunk" '{commits: null, oldest_epoch: null, trunk: $trunk}')
  awk -F '\t' -v inputs="$inputs" \
    -v min_commits="${NOW_COCHANGE_MIN_COMMITS:-5}" \
    -v min_share="${NOW_COCHANGE_MIN_SHARE:-0.20}" \
    -v min_authors="${NOW_COCHANGE_MIN_AUTHORS:-3}" \
    -v samples="${NOW_COCHANGE_SAMPLES:-3}" \
    -f "$ROOT/lib/cochange.awk" "$inputs" "$tsv" |
    jq -R -s --argjson span "$span" '
      [split("\n")[] | select(. != "") | split("\t")] as $rows
      | (([$rows[] | select(.[0] == "S")][0][1] // "0") | tonumber) as $s
      | {span: $span, touching: $s,
         files: ([$rows[] | select(.[0] == "F")
                  | {path: .[4:] | join("\t"), commits: (.[1] | tonumber),
                     share: (((.[1] | tonumber) / $s * 100 + 0.5 | floor) / 100),
                     authors: (.[2] | tonumber),
                     samples: (.[3] | split(",") | map(select(. != "")))}]
                 | sort_by(-.commits, .path) | .[:15])}
    '
  rm -f "$inputs"
}
