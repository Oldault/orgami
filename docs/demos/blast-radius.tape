# Scene: what depends on a repository, each dependent with its evidence.
#
#   vhs docs/demos/blast-radius.tape     # writes docs/demos/blast-radius.mp4, from the repo root
#
# One of a set of short clips for the landing page, recorded with the same vhs
# settings as docs/demo.tape so they look like one piece. Each answers one
# practical question: the question is typed as a comment, one command answers it.
#
# It records against a mapped copy of a public organization, so nothing in the
# clip belongs to a client. Reproduce that first, as in docs/demo.tape:
#
#   export ORGAMI_HOME=~/orgami-demo     # vhs passes it through to the take
#   orgami init demo --org honojs && orgami scan --jobs 8 && orgami doc
#   orgami pull --last 2
#   orgami note --repo honox "Island components cannot access the Context object."
#
# Never record against a client's organization: repository names and hostnames
# end up in every frame. The recording reads the map and never pushes.

Output docs/demos/blast-radius.mp4

Set Shell bash
Set FontSize 22
Set Width 1200
Set Height 720
Set Padding 20
Set Theme "Catppuccin Mocha"
Set TypingSpeed 40ms
# The default 50fps drops frames on a slow machine and the take plays short.
Set Framerate 25
Set WindowBar Colorful
Set BorderRadius 8

Hide
# bin/ first on PATH so the typed command reads `orgami ...`, as an installed one would.
Type "export PATH=$PWD/bin:$PATH; unset PROMPT_COMMAND; PS1='❯ '; clear" Enter
Show

Sleep 600ms

Type "# What breaks if I change hono?" Sleep 400ms Enter
Sleep 800ms
# The full node is ~39 lines and scrolls off the top; the incoming edges are the
# answer, so ask jq for just those. Every row is a file:line, never a guess.
Set TypingSpeed 25ms
Type "orgami query hono --json |" Enter
Type `  jq -r '.edges.in[] | "\(.from[5:])  \(.evidence)"'` Sleep 500ms Enter
Sleep 6s
