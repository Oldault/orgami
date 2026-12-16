<p><img src="docs/brand/favicon.svg" width="120" height="120" alt="orgami folded elephant logo"></p>

# orgami

[![ci](https://github.com/Oldault/orgami/actions/workflows/ci.yml/badge.svg)](https://github.com/Oldault/orgami/actions/workflows/ci.yml)
[![licence: MIT](https://img.shields.io/badge/licence-MIT-blue.svg)](LICENSE)
[![shell: bash](https://img.shields.io/badge/shell-bash-4EAA25.svg)](https://www.gnu.org/software/bash/)
[![Claude Code plugin](https://img.shields.io/badge/Claude%20Code-plugin-d97757.svg)](docs/agents.md)

**Ten repos, eight people, and nobody whose job it is to write the docs.**
orgami maps every repository in your GitHub organization — what each one is, how
to run it, what it talks to, where it deploys — digests what the team shipped
today and this week, keeps the things you only learn once, and hands all of it to
your coding agent at session start.

It maps GitHub organizations, and reads them through a signed-in `gh`. A
personal account is mapped only through the repos you name for it, since its
repos are one person's, not a team's.

![orgami: the context an agent is handed, one node and its evidence, the map in
the terminal, and the week's numbers](docs/demo.gif)

<sub>Recorded against a public organization ([honojs](https://github.com/honojs))
with `vhs docs/demo.tape` — every line in it came out of a committed file.</sub>

**Trying orgami?** [docs/testing.md](docs/testing.md) is the fifteen-minute
version: what to install, what to run, what a useful report looks like, and a
prompt that has Claude Code do it for you.

It is built for the size of team where everyone touches everything: no architect
holding the diagram, no wiki that survived the last three months, and a new hire
or a coding agent expected to be useful on day one.

- **A map you can check.** Every edge carries the `file:line` it came from and
  says whether that is a line you can open or a match orgami made, so nothing in
  it is a model's guess. A missing edge means "not found in committed
  configuration", never "not connected".
- **Digests you can trust the numbers in.** `jq` computes every figure; Claude
  only writes the prose, and is told the numbers rather than asked to count.
- **One memory for the team.** The cause someone found at 2am gets written down
  once — often without anyone typing it — and everyone's agent reads it.
- **Procedures, not just facts.** Two recorded instances of the same job — one
  more fetcher, one more endpoint — write the playbook for it, so the next one
  starts from what the last two learned.
- **Nothing to run.** Open Claude Code or Cursor in a mapped checkout and the
  repo's stack, commands, linked repos and notes are already in the session.
- **No daemon, no database, no server to run.** Bash, `gh`, `jq`, `fzf`, `gum`,
  a timer, and plain files that diff cleanly in git. `orgami web` writes one
  static HTML file; nothing listens on a port.

*org + origami — folding a flat sheet of repositories into a shape you can see.*

## Install

One command. It installs what is missing, puts `orgami` on your PATH, and wires
up Claude Code and Cursor if they are on the machine.

**macOS, Linux, WSL:**

```bash
curl -fsSL https://raw.githubusercontent.com/Oldault/orgami/main/bootstrap.sh | bash
```

**Windows** (PowerShell):

```powershell
irm https://raw.githubusercontent.com/Oldault/orgami/main/bootstrap.ps1 | iex
```

Then, once, on one machine:

```bash
gh auth login
orgami init                                         # map your organization, step by step
orgami init <name> --org <github-org> --no-docs     # the same with no questions, for a script or an agent
orgami init <name> --org <login> --include <repo,...> --no-docs   # a personal account: only these repos
```

To see it on a public organization first, in about two minutes:

```bash
orgami init demo --org honojs --no-docs && orgami scan && orgami brief hono
```

Everyone else on the team runs `orgami join` and picks it up — no scan, no
clones. `--dry-run` prints every step without touching anything; installing by
hand, or pinning a team to a release instead of following `main`, is in
**[docs/install.md](docs/install.md)**.

When something does not work, `orgami doctor` checks every tool, the `gh`
sign-in, the timer's `PATH`, the Claude Code plugin, the configured company and
the `gh` account it reads GitHub as, and prints the fix beside each failure.
`--json` is the same for an agent.

### Requirements

| | |
|---|---|
| `bash` 4.4 or newer | everything — macOS's `/bin/bash` 3.2 is refused; the bootstrap installs a newer one with Homebrew |
| `git`, `gh` | everything |
| `jq` 1.6 or newer | everything — 1.7 or newer is faster: `orgami doc` runs several times quicker |
| `fzf` 0.29 or newer | `orgami view` |
| `gum` | the wizard and the menu — every question has a flag |
| `python3` | optional: `orgami mcp` and `orgami depth` |
| `claude` | optional: the recap, the daily digest, session notes, playbooks, `doc --narrate`, `review --auto` |

Linux, macOS and WSL. On Windows, run it inside WSL.

## Use

```bash
orgami        # the menu
orgami init   # map your organization, step by step
```

`orgami init` picks the organization from the ones your `gh` token can see, then
asks where the reports should be committed — an existing repo in the org, a new
one it creates for you (`orgami-reports` by default, private or public), a git
URL you type, or nowhere at all. It then builds the thing: this week's recap, a
scan of every repo, the architecture doc, and a first publish if you gave it a
docs repo. Ctrl-C stops the build and keeps the config. The last questions are
whether to run it weekly and whether to send a digest each morning.

The wizard maps an organization. A personal account goes through flags, and
only with `--include`: `orgami init <name> --org <login> --include <repo,...>`.
orgami then reads each named repo on its own and searches them with `repo:`,
never `org:` or the account's whole list, so its other repos stay out of the map.

When the `gh` account that is active cannot see the repos — a work login on a
machine that also holds the account that can — `--gh-user <login>` names the
one to read GitHub as. Every command for that company, the hooks, the MCP server
and background refreshes then run with that account's token, read from `gh`'s
own keyring (`gh auth token -u`, no network). A `GH_TOKEN` or `GITHUB_TOKEN` you
set yourself still wins. To set it on a company that already exists:

```bash
c=~/.orgami/<company>/config.json   # $ORGAMI_HOME/<company> when it is set
jq '.gh_user = "<login>"' "$c" >"$c.tmp" && mv "$c.tmp" "$c"
```

`orgami doctor` says which account the default company reads as, and whether it
can read each repo the include list names.

Bare `orgami` opens a menu: browse the map, read the last recap, write this
week's, rebuild, publish. Every step is also a command, which is what the timer
and any script should use:

```bash
orgami pull            # cache this week's merged PRs
orgami report          # write reports/2026-W33.md
orgami scan            # clone every repo in parallel, rebuild the map
orgami doc             # render map/ARCHITECTURE.md
orgami view            # browse the map in the terminal
orgami publish         # commit both into the docs repo
```

`orgami view` needs a terminal. Without one — an agent, a script, CI —
`orgami query <node>` prints one node and its edges and `orgami card <repo>` one
repository's page, both as plain text.

`orgami weekly` runs that whole sequence; `orgami schedule` puts it on a systemd
user timer, a launchd agent, or a cron line you paste anywhere else.

`orgami help` is the menu and eleven commands — the ones you use.
`orgami help --all` is the rest: note review, MCP, per-repo runbooks, coupling,
symbols, pruning, `doctor`, `uninstall`. `orgami <command> --help` prints that command's lines
and flags, before any organization is set up.

## The map

`orgami scan` shallow-clones every non-archived, non-fork repo in the org and
pattern-matches what is committed — deploy tooling, servers, backing services,
repo-to-repo references, frameworks, run and test commands, routes, shared
environment contracts. The result is `map/graph.json`, a flat list of nodes and
edges; `ARCHITECTURE.md`, the mermaid diagrams and the terminal view are all
rendered from it.

A monorepo is read package by package: the packages `pnpm-workspace.yaml`,
`package.json` `workspaces` or `lerna.json` declare, otherwise the
`package.json` files up to two levels down. Each package's frameworks, scripts
and nested `.env.example` count. An environment variable named only in
Markdown, `docs/` or tests is left out. One scan per company runs at a time; a
second is refused while the first is running.

**Every edge carries the `file:line` it came from.** Nothing in the graph is a
model's guess, and every claim can be opened and checked.

```bash
orgami view              # the map, the repos, the notes and the recaps, in one screen
orgami query thruster    # one node and its edges, as text
orgami html              # the same graph, force-directed, in one openable file
orgami web               # the whole map — repos, vendors, live, activity, memory — as one page
```

`orgami view` is four tabs over the same data — Map, Repos, Notes, Recaps —
with the evidence in the preview pane, `ctrl-o` to open a repo on GitHub and
`ctrl-n` to write a note against the one you are reading.

### Extracted, or inferred

Most edges are *extracted*: a literal string in a committed file, and the
`file:line` is right there. A few are *inferred* — nothing declared them, they
were resolved by matching one repo's reading against another's. `changes-with`
is two repos landing pull requests in the same week. `shares-config` is two
repos reading the same environment variable name. Useful, and not the same
thing as evidence.

So every edge says which it is. An inferred edge is a dotted arrow in
`ARCHITECTURE.md`, a `~` in the terminal, a dashed line in `graph.html` that you
can switch off entirely. A map that does not draw that line is quietly lying
about the difference.

`map/graph.html` is the map as a picture: force-directed, filterable, one
self-contained file with no CDN and no network, so it opens from a `file://` URL
and inside a private repo. Click any node and the panel gives you both
directions of every edge with the evidence behind it.

`orgami web` goes wider: one page with the whole of `~/.orgami/<company>/` on
it — the map, the repos, the vendors, what is deployed, the weeks, the notes —
rendered from those files and nothing else. Every figure is computed by `jq`,
every fact carries its evidence and says which of five kinds it is, a reading
that is missing says which command produces it, and the same input renders the
same bytes, so the published copy diffs cleanly week to week. `orgami doc`
writes it, `orgami publish` copies it beside `ARCHITECTURE.md`, and the menu
opens it. **[docs/web.md](docs/web.md)**.

```bash
orgami web --open        # map/orgami.html, in the browser
```

### Which repo defines this

`orgami scan` is pattern-matching, which is what keeps it cheap enough to run
over forty repositories. It also cannot tell you where `chargeCustomer` lives.
`orgami depth` parses instead — every file through a tree-sitter grammar, so a
definition is a definition node and the line is the parser's, not grep's.

```bash
orgami depth                          # 6,600 files in about two seconds
orgami depth --symbol chargeCustomer  # which repo defines it, and where
```

It reads the checkouts the scan already made, adds `imports` edges where an
import statement really does name a sibling repo, and gives every repo page a
**Public surface** section. It is the one part of orgami that needs more than
bash, `gh` and `jq` — Python and compiled grammars, installed into a virtualenv
of its own on first use — so it is optional, never part of `orgami weekly`, and
the map is complete without it. **[docs/depth.md](docs/depth.md)**.

### And what is actually running

The map says a repo is *configured* to deploy to Fly. It does not say the app
still exists, what domain it answers on, or that anyone has deployed it since
March. `orgami live` asks the providers — Vercel, Fly, AWS — and writes
`map/live.json`.

```bash
orgami live                            # every provider the map already names
orgami live --provider vercel,fly      # only these
```

It is a separate command on a separate file for a reason: a reading from a cloud
account expires, needs credentials not everyone has, and has no `file:line` to
open. So every row carries the age of the reading and the account it came from,
after a week it stops being injected into agent context, and `orgami publish`
leaves it on your machine unless you ask for it.

**Nothing is attributed by resemblance.** `api-staging` is not assigned to
`api`. A deployment is tied to a repo only when the map already has a
`deploys-to` edge to that host, when the provider itself names the GitHub
repository, or when a resource is tagged with one. Everything else is reported
as unmatched, with its state and hostname — which is usually the interesting
part: on the first real account this ran against, all 30 running things were
unaccounted for, including seven preview environments nobody had cleaned up.
Names and endpoints only; no environment values, ever.
**[docs/live.md](docs/live.md)**.

### What the org is paying for

Nobody has the list. The card is on file somewhere, the invoices land in four
inboxes, and the only person who knew why there are two error trackers left in
March. `orgami scan` already reads every dependency manifest (each workspace
package's too), every `.env.example`, terraform provider and workflow file in
the org — so it can name the third-party services the code actually calls,
each with the line that proves it.

```bash
orgami advise                          # what looks worth consolidating
orgami advise --json                   # the same, for something else to read
orgami advise --reject <id> "why"      # answer one, and never be asked again
```

Five things it will tell you: two vendors doing the same job, a vendor only one
repo uses, a vendor wired into a repo nobody has pushed to in six months, an API
key declared in `.env.example` that no SDK was ever installed for, and an
account in the DNS that no repository accounts for. Each proposal carries the
`file:line` or the DNS record behind it and proposes — it never decides.

**It holds back where the premise does not hold, and names what it held back.**
Two vendors in one category is only a duplicate where they genuinely replace
each other: two error trackers, two help desks, two workspace suites. An org
running AWS, Vercel and Heroku is running three workloads, so hosting — like
databases, CDNs and model providers — never produces that proposal. And a
declared variable with no package behind it is only a dead integration where
there was a package to install: a Slack webhook URL, a Google Analytics tag and
a variable Vercel injects into its own build are complete as they are. Both
restraints are written down — an allow-list in `lib/advise.jq`, a `no-sdk` flag
in `lib/vendors.tsv` — and so is a third: a DNS record that names no product,
like a lone `google-site-verification` or `MS=` token, carries `no-bill` and is
never put forward as a subscription to renew. The report ends with what each of them
withheld, so you can disagree with the policy instead of wondering where a
finding went.

**Code names what you call, not what you pay for.** It cannot tell a free tier
from an invoice, and it will never find Google Workspace, Microsoft 365, the
applicant tracker or the e-signature seats — which are usually the top of the
bill. So there is a second reader, and it needs no credentials at all:

```bash
orgami dns                             # read the org's own public DNS
orgami dns --domain acme.com           # one domain, on its own
```

A `docusign=` or `atlassian-domain-verification=` record is a vendor stating
that this organization proved to *them* that it owns this domain. That is an
account, not a mention. A `google-site-verification=` token says less: Search
Console, which is free, makes the same record as Workspace, so on its own it is
reported as "a Google service verified this domain" and never as a Workspace
subscription. An `MS=` token is the same: a free Entra tenant makes it, so it is
never read as Microsoft 365. The MX and SPF records are what say there are
mailboxes.
`orgami dns` reads the verification tokens, the MX records, the
SPF `include:` list, the DMARC reporting destination, a short list of
conventional subdomains and the nameservers, and matches them against the same
catalogue the scan uses. Every finding carries the record it came from and the
day it was read, so anyone can run the same `dig` and check it — which is why,
unlike the live reading, this one publishes with the rest of the map.
**[docs/dns.md](docs/dns.md)**.

`orgami advise` reads both and unions them: a vendor the code and the DNS both
name is one vendor with two independent pieces of evidence, and every row of
every table says which found it.

**A rejected proposal stays rejected.** `--reject` writes the reason through
`orgami note`, so "Rollbar is deliberate — mobile only, Sentry's React Native
support was broken" lands in the team memory every agent reads at session start,
and the report never asks again. Without that it is a linter that cries wolf
every Monday until people stop opening it; with it, the report shrinks, which is
the signal it is working. **[docs/advise.md](docs/advise.md)**.

Beside the map sit `CONVENTIONS.md` (every `AGENTS.md` in the org, gathered),
`DECISIONS.md` (mined from merged PRs, one fragment per week), `RUNBOOK.md` and
one runbook per repo, and `coupling.json` (which repos keep changing together).
Full detail: **[docs/map.md](docs/map.md)**.

## The digests

**Each morning.** A day is not a week in miniature: most of a day's work has not
merged yet. So `orgami daily` reads four things — what merged, what opened, what
is sitting open with nobody on it, and commits that never became a pull request
at all, which is the half a merge-based recap cannot see.

```bash
orgami daily                  # today, so far
orgami daily --yesterday      # what the timer runs each weekday morning
orgami daily --stats-only     # the numbers, no model call, no cost
orgami daily --model M        # another model; the default is the config's report_model
```

**A quiet day produces no file** — a digest that says "nothing happened" every
weekend teaches people to stop opening it. It is a setting on the org, not a
habit you have to remember: `orgami init` asks once, the menu toggles it, and
either way it is two keys in the config, so a second machine agrees.

```bash
orgami schedule --daily              # weekday mornings
orgami schedule --daily --at 09:00   # move it — HH:MM, 00:00 to 23:59
orgami schedule --daily --at 9:00    # the same; a bare hour is stored as 09:00
orgami schedule --daily --off        # stop it; the digests already written stay
```

**Each week.** `orgami pull` pages the GitHub GraphQL search API for every PR the
org merged that week — body, diff size, labels, reviews, review threads — and
`orgami report` splits the work in two, which is the point. `pull --last N`
caches this week and the N before it; `pull --weeks-ago N` caches only the week
N weeks back.

- **`jq` computes every number.** PR counts, median diff size, median hours to
  merge, how many merged with no review at all, who reviews whom, which files
  keep attracting review threads. `merged` counts people; `merged_total` adds
  the bots. `lib/stats.jq`, deterministic, auditable.
  `orgami report --stats-only` shows just this, and costs nothing.
- **Claude writes the prose**, and is told the numbers rather than asked to
  count. It groups PRs by *why they happened* instead of by repository, and
  writes a "How the team worked" section off the statistics — review
  concentration, PR hygiene, cycle time.

A model asked to both count and narrate will do neither reliably, and a digest
nobody trusts the numbers in is not worth writing.

## One memory for the team

The map and the digests are generated. What a team knows is not — the cause
someone found at 2am, the reason the obvious fix does not work, the step missing
from the README. On a team this size that knowledge lives in one or two heads,
and leaves with them.

```bash
orgami note "Copying the dashboard config into SSM by hand drops every user's apps[]."
orgami notes --repo billing-api
orgami sync
```

`note --repo` has to name a repo the map holds, in any case; a name it does not
hold is refused with the close ones, and leaving `--repo` out files an org-wide
note. `notes --check` flags a note on an unmapped repo, and `sync` holds it
back. `orgami notes` and `orgami stale` with no notes exit 0; `stale` takes a
whole number of days.

Mostly you will not type that. When a session ends, orgami reads back what was
said and writes a note if the session established something durable that is not
visible in the code. Sessions rarely end cleanly — a window gets closed, a
machine gets shut — so the next session sweeps up whatever was left unread,
newest first. Five a day at most, credentials stripped before the transcript
leaves the machine, and `ORGAMI_AUTONOTE=0` turns it off — in the environment,
or in a checkout's `.claude/settings.json` `env` block for that checkout alone.
A session held back by the cap, or whose model call failed, is queued and read
by a later sweep; three failed calls or a week of waiting give it up. No
session is drafted twice. Every reading leaves one line in
`cache/autonote.log`, and `orgami doctor` reports the last one and the week.

```bash
orgami autonote            # what it does today
orgami autonote publish    # send them to the team as they are written
orgami autonote drafts     # hold them for you instead
```

Held is the default: a note carries your name, so publishing one unattended is
your call. Held notes wait in `notes/draft/`, the next session says in one line
how many are waiting, and `orgami drafts` keeps or throws each one away. With no terminal —
an agent's shell — `orgami drafts --list` shows them, and `--keep <id>` or
`--drop <id>` acts on one: a note's id is the note's own, a decision's is
`<week>.<checksum>`. An agent shows the list and acts only on what you choose.
Set to publish, they
go out as they are written — as a pull request when `notes_review` is on, which
is the combination worth having: nobody writes the note, and the team can still
turn one down.

The decisions `orgami report` mines from the week's pull requests follow the
same switch. They are the one other thing in the map a model writes, so they
wait in `map/decisions/draft/` and `orgami drafts` walks them one bullet at a
time; only what you keep reaches `DECISIONS.md`. Set to publish, they go
straight in, as they did before.

Notes are screened for credentials before they are written and again before
anything is pushed — the file name and front matter as well as the text — they
can require a pull request to reach the team, and they can be superseded and
pruned. `orgami join` brings the published playbooks, runbooks, daily digests
and weekly recaps along with the notes, and `sync` and `sync --pull` take any of
those the docs repo has and this machine lacks, never overwriting a local file.
A docs repo created empty works from the first publish. See
**[docs/notes.md](docs/notes.md)**.

### The work that keeps coming round

A note holds one fact. It cannot hold a procedure, and a procedure is what most
of the work actually needs: this repository has thirty fetchers, and fixing the
fourth one should not start where the first one did.

So a note can be an *instance* of a recurring job rather than a standing fact:

```bash
orgami note --repo scraphome --tag pattern --topic broken-fetcher \
  "The Carmax fetcher returned an empty list rather than throwing, so the job
   logged success. Switched it to the headless path copart.ts already uses."
```

Two instances under the same topic write that job's playbook by themselves, in
the background, and the command that completes the topic says so as it starts
it (progress in `<company>/cache/playbook.log`) —
when you are in this case, what to check first, the steps in order, the traps,
and the check that closes it. Every claim in it carries the note or the pull
request it came from, and each further instance rewrites it.

```bash
orgami playbooks                                  # every one recorded
orgami playbook scraphome --topic broken-fetcher  # the procedure itself
```

This is the one file in the map a model writes, because a procedure cannot be
computed out of committed files — only read out of what the repeated instances
had in common. So everything it was written from is printed underneath it, and
where the two disagree the evidence wins. See
**[docs/playbooks.md](docs/playbooks.md)**.

## What an agent reads

With the plugin installed there is nothing to run — opening Claude Code in a
mapped checkout injects the repo's stack, commands, linked repos and team notes
at session start, and prints nothing at all outside one. The one exception: when
the plugin is installed but the CLI is not, every session gets a single line
saying so. For the whole page:

```bash
orgami context          # inside a mapped checkout: that repo. Elsewhere it says so in a line.
orgami context <repo>   # by name; a name the map does not hold fails
orgami context --org    # the organization overview
```

Cursor reaches the same parity through its `sessionStart` hook; anything that
speaks MCP gets the map as tools; anything that reads `AGENTS.md` can have the
context written into the repo. `orgami mcp --config <client>` prints the
snippet in each client's own shape: `context_servers` for zed, `servers` with
`type: stdio` for vscode, and for claude-code a comment instead of the add
command when the plugin already serves it. See
**[docs/agents.md](docs/agents.md)**.

## Work in flight

`orgami now`, `near` and `where` say who has which work open right now, what
touches the paths you are changing, and which trunk holds a change. They read
GitHub and your checkout, write nothing to either, and are off until `orgami now
--setup`. A Slack channel where agents post what they start is an optional extra
reader, and works without it; `orgami declare` opens a draft pull request as that
note, `orgami threads` drafts notes from your finished threads, and `orgami web`
draws the reading as a Now tab. A session hears about overlap at start and before
a commit, push or edit. `orgami say <PR|branch> "<text>"` leaves a message for the
sessions on another open PR, as a marked comment on it (it posts, so it asks
first); those sessions hear a count at start and before an edit, and read it with
`orgami messages`. See **[docs/now.md](docs/now.md)**.

`orgami room` is the live half: a room the team runs on its own Cloudflare
account (`orgami room deploy`, one Worker inside the free tier), where every
agent session is a lane on one page. The plugin's hooks report what each
session edits, commits, pushes and opens; agents set an intent, hear when two
of them touch the same file, and agree in a thread who goes first while the
people watch. A session says what it is doing before its first edit (the hook
refuses edits, commits and pushes until it has), and keeps `orgami room watch`
running in the background, which exits and wakes the agent when another
session writes to it. Text is screened for credentials and refused on a match,
and each machine's token stays on it. See **[docs/room.md](docs/room.md)**.

## Auto-update

On by default. Two copies end up on a machine — the clone that owns the CLI, and the clone
Claude Code keeps for the plugin — and neither updates itself. `orgami update`
moves both, whichever one you run it from; it also runs once a day at session
start and at the top of the weekly timer, and the next session says what
changed. For the plugin it refreshes the marketplace
(`claude plugin marketplace update orgami`), then moves the installed plugin
(`claude plugin update orgami@orgami`), and reports it only when the installed
version changed. Between releases the plugin stays on the release version while
the CLI clone moves per commit, and `orgami doctor` does not warn about that. A
CLI too old to have the command is updated by the plugin's copy instead, so
there is nothing to do by hand. It refuses any checkout
with uncommitted work, commits of its own, or no upstream, so a machine that
develops orgami is never pulled from underneath.

```bash
orgami update          # both installs, and relink whatever is new
orgami update --check  # what you would get, without taking it; the plugin has its own line
orgami update --dev    # this checkout becomes what the CLI and the plugin read
```

`ORGAMI_AUTOUPDATE=0` or `"auto_update": false` in `~/.orgami/config.json` turns
the automatic half off — the session hook and the weekly timer both honour it.
`orgami update` typed by hand still updates.

## Uninstall

```bash
orgami uninstall --dry-run   # what would be removed
orgami uninstall             # the PATH link, completions, the skill, the timers,
                             # Cursor and git hooks, the Claude Code plugin
orgami uninstall --purge     # also ~/.orgami, and the clone if it has no local changes
```

It finishes by removing the directories orgami's files were in when they are
left empty (`~/.local/bin`, `~/.claude/skills`, `~/.config/systemd/user`, and
so on); a directory holding anything else stays. It never touches the docs repo
or anything already published.

## More than one organization

orgami assumes one. If you carry a second — a consultancy, a side project, an
acquired org — `orgami init` again gives it its own directory under
`~/.orgami`, `orgami use <name>` switches the default, and
`ORGAMI_COMPANY=<name>` runs a single command against the other. Notes are
screened against every org configured on the machine, so nothing crosses. Each
one can read GitHub as its own `gh` account (`gh_user`, set by `--gh-user`), and
a command for one never carries another's token into the processes it starts.

## What the plugin runs

The Claude Code plugin is this repository, and nothing it starts is new code:

- **SessionStart** runs `hooks/session-context.sh`: it pulls teammates' notes
  (at most every half hour, six seconds at most), starts `orgami autosync`,
  `orgami note-sweep` and a once-a-day `orgami update` detached, and hands the
  session `orgami brief` for the checkout — nothing at all outside a mapped one.
- **SessionEnd** runs `hooks/session-note.sh`: when the session edited files or
  ran commands, it starts `orgami note-auto` on the transcript, detached, which
  drafts a note for you to keep or drop. `ORGAMI_AUTONOTE=0` turns it off.
- **The MCP server** is `lib/mcp.py`, started with `python3`. Each of its tools
  runs `bin/orgami` with the same arguments you would type, and returns what it
  printed.

All of it reaches GitHub through `gh`. `claude` is called only for prose: the
drafted session note, a playbook that a completed topic starts, and the
automatic review when `notes_review` is on. What each of those sends is the
next section.

## What leaves your machine

**To Claude**, through your own `claude` login, and only from these commands:
`orgami report` (merged pull requests: titles, the first 600 characters of each
description, labels, sizes, reviewers, the start of review comments),
`orgami daily` (the day's pull requests, opening lines included, and commit
messages), the session-end
note (that session's transcript, with tokens and keys redacted first),
`orgami playbook` (the notes and pull requests behind it), `orgami review --auto`
(the notes in a pull request) and `orgami doc --narrate` (the graph). A pattern
note that completes a topic, typed or kept with `orgami drafts --keep`, starts
`orgami playbook` in the background, which sends the topic's notes and the
matching pull requests' titles and bodies; the CLI says so as it starts. Each
call runs with no tools, no MCP servers and none of your Claude Code settings or
hooks: the model can only write text back. Clones are never sent.

Redaction and the note screen share one list, `lib/secrets.tsv`: GitHub,
Anthropic and OpenAI, Stripe, npm, GitLab and Slack tokens, Slack webhooks, AWS
keys, `Bearer` and `Authorization` values, passwords in URLs, `KEY=`, `TOKEN=`,
`SECRET=` and `PASSWORD=` assignments, private key blocks, and "password is X".
It is pattern-based, so a secret in a shape nobody listed can still get through.

**To GitHub**, only when you ask: `orgami publish`, `orgami sync` and
`orgami note --push` push to the docs repo (a publish commit names the recap
weeks it changes, or says `map`), `orgami review` comments and merges, `review --install-check`
pushes a workflow, `orgami init` creates the docs repo if you choose that, and
`orgami weekly` — what `orgami schedule` puts on the timer — ends with a publish.
`orgami dns`, with no `--domain` and no `domains` list in the config, reads the
org's GitHub profile once (`gh api orgs/<org>`, a GET) to learn its website.
`orgami doctor` reads each repo the default company's include list names
(`gh api repos/<owner>/<repo>`, a GET) to say whether its account can.
The session hook's `orgami autosync` only pulls teammates' notes unless
`"notes_autosync": true` is set, which makes it publish yours too.

**Never, unless you say so:** the `orgami live` reading (`live_publish`), the
figures typed into `orgami cost` (`publish_costs`). The `gh` token stays with
`gh`; a provider token goes only to that provider's API.

## Cost

Two scheduled Claude calls a week, the recap and the decision mining, plus one
short call per weekday morning if the daily digest is on. A few more happen only
when you ask for them: `orgami doc --narrate`, `orgami playbook`, and the note a
session drafts on its way out. The scan, the map, `orgami live` and every
`--stats-only` run are `gh`, `git`, `jq` and `grep`. They cost nothing.

## Contributing

Bug reports and patches welcome — [CONTRIBUTING.md](CONTRIBUTING.md) covers how
to test orgami with no organization and no token, and what the shape of a good
change is. Issues labelled
[good first issue](https://github.com/Oldault/orgami/labels/good%20first%20issue)
are the ones to start with. If the scan got your organization's shape wrong,
that is the most useful report there is.

## Docs

- [Trying orgami](docs/testing.md) — fifteen minutes, what to report, and a prompt for Claude Code
- [Installing by hand](docs/install.md) — per-distribution dependencies, WSL, the plugin
- [The map](docs/map.md) — what the scan looks for, and what it refuses to infer
- [The symbol layer](docs/depth.md) — `orgami depth`, tree-sitter, and what it can answer
- [What is running](docs/live.md) — `orgami live`, the providers, and why it is kept apart
- [What is paid for](docs/advise.md) — `orgami advise`, and saying no to a proposal once
- [What the DNS says](docs/dns.md) — `orgami dns`, and the vendors code can never see
- [Work in flight](docs/now.md) — `now`, `near`, `where`, declarations, messages and the Now tab
- [Declarations from Slack](docs/slack.md) — the optional reader, and what it refuses to infer
- [Other agents](docs/agents.md) — Cursor, MCP clients, `AGENTS.md`
- [Team notes](docs/notes.md) — screening, review, pruning, `orgami join`
- [Playbooks](docs/playbooks.md) — recording an instance, and the procedure it writes
- [Layout](docs/layout.md) — every file in this repo, and the state it keeps

## Licence

MIT.
