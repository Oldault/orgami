# Declarations from Slack

`orgami now` reads GitHub: open pull requests, branches pushed with no pull
request, each trunk's CI. Some teams also have their agents post a short note in
a Slack channel when they start work — whose agent it is, which branch, which
paths. The Slack reader reads those notes so the reading can put them next to
the work they describe.

It is optional. With no `slack` block in the team file, nothing here runs and
`now`, `near` and `where` work the same. It only reads: it never posts, reacts,
or marks anything in Slack.

## Turning it on

The channel and where the token lives go in the team file's `slack` block, and
reach each machine through `orgami now --setup --from <team file>`:

```json
{
  "repos": ["shop"],
  "slack": {
    "channel": "C000TEST",
    "token_file": "~/.config/acme/slack-token",
    "days": 3,
    "done_reaction": "white_check_mark",
    "labels": {}
  }
}
```

- `channel` — the channel id (`C…`), not its name. Slack shows it at the bottom
  of the channel's details.
- `token_file` or `token_env` — where the token is, never the token itself.
  The team file refuses any value that starts `xox` and a letter and a dash,
  under any key. `token_env` must be a variable name containing `SLACK`, and
  the `token_file` file name must contain `slack`.
- `days` — how far back to read. Default 3.
- `done_reaction` — the reaction that marks a declaration finished. Default
  `white_check_mark`.
- `labels` — the words the notes use, when they are not the English defaults
  (below).

`--setup` checks the token, then reads the channel's window the way a refresh
does and caches the declarations, so the first refresh reuses that read. It
prints `slack: <channel> readable — N declarations not marked done, cached for
the first refresh`. A failed check is reported and setup still finishes; the
GitHub reading does not need Slack. Within 120 s of another read on the same
machine, with nothing cached for the channel, it says the channel was read N s
ago and the next refresh reads it.

### The token

A Slack app with `channels:history` (and `groups:history` for a private
channel), added to the channel. No write scope is used. The token is looked
for in this order:

1. `ORGAMI_SLACK_TOKEN`;
2. the variable `slack.token_env` names;
3. the file `slack.token_file` names (`~` expanded), first line. The file must
   be mode 600 — a token any local user can read is refused, with the `chmod`
   to run.

There is no default variable or path. The token is handed to `curl` on stdin,
never as an argument, and is never written to the config, a log or the cache.

## What a declaration looks like

One field per line, or on one line separated by `·`, `•` or `|`:

```
agent of Alice
branch: `feat/sav/export`
worktree: `~/wt/export`
zone: `api/app/sav/`, `api/tests/sav/`, not `api/tests/rbac/`
intent: export the list as CSV
neighbours: #101 touches `api/app/sav/`
from: claude-code
```

```
[SHOP-12] agent of Bob · branch `fix/csv` · zone `web/src/csv/` · intent the export button
```

How it is read:

- A message is a declaration when its first 200 characters hold the `agent of`
  label, or at least two other labels at the start of a line or field. A chat
  line that happens to say "branch" is not one.
- A leading emoji (`:robot_face:` or a unicode one), bullet or ticket id
  (`SHOP-12`, `[SHOP-12]`) before a label is ignored. Bold, links, mentions and
  `&lt;`-style entities are decoded first; a link keeps its URL beside its text.
- Every label but the agent's needs a `:` or `=` after it, or a backticked
  value straight after it, so "branch dev is red" in talk is not a field.
  `agent of Alice` needs neither. A `>` blockquote is read like plain text.
- A trailing signature line a tool adds ("Sent using …") is dropped.
- **Branch**: the backticked names in the branch field, else its first word.
  A trunk (`trunks`), a negation word or a 7-40 character hex string (a sha) is
  never a branch. A reply from the poster (the same bot, for a bot's post)
  that says ``branch `x` `` adds `x`. A reply clause is cut at its first
  negation, `overlap` or `neighbours` word. One declaration can name several
  branches.
- **Zone**: only backticked tokens are paths. A negation word (`not`,
  `without`, `except`, `no`) drops every path after it up to the next comma,
  semicolon or bracket, so `` `api/sav/`, not `api/rbac/` `` keeps the first.
- **Pull requests**: a URL counts only when it is
  `https://github.com/<org>/<a watched repo or alias>/pull/N`. Another
  organization's pull request, or an unknown repo, stays text and joins
  nothing. The declaration's own pull requests come only from the agent,
  branch, worktree and `pr` fields (`pr:`, `pull request:`) and from the
  poster's replies. A pull request named in `from`, `intent`, `neighbours` or
  the preamble is context: it joins nothing and never makes the declaration
  stale. To have a merged pull request close a declaration, write `PR: <link>`.

Every field a person wrote is kept under `quoted` with its author, date and
permalink. The author is the configured person's name when the poster is in
`people`, else the name in the agent field (`agent of Yara (Ops)` gives Yara),
else the Slack profile or bot name; the Slack id stays in `slack_user`. It is redacted with the same patterns as notes (`lib/secrets.tsv`) and cut
at 600 characters, and never turned into a computed fact.

### A team's own words

The defaults are English. A team that writes its notes in another language, or
with other field names, sets `labels` in the team file (top level, or inside
`slack`). Each key takes one word or a list; a key given replaces the default:

| Key | Default |
|---|---|
| `agent` | `agent of` |
| `branch` | `branch` |
| `worktree` | `worktree` |
| `zone` | `zone` |
| `intent` | `intent` |
| `neighbours` | `neighbours`, `neighbors` |
| `pr` | `pr`, `pull request` |
| `from` | `from` |
| `negations` | `not`, `without`, `except`, `no` |
| `overlap` | `overlap`, `overlaps`, `touches`, `conflicts with`, `same as`, `neighbour`, … |
| `signature` | `sent using`, `sent with`, `sent from`, `posted using`, `posted with` |

## How a declaration meets the work

`lib/now.jq` joins a declaration to work three ways: a pull request's body links
the declaration's permalink; the declaration (or a reply) links the pull request
by a URL as strict as above (own pull requests only); or a declared branch is the work's branch.
Declarations that join nothing are listed under "declared, not matched to any
work". That is not proof the work does not exist — only that nothing pushed to
GitHub matches what the note says.

Status, by the reading's clock:

- **done** — the done reaction is on the message. Done declarations are counted
  in `sources.slack.counts`, not listed.
- **stale** — one of its own pull requests was merged without the reaction, or
  nothing was said in its thread for 24 hours.
- **open** — anything else.

### People

When a person (not a bot) posts a declaration whose own branch or pull request
leads to exactly one GitHub login, their Slack id is recorded against that login
in `cache/now/people.json`. The configured `people` always win. An id that
leads to two logins, in one reading or across runs, is dropped for both and
learned again only once the answers agree. A branch is
matched against the previous reading, a pull request through one read-only
GitHub lookup of the pull requests declarations name (20 at most).

## Limits

- **One read per 120 seconds per machine.** Slack holds apps outside its
  Marketplace to roughly one history read a minute. A refresh inside that floor
  reuses the last reading of the channel: `reused: true`, the reason in
  `reused_reason`, and `read_epoch` still the original read. That is not an
  error; the reading says "Slack read N min ago".
- **429 is not retried.** The wait Slack asks for is kept, and every refresh
  before it ends reuses the last reading.
- **600 messages.** Three pages of 200 over `days`; past that the reading is
  marked `partial`.
- **Eight threads per read.** Only open declarations whose thread moved since
  the last read are fetched; what an unread thread said before is kept, and a
  declaration whose new replies were not read carries `replies_read.unread`.
- Work in someone else's organization, and notes in any other channel, are not
  seen.

## Files

| File | Holds |
|---|---|
| `cache/now/slack.json` | the last reading: `{ok, read_at, read_epoch, reused, reused_reason, channel, workspace_url, calls, backoff_until, partial, counts, declarations, people_learned}` (600) |
| `cache/now/people.json` | Slack ids matched to GitHub logins (600) |
| `$XDG_STATE_HOME/orgami/slack-read.json` | when this machine last read Slack, and any backoff |

The code is `lib/slack.sh` (calls) and `lib/slack.jq` (parsing). The tests are
`test/slack_test.sh`, against invented messages in `test/fixtures/now/slack/`.
