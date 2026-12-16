# Scene: day one in a repo you have never opened.
#
#   vhs docs/demos/day-one.tape     # writes docs/demos/day-one.mp4, from the repo root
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

Output docs/demos/day-one.mp4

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

Type "# New here. How do I run and test honox?" Sleep 400ms Enter
Sleep 800ms
# The card is ~40 lines, and the run commands are 8 of them; grep keeps the ones
# a newcomer reaches for first. Each still carries the package.json:line it came from.
Type "orgami card honox | grep -E '^- `(test:unit|typecheck|build)`'" Sleep 500ms Enter
Sleep 6s
