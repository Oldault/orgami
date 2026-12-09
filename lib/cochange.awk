# Co-change over a trunk's commit log, in one pass. Run as
#   awk -F '\t' -v inputs=<file> -f cochange.awk <inputs file> <log tsv>
# The inputs file holds repo-relative paths, one per line. The log holds
# `sha \t email \t epoch \t path`, newest first, one commit's lines together.
#
# S is the set of commits touching a directory of an input path: anything under
# it, at any depth. A top-level file has no directory to stand for, so it stands
# for itself; otherwise every commit in the repo would be in S. For every other
# file seen in S it counts the commits, the distinct author emails and the
# newest sample shas, and keeps a file only past all three thresholds: a file
# one person always edits alongside is that person's habit, not a shared file.
#
# Output, tab-separated: one `S \t <|S|>` line, then per kept file
# `F \t commits \t authors \t sha,sha,sha \t path`. Plain POSIX awk: no gawk
# extensions, so the BSD awk on macOS runs it too.

BEGIN {
  FS = "\t"
  if (min_commits == "") min_commits = 5
  if (min_share == "") min_share = 0.20
  if (min_authors == "") min_authors = 3
  if (samples == "") samples = 3
  ndirs = 0
  touching = 0
  cur = ""
  ncur = 0
}

FILENAME == inputs {
  p = $0
  sub(/^\.\//, "", p)
  sub(/\/+$/, "", p)
  if (p == "") next
  input[p] = 1
  d = p
  if (sub(/\/[^\/]*$/, "", d)) {
    if (!(d in isdir)) { isdir[d] = 1; dirs[++ndirs] = d "/" }
  } else {
    top[p] = 1
  }
  next
}

$1 != cur {
  flush()
  cur = $1
  email = $2
  ncur = 0
}

{ paths[++ncur] = $4 }

END {
  flush()
  print "S\t" touching
  for (f in count) {
    if (count[f] < min_commits) continue
    if (touching == 0 || count[f] / touching < min_share) continue
    if (nauth[f] < min_authors) continue
    print "F\t" count[f] "\t" nauth[f] "\t" sample[f] "\t" f
  }
}

function hits(path,    i) {
  if (path in top) return 1
  for (i = 1; i <= ndirs; i++)
    if (substr(path, 1, length(dirs[i])) == dirs[i]) return 1
  return 0
}

function flush(    i, f, in_s) {
  if (ncur == 0) return
  in_s = 0
  for (i = 1; i <= ncur && !in_s; i++) if (hits(paths[i])) in_s = 1
  if (!in_s) return
  touching++
  for (i = 1; i <= ncur; i++) {
    f = paths[i]
    if (f in input) continue
    count[f]++
    if (!((f, email) in seen)) { seen[f, email] = 1; nauth[f]++ }
    # The log is newest first, so the first shas seen are the newest.
    if (nsample[f] < samples) {
      sample[f] = (nsample[f] ? sample[f] "," : "") cur
      nsample[f]++
    }
  }
}
