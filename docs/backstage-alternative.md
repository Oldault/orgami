# orgami vs Backstage

orgami is a lightweight Backstage alternative: it maps a GitHub organization from what is already committed, with no YAML to keep and nothing to host.

## What is Backstage?

Backstage is Spotify's open-source developer portal, now a CNCF project. Its
core is a software catalog. Each repository describes itself in a
`catalog-info.yaml` file: the component, its owner, its system, the APIs it
provides and consumes. Backstage reads those files and builds the catalog from
them.

Around the catalog sits a large plugin ecosystem, TechDocs for documentation
written next to the code, and scaffolder templates that create a new service
from a form. It runs as a Node.js application with a database behind it, and a
production install is usually owned by a platform team that upgrades it, writes
plugins and keeps the descriptor files honest.

## What is orgami?

orgami is a bash CLI that maps every repository in a GitHub organization: what
each one is, how to run and test it, what it talks to and where it deploys. It
reads what is already committed, so there is no descriptor file to write. Every
edge in the map carries the `file:line` it came from.

It is built for the size of team where everyone touches everything: no
architect holding the diagram, no wiki that survived the last three months, and
a new hire or a coding agent expected to be useful on day one. The map is plain
files on disk. There is no daemon, no database and no server.

## How do orgami and Backstage compare?

| | Backstage | orgami |
|---|---|---|
| Where the catalog comes from | `catalog-info.yaml` files people write and maintain | what is already committed: workflows, Dockerfiles, `fly.toml`, `.env.example`, manifests, routes |
| Evidence for a relationship | whatever the descriptor declares | the `file:line` it came from, marked extracted or inferred |
| What runs it | a hosted Node.js app and a database | bash, `gh`, `jq`, `fzf`, `gum`, and a timer |
| Interface | a web portal | a terminal view, `orgami query`, and one static HTML page from `orgami web` |
| Extending it | plugins | none; the map is JSON and markdown on disk |
| Creating new services | scaffolder templates | not covered |
| Docs | TechDocs | `ARCHITECTURE.md`, per-repo cards, runbooks, `CONVENTIONS.md`, `DECISIONS.md`, generated |
| Coding agents | not its focus | session-start context in Claude Code and Cursor, an MCP server for other clients |
| Team memory | not part of the core catalog | `orgami note`, read by every agent at session start |
| Who runs it | usually a platform team | whoever ran `orgami init`; the rest of the team runs `orgami join` |

## When is Backstage the better choice?

Backstage is the better choice when the organization is large enough that a
portal is a product in its own right.

- **Hundreds of engineers.** A web portal with search, ownership and team pages
  serves people who will never open a terminal tool for this.
- **You need the plugin ecosystem.** If you want CI status, on-call, cost and
  security findings in one UI, Backstage already has plugins for many of them.
- **Self-service scaffolding.** Templates that create a repository, wire CI and
  register the service are something orgami does not do at all.
- **Declared ownership.** A catalog where every component names its owning team
  is a deliberate record. orgami does not have an ownership model.
- **You already have a platform team.** The cost of running Backstage is mostly
  people. If they exist, it is a reasonable use of them.

## When does orgami fit?

orgami fits when nobody's job is to keep a catalog current, which is most small
teams.

- **No YAML to maintain.** The map comes from deploy configuration, compose
  files, `.env.example`, dependency manifests and source. A descriptor file
  that nobody updates is wrong in a way the reader cannot see; a `file:line`
  can be opened.
- **Claims you can check.** Most edges are extracted from a literal string in a
  committed file. A few are inferred, such as two repos reading the same
  environment variable, and every view marks them. A missing edge means "not
  found in committed configuration", never "not connected".
- **Nothing to host.** Install, sign in with `gh`, run `orgami init`. The map,
  the weekly recap and the notes are plain files that diff cleanly in git.
- **Coding agents are the main reader.** Opening Claude Code or Cursor in a
  mapped checkout puts the repo's stack, commands, linked repos and team notes
  into the session. See [agents.md](agents.md).
- **More than a catalog.** Weekly and daily digests where `jq` computes every
  number, a team memory, playbooks, a reading of what is deployed and what the
  org pays for. See [map.md](map.md).

orgami cannot see what is not in a repository. Services wired together by
runtime environment variables, a service mesh or a shared gateway leave no
trace in committed files, so they do not appear in the map.

## How do I try orgami?

On macOS, Linux or WSL:

```bash
curl -fsSL https://raw.githubusercontent.com/Oldault/orgami/main/bootstrap.sh | bash
gh auth login
orgami init
```

To see it on a public organization first:

```bash
orgami init demo --org honojs --no-docs && orgami scan && orgami brief hono
```

Installing by hand, Windows, and pinning a team to a release are in
[install.md](install.md). [testing.md](testing.md) is the fifteen-minute
version of a trial.

## FAQ

### Can orgami read Backstage `catalog-info.yaml` files?

The docs do not list `catalog-info.yaml` among the files the scan reads. orgami
builds its map from deployment, configuration, manifest and source files. See
the full list in [map.md](map.md).

### Does orgami need a server or a database?

No. It is bash and plain files under `~/.orgami/<company>/`. `orgami web` writes
one static HTML file, and nothing listens on a port. `orgami mcp` and
`orgami depth` are optional and need `python3`.

### Does orgami work with GitLab or Bitbucket?

orgami maps GitHub organizations, not personal accounts, and reads them through
a signed-in `gh`. Other hosts are not supported.
