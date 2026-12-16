# How to map dependencies between repositories in a GitHub organization

orgami scans every repo in a GitHub organization and maps which ones reference, call and deploy alongside each other, each edge citing the file and line.

## Why is it hard to see which repos depend on each other?

In a GitHub organization each repository is its own island. The frontend reads
an API URL from an environment variable. A worker publishes an image that a
deploy file in another repo pulls. Two services read the same `STRIPE_WEBHOOK_SECRET`.
None of that is in one place, and none of it is in GitHub's repository list.

On a small team the picture lives in one or two heads. A new hire, or a coding
agent opened in one checkout, has to rebuild it by reading.

## What are the usual ways to map microservice dependencies across repos?

**Draw a diagram by hand.** Quick to start, and correct on the day it is drawn.
Nothing updates it when a service moves, and nothing tells the reader which
arrows are still true.

**Run a service catalog.** Tools like Backstage build a catalog from descriptor
files that each repo maintains. That works when someone owns the descriptors.
On a team with nobody in that role, they drift the same way the diagram does.
See [backstage-alternative.md](backstage-alternative.md).

**Use GitHub's dependency graph.** It reads package manifests and lockfiles. It
shows which packages a repo uses, and is good at that. It does not cover a
service calling another service over HTTP, a shared environment variable, or
where something deploys.

**Use tracing or observability.** Distributed tracing shows which services
actually talk at runtime, which no static reading can. It needs instrumentation
in every service, and it only shows traffic that happened while it was
watching. It does not say how to run a repo or where it is configured to
deploy.

Each approach covers part of the question. The gap is a map built from the code
itself, current, where every arrow can be checked.

## How does orgami map dependencies between repos?

`orgami scan` shallow-clones every non-archived, non-fork repo in the
organization and pattern-matches what is committed. The result is
`map/graph.json`, a flat list of nodes and edges. Every edge carries the
`file:line` it came from.

```bash
orgami scan              # clone every repo in parallel, rebuild the map
orgami scan --jobs 4     # eight at a time by default
```

What it looks for, in short (the full table is in [map.md](map.md)):

- **Repo-to-repo links.** `github.com/org/other`, `ghcr.io/org/other`,
  `@org/other`, and dependency manifests that name a sibling repo.
- **Deployment.** GitHub Actions workflows, `Dockerfile`, Kamal, `fly.toml`,
  `vercel.json`, `wrangler.toml`, Terraform, Kubernetes manifests, Helm charts
  and more.
- **Hosts and endpoints.** Kamal servers, Fly app names, Cloudflare routes,
  Kubernetes host lines, `.env.example`.
- **Backing services.** Compose images, and `*_URL` or `*_HOST` names in every
  `.env.example`.
- **What a repo serves.** Express, Nest, Fastify, Next.js, Flask, FastAPI and
  Rails routes, and Parse cloud functions.
- **What a repo calls.** Literal URLs in source, matched against the hosts other
  repos declare as their own.
- **Shared contracts.** Distinctive environment variables read by more than one
  repo.

A monorepo is read package by package.

## Which edges are facts and which are inferred?

Most edges are *extracted*: a literal string in a committed file, with the
`file:line` you can open. `uses`, `deploys-to`, `depends-on`, `reaches` and
`references` are all extracted.

A few are *inferred*, resolved by matching one repo's reading against another's:

- `calls`: a repo's literal URL matched a host exactly one other repo claims.
- `shares-config`: two repos read the same distinctive environment variable. A
  generic name such as `DATABASE_URL` makes no edge.
- `changes-with`: two repos keep landing pull requests in the same week, by
  more than one author. This is correlation, not dependency.

Every edge says which it is in a `confidence` field. In `ARCHITECTURE.md` an
inferred edge is a dotted arrow; in the terminal it is prefixed `~`; in
`graph.html` it is a dashed line you can switch off.

## What can orgami not see?

What the scan cannot see, it does not invent. Services wired together by
runtime environment variables, a service mesh or a shared gateway leave no
trace in a repository. So a missing edge means "not found in committed
configuration", never "not connected".

The scan is configuration, not traffic. `orgami live` asks Vercel, Fly and AWS
what is actually running, as a separate reading with its own age. See
[live.md](live.md).

## How do I query the map?

```bash
orgami query billing-api          # one node and both directions of its edges
orgami query billing-api --json   # the same, as one object
orgami view                       # the map, repos, notes and recaps in the terminal
orgami html                       # map/graph.html, force-directed, one offline file
orgami doc                        # render map/ARCHITECTURE.md with mermaid diagrams
```

The JSON keeps the evidence and confidence on every edge:

```bash
orgami query thruster --json | jq '.edges.out[] | select(.kind == "deploys-to")'
```

```json
{ "to": "host:api.example.com", "kind": "deploys-to",
  "evidence": "config/deploy.yml:12", "confidence": "extracted" }
```

For code-level links, `orgami depth` parses every file with tree-sitter and adds
`imports` edges where an import really names a sibling repo. It is optional and
needs Python. See [depth.md](depth.md).

## How do I start?

```bash
curl -fsSL https://raw.githubusercontent.com/Oldault/orgami/main/bootstrap.sh | bash
gh auth login
orgami init demo --org honojs --no-docs && orgami scan && orgami query hono
```

That maps a public organization in about two minutes. Run `orgami init` with no
arguments to map your own. See [install.md](install.md).

## FAQ

### Does orgami read the source code or only config files?

Both, with patterns rather than a parser. It reads deployment and config files,
`.env.example`, dependency manifests, route definitions and literal URLs in
source. `orgami depth` adds a real parse for symbols and imports.

### Is `changes-with` a dependency?

No. It means two repos keep landing pull requests in the same week, by more than
one author. It is labelled as correlation and marked inferred, but it shows a
blast radius a static scan cannot.

### How do I keep the map current?

`orgami weekly` runs pull, report, scan, doc and publish in sequence, and
`orgami schedule` puts it on a systemd user timer, a launchd agent or a cron
line.
