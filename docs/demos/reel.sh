#!/usr/bin/env bash
# Cut the landing-page reel from the recorded takes.
#
#   WEB_CLICK=11.9 docs/demos/reel.sh   # writes docs/demos/reel.mp4 and reel-still.png
#
# WEB_CLICK is when web-evidence.mp4 clicks the evidence link (its recorder
# prints the shot list); the caption changes there.
#
# Inputs, each reproducible from the file beside it:
#   agent-qa.mp4       agent-qa.tape        a cross-repo question, answered from the map
#   web-evidence.mp4   web-evidence.mjs     the map page, then the cited line on GitHub
#   agent-memory.mp4   agent-memory.tape    a note written once, used by the next session
#   cards/*.png        cards.mjs            title, end card and captions
#
# The cuts only remove time: the launch, most of the thinking spinner, a pause.
# Nothing a model wrote is trimmed or re-ordered — a cut lands on either side
# of the answer, never inside it — so the reel shows what the session said.
set -euo pipefail
cd "$(dirname "$0")"
: "${WEB_CLICK:?set WEB_CLICK to when web-evidence.mp4 clicks the link — see above}"

tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT

# One encoder setting for every intermediate, so the final xfade sees matching
# streams. 25 fps CFR because xfade refuses variable-rate input.
enc=(-c:v libx264 -crf 18 -preset medium -pix_fmt yuv420p -r 25 -an)
norm="fps=25,format=yuv420p,setsar=1"

# card <png> <seconds> <out>
card() {
  ffmpeg -v error -y -loop 1 -t "$2" -i "$1" -vf "$norm" "${enc[@]}" "$3"
}

# cut <in> <out> <from-to[@speed]>... — keeps the listed spans of one take,
# hard-cut together. Same framing on both sides of each cut, so no transition
# is needed. @2 plays a span twice as fast: used only on a prompt being typed,
# whose speed is the tape's TypingSpeed to begin with, never on output.
cut() {
  local in=$1 out=$2; shift 2
  local f="" n=0 span speed
  for span in "$@"; do
    speed=1
    [[ $span == *@* ]] && { speed=${span#*@}; span=${span%@*}; }
    f+="[0:v]trim=${span%-*}:${span#*-},setpts=(PTS-STARTPTS)/$speed,${norm}[p$n];"
    n=$((n + 1))
  done
  local i cat=""
  for ((i = 0; i < n; i++)); do cat+="[p$i]"; done
  ffmpeg -v error -y -i "$in" -filter_complex "${f}${cat}concat=n=$n:v=1:a=0[v]" -map "[v]" "${enc[@]}" "$out"
}

# caption <in> <out> <png> <from> <to> [<png> <from> <to>]... — lays each
# caption over the span it describes, with a short fade so it does not blink.
caption() {
  local in=$1 out=$2; shift 2
  local inputs=(-i "$in") f="" last="0:v" n=1
  while (($#)); do
    inputs+=(-loop 1 -i "$1")
    f+="[$n:v]format=rgba,fade=in:st=$2:d=0.25:alpha=1,fade=out:st=$(bc <<<"$3 - 0.25"):d=0.25:alpha=1[c$n];"
    f+="[$last][c$n]overlay=0:0:enable='between(t,$2,$3)':shortest=1[o$n];"
    last="o$n"; n=$((n + 1)); shift 3
  done
  ffmpeg -v error -y "${inputs[@]}" -filter_complex "${f%;}" -map "[$last]" "${enc[@]}" "$out"
}

# mark <in> <out> <x> <y> <w> <h> <from> <to> — boxes the one line of an
# answer the scene is about, so the eye lands on it in a paragraph it has ten
# seconds to read. The box is drawn around the model's words, never over them.
mark() {
  ffmpeg -v error -y -i "$1" -vf "drawbox=x=$3:y=$4:w=$5:h=$6:color=0x3fb950:t=3:enable='between(t,$7,$8)'" "${enc[@]}" "$2"
}

dur() { ffprobe -v error -show_entries format=duration -of csv=p=0 "$1"; }

# --- the scenes ---------------------------------------------------------------
card cards/title.png 4 "$tmp/0.mp4"

# agent-qa: the question typed (2.6–9.9, at 2x), a second of the spinner
# reaching the plugin call (12.6–14.2), the finished answer held (16.6–27.0).
cut agent-qa.mp4 "$tmp/1a.mp4" 2.6-9.9@2 12.6-14.2 16.6-27.0
caption "$tmp/1a.mp4" "$tmp/1b.mp4" \
  cards/cap-ask.png 0.3 3.65 \
  cards/cap-answer.png 5.6 15.6
mark "$tmp/1b.mp4" "$tmp/1.mp4" 40 136 1134 38 5.6 15.6

# web-evidence: played whole; the caption changes when the evidence link is clicked.
cp web-evidence.mp4 "$tmp/2a.mp4"
caption "$tmp/2a.mp4" "$tmp/2.mp4" \
  cards/cap-map.png 0.3 "$WEB_CLICK" \
  cards/cap-evidence.png "$WEB_CLICK" "$(bc <<<"$(dur "$tmp/2a.mp4") - 0.1")"

# agent-memory: the note written (0.8–9.0, at 1.5x), the later session asked
# (11.0–13.2, then 16.0–23.0 at 2x), a moment of spinner, the answer held
# (27.3–36.5). The box is on the sentence that credits the note.
cut agent-memory.mp4 "$tmp/3a.mp4" 0.8-9.0@1.5 11.0-13.2 16.0-23.0@2 23.0-24.0 27.3-36.5
caption "$tmp/3a.mp4" "$tmp/3b.mp4" \
  cards/cap-note.png 0.3 5.4 \
  cards/cap-recall.png 12.4 21.3
mark "$tmp/3b.mp4" "$tmp/3.mp4" 126 432 660 38 13.0 21.3

card cards/end.png 4 "$tmp/4.mp4"

# --- join with a short fade through black between scenes ----------------------
T=0.4
inputs=() f="" last="0:v" off=0
for i in 0 1 2 3 4; do inputs+=(-i "$tmp/$i.mp4"); done
for i in 1 2 3 4; do
  off=$(bc <<<"$off + $(dur "$tmp/$((i - 1)).mp4") - $T")
  f+="[$last][$i:v]xfade=transition=fadeblack:duration=$T:offset=${off}[x$i];"
  last="x$i"
done
ffmpeg -v error -y "${inputs[@]}" -filter_complex "${f%;}" -map "[$last]" \
  -c:v libx264 -crf 20 -preset slow -pix_fmt yuv420p -movflags +faststart -an reel.mp4

# The poster is the answer with its caption: the frame that says the most if
# the video never plays (reduced motion, a slow connection).
ffmpeg -v error -y -ss "$(bc <<<"4 - $T + 10")" -i reel.mp4 -frames:v 1 reel-still.png
echo "reel.mp4  $(dur reel.mp4)s"
