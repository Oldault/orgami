# Scene: the team-memory loop. A note one person recorded reaches the next agent.
#
#   vhs docs/demos/memory.tape     # writes docs/demos/memory.mp4, from the repo root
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

Output docs/demos/memory.mp4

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

Type "# What has the team learned about honox?" Sleep 400ms Enter
Sleep 800ms
Type "orgami notes --repo honox" Sleep 500ms Enter
Sleep 4s

Type "clear" Enter
Sleep 400ms

# The same note, in the page an agent is handed before it edits anything. sed
# trims the page to the section that carries it.
Type "# And what your agent sees next session:" Sleep 400ms Enter
Sleep 600ms
Type "orgami context honox | sed -n '/^## What the team/,/^---/p'" Sleep 500ms Enter
Sleep 6s
