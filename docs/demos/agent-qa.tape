# The landing page's #agents scene, re-shot large: a real Claude Code session,
# opened in a honox checkout, answering a cross-repo question from the map the
# plugin's session-start hook injected. Recorded with vhs —
# https://github.com/charmbracelet/vhs
#
# Same setup as docs/demos/agent.tape, which this replaces on the page. It
# records against the same mapped copy of a public organization as
# docs/demo.tape. Reproduce that first (about a minute), with the orgami plugin
# installed and enabled in Claude Code:
#
#   export ORGAMI_HOME=~/orgami-demo     # vhs passes it through to the take
#   orgami init demo --org honojs
#   orgami scan --jobs 8 && orgami doc && orgami pull --last 2
#
# The checkout is the clone `orgami scan` already keeps, at
# $ORGAMI_HOME/demo/cache/src/honox: a real git checkout whose origin is
# github.com/honojs/honox, which is all the hook keys off. The take shows it at
# /srv/honox (see the hidden block); once beforehand, open Claude Code in a
# directory at that path and answer the folder-trust prompt, or the take
# records the prompt instead of the session. Then, from the repo root of a
# plain terminal — not a shell inside another Claude Code session, whose
# CLAUDE* variables vhs would pass on and the take would show as a "transcript
# saving is off" banner:
#
#   vhs docs/demos/agent-qa.tape         # writes docs/demos/agent-qa.raw.mp4
#   ffmpeg -i docs/demos/agent-qa.raw.mp4 -c:v libx264 -crf 20 -preset slow \
#     -pix_fmt yuv420p -movflags +faststart -an docs/demos/agent-qa.mp4
#   rm docs/demos/agent-qa.raw.mp4
#
# The model is not deterministic, so each take answers in its own words; record
# until one names honox-website and cites its evidence (package.json:23), and
# never edit the answer. " Short answer, cite file:line." is part of the
# question the viewer sees, not a hidden instruction. "Short" because at this
# font size a long answer would scroll, and scrolling back up in Claude Code's
# TUI flashes a "Jump to bottom" pill; "cite file:line" because a short answer
# otherwise stops at the session-start brief, which names the linked repos but
# not the line, instead of asking the plugin for the edge's evidence.
#
# Never record against a client's organization. Repository names, hostnames and
# IP addresses end up in every frame, and orgami's note screening does not cover
# a video.

Output docs/demos/agent-qa.raw.mp4

Require claude
Require orgami
Require unshare

Set Shell bash
# The page shows the video about 600px wide, so the text is as large as Claude
# Code's TUI allows while the whole answer still fits on one screen.
Set FontSize 22
Set Width 1200
Set Height 720
Set Padding 20
Set Theme "Catppuccin Mocha"
Set TypingSpeed 35ms
# The default 50fps drops frames on a slow machine and the take plays short.
Set Framerate 25
Set WindowBar Colorful
Set BorderRadius 8
# The model needs well over vhs's 15s default to answer.
Set WaitTimeout 120s

# Session notes and self-update are side effects of the hook a recording has no
# business triggering: one would draft a note from this take into the demo
# company, the other would pull both orgami clones mid-take. The claude.ai
# connectors and the "← N agents" footer, which counts other Claude sessions on
# the machine, belong to the recording machine, not to orgami. A prompt
# suggestion would sit in the input box as grey ghost text once the answer is
# in, inviting the viewer to read a question nobody asked.
Env ORGAMI_AUTONOTE "0"
Env ORGAMI_AUTOUPDATE "0"
Env ENABLE_CLAUDEAI_MCP_SERVERS "false"
Env CLAUDE_CODE_DISABLE_AGENT_VIEW "1"
Env CLAUDE_CODE_ENABLE_PROMPT_SUGGESTION "false"

Hide
# The shell runs in a private mount namespace where the checkout is bind-mounted
# at /srv/honox, so the banner shows a short path instead of the recording
# machine's home directory. The inner unshare maps the user back to its own uid,
# so Claude Code reads and writes its configuration as itself. An empty tmpfs
# over map/decisions/draft hides the decisions `orgami pull` mined and nobody
# has reviewed yet: the hook would otherwise tell the session to mention them,
# and a line about drafts would crowd out the answer at this font size. The
# drafts are untouched on disk. The mounts live and die with the shell.
Type `exec unshare -r -m sh -c 'mount -t tmpfs none /srv && mkdir /srv/honox && mount --bind "$1/demo/cache/src/honox" /srv/honox && mount -t tmpfs none "$1/demo/map/decisions/draft" && exec unshare -U --map-user="$2" --map-group="$3" bash --norc --noprofile' sh "$ORGAMI_HOME" "$(id -u)" "$(id -g)"` Enter
Sleep 500ms
Type "unset PROMPT_COMMAND; cd /srv/honox; PS1='honox ❯ '" Enter
# `claude` here is Claude Code with two changes, none to what the model sees:
#   - --settings blanks the status line and spinner tips, which show the
#     recording machine's own configuration, and turns prompt suggestions off;
#   - manual permission mode with an allowlist of read-only tools — the orgami
#     CLI, its MCP server, Read, Grep, Glob — so a permission prompt cannot
#     stall the take, nothing is written without one, and the footer reads
#     "manual mode on" whatever mode the machine defaults to. The orgami skill
#     already forbids publishing on its own.
Type `claude() { command claude --settings '{"statusLine":{"type":"command","command":"true"},"spinnerTipsEnabled":false,"promptSuggestionEnabled":false}' --permission-mode default --allowedTools 'Bash(orgami:*)' Read Grep Glob mcp__plugin_orgami_orgami "$@"; }` Enter
Type "clear" Enter
Sleep 300ms
Show

Sleep 800ms
Type "claude" Sleep 400ms Enter

# The session-start hook runs before the prompt appears; the footer is the sign
# the session is ready. What the hook injects is not drawn on screen — the
# landing page prints it beside the video, verbatim.
Wait+Screen /manual mode on/
Sleep 1500ms

Type "If I change an exported API in honox, which other repos in the org do I need to update? Short answer, cite file:line."
Sleep 600ms
Enter

# Claude Code prints "done <time>" under the answer once the turn ends. Then
# nothing moves for twelve seconds: the answer is read where it landed, never
# scrolled.
Wait+Screen /done [0-9]/
Sleep 12s

# Leave the session cleanly, off camera, so its end-of-session hooks run.
Hide
Ctrl+C
Sleep 300ms
Ctrl+C
Sleep 2s
