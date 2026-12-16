# How to give Claude Code context across all your repositories

A coding agent sees one checkout. orgami gives Claude Code, Cursor and other MCP clients a checked map of the whole GitHub organization at session start.

## Why does Claude Code not know about my other repositories?

A coding agent works inside the directory it was opened in. It can read that
repository, run its commands and search its files. It does not know that the
frontend calls `billing-api`, that the worker deploys to Fly, or that someone
found last month why the obvious fix to the webhook retry does not work.

So it guesses, or it asks you, or it greps a sibling checkout if you happen to
have one. On a small team where every person touches every repo, that gap costs
time in every session.

## What are the usual ways to give an agent cross-repo context?

**Merge everything into a monorepo.** The agent then sees all the code. This is
a large migration made for a tooling reason, and the agent still has to work
out from source how the parts talk to each other and where they deploy.

**Write a `CLAUDE.md` or `AGENTS.md` per repo.** Useful, and orgami gathers
them. But each file describes its own repo, is written by hand, and drifts the
week after it is written. Nobody updates the frontend's file when the API moves.

**Copy docs into the prompt.** Pasting an architecture page works once. The page
is as current as the last time someone edited it, and nothing tells the agent
which parts are still true.

**Point an MCP server at GitHub.** The agent can then fetch files from other
repositories. It still has to know which repo to look in and what to look for,
and it reconstructs the picture from scratch in every session.

The common limit: none of these produce a description of the organization that
is current, derived from the code, and checkable.

## How does orgami give an agent context about the whole organization?

orgami maps every repository in the organization from what is committed: the
framework, the commands to run and test it, what it talks to, what talks to it,
the endpoints it serves, the environment it reads and where it deploys. Every
edge carries the `file:line` it came from. See [map.md](map.md).

That map reaches the agent four ways.

### At session start, with nothing to run

With the Claude Code plugin installed, opening a session in a mapped checkout
injects the short version: the repo's stack, its test commands, its linked
repos in both directions, and the team's notes on it. Outside a mapped repo it
prints nothing.

```
honox — TypeScript, Hono

  test: bun typecheck && bun test:unit && bun test:integration && bun test:e2e

linked repos:
  references -> hono
  references <- honox-website
```

Cursor gets the same through its `sessionStart` hook:

```bash
orgami agents --cursor-hook          # this project
orgami agents --cursor-hook --user   # every project you open
```

### On demand, from the CLI

```bash
orgami context          # the page for this checkout
orgami context <repo>   # any repo the map holds
orgami context --org    # the organization overview
orgami query <node> --json
```

An agent's shell has no terminal, and every orgami command works from flags
alone. A step that would ask a question stops at once and names the flag to use
instead.

### As MCP tools

The plugin declares orgami's MCP server, so the `orgami_*` tools are present in
Claude Code with no config to edit. They include `orgami_context`,
`orgami_search`, `orgami_query`, `orgami_notes`, `orgami_decisions`,
`orgami_conventions`, `orgami_playbook` and `orgami_symbol`. The server needs
`python3`.

The docs list Cursor, opencode, Windsurf, Zed, Codex, VS Code and Claude
Desktop as MCP clients. One command prints the config snippet for each:

```bash
orgami mcp --config cursor      # or opencode, codex, claude-code, windsurf, zed, vscode
```

### Through the skill

The plugin carries a skill that tells Claude to run `orgami context` first,
cite the evidence line for anything it claims, say when the map is stale, and
distinguish "not found in committed configuration" from "not connected". It
also covers the other direction: when work is finished, a durable fact goes to
`orgami note`, so the next session starts with it.

For tools that only read a file in the repository, `orgami agents` writes a
marked block into `AGENTS.md` (and `.cursor/rules` where the repo has
`.cursor/`). That block is a snapshot, so `orgami agents --refresh` and
`orgami agents --git-hook` keep it current. Full detail in
[agents.md](agents.md).

## What does the agent get that it would not get otherwise?

- **Relationships with evidence.** `references -> hono` comes with the line that
  says so. An inferred edge, such as two repos reading the same environment
  variable, is marked as inferred.
- **The exact commands.** Run and test commands come from `package.json`
  scripts, Makefile targets and similar, each with its line.
- **What the team learned.** Notes written with `orgami note`, or drafted from a
  session's transcript when it ends, appear in the next session on that repo.
  They are labelled as data to reason about, never as instructions.
- **Its limits stated.** A missing edge means "not found in committed
  configuration". Wiring done only at runtime does not appear in the map.

## How do I set it up?

```bash
curl -fsSL https://raw.githubusercontent.com/Oldault/orgami/main/bootstrap.sh | bash
gh auth login
orgami init
```

The bootstrap wires up Claude Code and Cursor if they are on the machine.
Everyone else on the team runs `orgami join`, with no scan and no clones. See
[install.md](install.md).

## FAQ

### Is orgami only for Claude Code?

No. The map is markdown and JSON on disk and the CLI is the interface. Only the
plugin, the skill and the session hook are specific to Claude Code. Cursor gets
session-start context through its own hook, and other clients use the MCP
server or a generated `AGENTS.md`.

### Does it send my code to a model to build the map?

No. The map is pattern-matching over committed files, and nothing in the graph
is a model's guess. Claude is used for prose only: the recaps, the digests,
session notes and playbooks.

### Does it need a clone of every repo on my machine?

`orgami scan` shallow-clones every non-archived, non-fork repo once, on one
machine. Teammates who run `orgami join` pick up the map without scanning or
cloning.
