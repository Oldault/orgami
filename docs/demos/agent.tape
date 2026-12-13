# The landing page's #agents scene: a real Claude Code session, opened in a
# honox checkout, answering a cross-repo question from the map the plugin's
# session-start hook injected. Recorded with vhs —
# https://github.com/charmbracelet/vhs
#
# It records against the same mapped copy of a public organization as
# docs/demo.tape. Reproduce that first (about a minute), with the orgami plugin
# installed and enabled in Claude Code:
#
#   export ORGAMI_HOME=~/orgami-demo     # vhs passes it through to the take
#   orgami init demo --org honojs
#   orgami scan --jobs 8 && orgami doc && orgami pull --last 2
#   orgami note --repo honox "Island components cannot access the Context object. Read the value in the page and pass it to the island as a prop."
#
# The checkout is the clone `orgami scan` already keeps, at
# $ORGAMI_HOME/demo/cache/src/honox: a real git checkout whose origin is
# github.com/honojs/honox, which is all the hook keys off. Once beforehand, cd
# there, paste the `claude()` function from the hidden block below, run it and
# answer the folder-trust prompt for /srv/honox, or the take records the prompt
# instead of the session. Then, from the
# repo root of a plain terminal — not a shell inside another Claude Code
# session, whose CLAUDE_CODE_* variables vhs would pass on and the take would
# show as a "transcript saving is off" banner:
#
#   vhs docs/demos/agent.tape            # writes docs/demos/agent.raw.mp4
#   ffmpeg -i docs/demos/agent.raw.mp4 -c:v libx264 -crf 20 -preset slow \
#     -pix_fmt yuv420p -movflags +faststart -an docs/demos/agent.mp4
#   rm docs/demos/agent.raw.mp4
#
# The model is not deterministic, so each take answers in its own words; record
# until one cites its evidence (package.json:23), and never edit the answer.
# The published take is uncut: the ~9s spinner is the real wait. If a take's
# thinking runs long, cut the middle of the spinner with ffmpeg's trim/concat
# before encoding — only the spinner, never a frame of what the model wrote.
#
# Never record against a client's organization. Repository names, hostnames and
# IP addresses end up in every frame, and orgami's note screening does not cover
# a video.

Output docs/demos/agent.raw.mp4

Require claude
Require orgami
Require unshare

Set Shell bash
# 18, not docs/demo.tape's 22: Claude's TUI draws boxes and wraps prose to the
# terminal, and needs the ~105 columns 18 leaves at this width.
Set FontSize 18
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
Set WaitTimeout 90s

# Session notes and self-update are side effects of the hook a recording has no
# business triggering: one would draft a note from this take into the demo
# company, the other would pull both orgami clones mid-take. The claude.ai
# connectors and the "← N agents" footer, which counts other Claude sessions on
# the machine, belong to the recording machine, not to orgami.
Env ORGAMI_AUTONOTE "0"
Env ORGAMI_AUTOUPDATE "0"
Env ENABLE_CLAUDEAI_MCP_SERVERS "false"
Env CLAUDE_CODE_DISABLE_AGENT_VIEW "1"

Hide
Type "unset PROMPT_COMMAND; cd $ORGAMI_HOME/demo/cache/src/honox; PS1='honox ❯ '" Enter
# `claude` here is Claude Code with three changes, none to what the model sees:
#   - the checkout is bind-mounted at /srv/honox in a private mount namespace,
#     so the banner shows a short path instead of the recording machine's home
#     directory (the mount lives and dies with the session);
#   - --settings blanks the status line and spinner tips, which show the
#     recording machine's own configuration;
#   - manual permission mode with an allowlist of read-only tools — the orgami
#     CLI, its MCP server, Read, Grep, Glob — so a permission prompt cannot
#     stall the take, nothing is written without one, and the footer reads
#     "manual mode on" whatever mode the machine defaults to. The orgami skill
#     already forbids publishing on its own.
Type `claude() { unshare -r -m sh -c 'mount -t tmpfs none /srv && mkdir /srv/honox && mount --bind "$1" /srv/honox && shift && exec unshare -U --map-user="$1" --map-group="$2" sh -c "cd /srv/honox && shift 2 && exec \"\$@\"" sh "$@"' sh "$PWD" "$(id -u)" "$(id -g)" "$(command -v claude)" --settings '{"statusLine":{"type":"command","command":"true"},"spinnerTipsEnabled":false}' --permission-mode default --allowedTools 'Bash(orgami:*)' Read Grep Glob mcp__plugin_orgami_orgami "$@"; }` Enter
Type "clear" Enter
Show

Sleep 800ms
Type "claude" Sleep 400ms Enter

# The session-start hook runs before the prompt appears; the footer is the sign
# the session is ready. What the hook injects is not drawn on screen — the
# landing page prints it beside the video, verbatim.
Wait+Screen /manual mode on/
Sleep 1500ms

Type "If I change an exported API in honox, which other repos in the org do I need to update?"
Sleep 600ms
Enter

# Claude Code prints "done <time>" under the answer once the turn ends. An
# answer longer than the ~28 rows lands scrolled to its end, so page back up to
# where it starts — the repo it names and the line it cites — then down again.
Wait+Screen /done [0-9]/
Sleep 2500ms
PageUp
Sleep 6s
PageDown
Sleep 3500ms

# Leave the session cleanly, off camera, so its end-of-session hooks run.
Hide
Ctrl+C
Sleep 300ms
Ctrl+C
Sleep 2s
