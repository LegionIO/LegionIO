<h1 align="center">LegionIO</h1>

<p align="center">
  <b>A modular Ruby framework for async jobs and AI infrastructure.</b><br>
  Start with a task engine that runs on zero infrastructure. Add LLM routing with
  measured context curation, an MCP server, RBAC, a knowledge store, or an experimental
  cognitive layer. Each is an independent gem. All of it is open source. Nothing is gated.
</p>

<p align="center">
  <a href="https://rubygems.org/gems/legionio"><img alt="Gem Version" src="https://img.shields.io/gem/v/legionio.svg"></a>
  <img alt="Ruby" src="https://img.shields.io/badge/ruby-%3E%3D%203.4-CC342D.svg">
  <img alt="License" src="https://img.shields.io/badge/license-Apache--2.0-blue.svg">
</p>

```bash
gem install legionio
LEGION_MODE=lite legionio start # no RabbitMQ, no Redis, no database required
```

## What this is

LegionIO is a distributed job engine. It runs tasks through RabbitMQ or
uses in-process dispatch in Lite mode. The host installs several Ruby gems
together. Deployment settings decide which services start.

| Layer | Gem | What it adds | Dependencies in this stack |
|---|---|---|---|
| Task engine | [legionio](https://github.com/LegionIO/LegionIO) | Task chains, scheduling, actors, CLI and REST API | Data, Apollo, GAIA, LLM and MCP |
| LLM gateway | [legion-llm](https://github.com/LegionIO/legion-llm) | Model routing, streaming, tool execution and context curation | MCP and the canonical LLM extension |
| MCP server | [legion-mcp](https://github.com/LegionIO/legion-mcp) | Exposes authorized tools over stdio or HTTP | Data and the MCP SDK |
| Knowledge store | [legion-apollo](https://github.com/LegionIO/legion-apollo) | Retrieval, embeddings and knowledge storage | Legion JSON, Logging and Settings |
| Access control | [legion-rbac](https://github.com/LegionIO/legion-rbac) | Permission policies | Legion JSON, Logging and Settings |
| Cognitive layer | [legion-gaia](https://github.com/LegionIO/legion-gaia) | Coordinates a person's observations, preferences and goals | LLM, Apollo, Data, Tick, Executive, Memory and other agentic extensions |

Each gemspec describes the packages installed with that gem. For example,
`legion-llm` depends on `legion-mcp`. MCP can serve tools without installing
the LLM gateway. This host release requires MCP 0.9.13 for structured tool-result
handling during discovery. Similarly, `legion-gaia` depends on `lex-agentic-memory`.
Memory can store evidence without importing GAIA. At runtime the host
connects these components. Tick submits eligible work to the job engine,
and Executive advances the goal.

There are no paid tiers, no enterprise editions, and no feature gates. RBAC, the audit
ledger, identity integration, and every operational control ship in the open-source
gems, because there is no commercial version for them to be held back for.

## The part most worth your skepticism budget: legion-llm

legion-llm is a proxy/gateway between AI clients and model backends, in the same
category as LiteLLM or OpenRouter, with one addition neither has: automatic context
curation for long agent sessions.

**Routing.** Every model is classified into a tier:
[`local(0) → direct(1) → fleet(2) → cloud(3) → frontier(4)`](https://github.com/LegionIO/legion-llm/blob/main/lib/legion/llm/router.rb).
Requests try the cheapest capable tier first and escalate on failure or capability
mismatch. A [health tracker](https://github.com/LegionIO/legion-llm/blob/main/lib/legion/llm/router/health_tracker.rb)
(300s window, 3 failures trips the circuit, 60s cooldown) keys availability per
provider instance, and a provider dying mid-stream fails over and continues the stream
rather than erroring the client.

**Curation.** After each turn (async, off the request path), the
[Curator](https://github.com/LegionIO/legion-llm/blob/main/lib/legion/llm/context/curator.rb)
shrinks accumulated history with six deterministic strategies: `strip_thinking`,
`distill_tool_result`, `fold_resolved_exchanges`, `evict_superseded`, `dedup_similar`,
and `drop_and_archive` (overflow goes to the knowledge store, not the trash).

**Measured, including where it does nothing.** Production ledger aggregates, all
requests, by conversation length:

| Turns | 1 | 2–3 | 4–5 | 6–9 | 10–19 | 20–49 | 50+ |
|-------|---|-----|-----|-----|-------|-------|-----|
| Reduction vs. naive full-history resend | -0.1% | 9.6% | 13.3% | 23.6% | 54.3% | 72.8% | **97.7%** |

Single-turn workloads gain nothing; long agent sessions go from an average 1.13M
naive tokens per turn to ~26K. The asymmetry is the point: curation doesn't make cheap
traffic cheaper, it bounds the runaway sessions where cost concentrates. Methodology,
baseline definition, raw numbers, and caveats:
[curation-production-metrics.md](https://github.com/LegionIO/legion-llm/blob/main/docs/curation-production-metrics.md).

Nine provider adapters exist today (Anthropic, OpenAI, Bedrock, Gemini, Vertex,
Azure Foundry, Ollama, vLLM, MLX), each its own gem built on the
[lex-llm](https://github.com/LegionIO/lex-llm) contract layer. lex-llm defines what a
provider is; legion-llm decides where traffic goes. Install only the adapters you use.

## The job engine

The original core, in production since before any of the AI layers existed:

- Task chains with conditions and transformations:
  `Task A → [condition] → Task B → [transform] → Task C`, with parallel fan-out.
- Eight actor types (subscription, poll, every, once, loop, singleton, nothing,
  absorber_dispatch) — see
  [lib/legion/extensions/actors/](https://github.com/LegionIO/LegionIO/tree/main/lib/legion/extensions/actors).
- Distributed cron scheduling with interval locking.
- A JSONL disk spool that buffers messages through AMQP outages.
- Scale by starting more processes; RabbitMQ distributes the work.

`LEGION_MODE=lite` swaps RabbitMQ for in-process pub/sub and Redis for an in-memory
cache. Every feature works; nothing external is required. This is the recommended way
to evaluate the framework, and it takes about five minutes.

## The experimental part, labeled as such

The `lex-agentic-*` gems provide runners and actors for memory, attention,
learning and other activities. The [Tick phase schedule](https://github.com/LegionIO/lex-tick/blob/main/lib/legion/extensions/tick/helpers/constants.rb)
depends on the current mode. A dormant heartbeat schedules only memory
consolidation, which can defer to a background actor. Imagination runs its
own dream timer independently. A completed heartbeat alone says nothing
about whether the agent learned from a conversation.

[Synapse](https://github.com/LegionIO/lex-synapse) also tracks how often task
chains succeed. Connections strengthen with successful use and decay when idle.

Use the [goal and workflow commands](#inspect-goal-research-and-synapse-reviews)
to check what the enabled components have recorded on a running node.

## Interfaces

```bash
legionio start               # the engine
legion chat                  # agentic REPL with tools, memory, subagents
legion task run http.request.get url:https://example.com
legion mcp                   # MCP server over stdio or streamable HTTP
curl http://localhost:4567/api/v1/tasks   # REST API (OpenAPI 3.1 spec in legionio-spec)
```

`legionio start --daemonize --pidfile /tmp/legion.pid` detaches and starts the
service in a fresh interpreter in the launch directory. Use it **instead of**
the foreground command. Check `/api/ready` before relying on the service;
the launcher exits before boot finishes. Stop it with `legionio stop --pidfile /tmp/legion.pid`.

MCP tools are discovered at runtime from installed extensions, so the tool
list reflects what your deployment can actually do.

### Route Codex and OMP to Astra through LegionIO

Install [lex-llm-openai 0.6.7 or later](https://github.com/LegionIO/lex-llm-openai/pull/17)
in the proxy's Ruby environment. On the **proxy host, as the OS user running
LegionIO**, sign in once. Add `--device` on a headless worker.

```sh
legionio connect chatgpt --instance personal
legionio connect status --provider chatgpt --instance personal
```

Choose a name distinct from your OpenAI API-key instances. The extension
stores and refreshes this login locally. Clients keep using their existing
LegionIO authorization. No Codex or OMP credentials are imported.

Merge the following into the proxy settings before discovery. TLS verification
is required. The subscription rejects fixed output limits and prompt-cache
breakpoints. **These settings apply to the entire daemon.** Use a dedicated
configuration if other routes require the default ceiling or cache markers.

```json
{
  "extensions": { "llm": { "ssl": { "verify": true } } },
  "llm": {
    "max_output_tokens": null,
    "prompt_caching": { "cache_system_prompt": false, "cache_conversation": false }
  }
}
```

Check `GET /api/llm/models/gpt-6.3-astra` on LegionIO after discovery. Look
for an offering with `provider_family` equal to `openai` and `provider_instance`
equal to `personal`. Use the exact ID published for your account. All three
headers below are hard constraints. A missing account or model fails the
request without switching to another login.

**Codex** uses `POST /v1/responses`. In the existing
[`model_providers.legionio` configuration](https://learn.chatgpt.com/docs/config-file/config-reference),
keep the LegionIO base URL ending in `/v1` and `wire_api = "responses"`.
Merge these entries into the provider's headers.

```toml
[model_providers.legionio.http_headers]
X-Legion-Provider = "openai"
X-Legion-Instance = "personal"
X-Legion-Model = "gpt-6.3-astra"
```

**OMP** can use either `openai-responses` or `openai-completions` with the
same LegionIO `/v1` base URL. Add these fields to the chosen
[model entry in `models.yml`](https://github.com/can1357/oh-my-pi/blob/v19.1.1/docs/models.md).
This keeps the pin local to that model.

```yaml
omitMaxOutputTokens: true
headers:
  X-Legion-Provider: openai
  X-Legion-Instance: personal
  X-Legion-Model: gpt-6.3-astra
```

Omit explicit token limits and sampling parameters. The Messages endpoint
requires `max_tokens`, which this subscription cannot honor.

Local status reports `missing`, `authenticated`, `expired_refreshable` or
`reauth_required` without refreshing credentials or probing model access.
Use `legionio connect disconnect chatgpt --instance personal` to remove only
that login. The same connection commands are available under `legion connect`.

### How GAIA recognizes a chat turn

When GAIA learning is enabled, the LLM routes use the human principal
established by the host. A caller label cannot establish or change that
identity. The interactive CLI keeps the existing request format. Text entered
at a terminal or in its editor sets `caller.source` to `cli`. Generated
prompts, piped input, headless requests and tool continuations set it to
`internal` so they do not count as new human turns. The local history setting
still controls automatic transcript saving.

The LLM routes use Rack's response completion callback to confirm delivery.
A provider returning an answer is insufficient. A failed write or client
disconnect must not count as a delivered response.

GAIA keeps the standing profile in the system prompt. Eligible turns can
receive a separate GAIA context block beside the current question. A
recommendation to check a rollback belongs to that question. A preference
for concise replies can remain in the profile. Replaying the exchange can
restore a still-authorized note to its original position. Curating away the
exchange removes its note, too. The stored human message remains unchanged.

On a committed human turn, `observed: true` means the contact was accepted.
Only a change in partner evidence earns `learned: true`. The
`evidence_changes` list identifies what changed. Check the Learning worker
result separately when `interpretation_status` is `queued`.

### Daemon tool calls

The CLI executes a nested tool request only when the daemon identifies a
pending client action and the tool was offered by the CLI. It validates the
entire batch before calling a tool. The assistant message and corresponding
tool results retain their original call IDs. Update both client and daemon
when moving from a server that combined completed and pending tool calls.

### Extension tool visibility

Bundled components inherit their parent’s `mcp_tools?` policy. A component
can declare its own policy, and a separately packaged extension keeps its
own defaults even when it shares a namespace. An intentionally public
runner can opt in and mark a specific function `mcp_exposed: true`.
Disabling the extension in settings takes precedence. Changing MCP
visibility leaves local jobs and the separate `remote_invocable?` policy
intact. Reload the host to rebuild the tool catalogues.

Request logs identify known private API routes, including `/v1/responses`.
The logger uses a route template or a broader label when the path contains
an identifier. It omits client and query details on those routes.

### Approve a local source for GAIA

Run the local service and the CLI as the same operating-system user with
the same settings directory. Start with a document you selected. Previewing
an explicit Markdown file or directory stays in the CLI and stores nothing.
`legionio coldstart ingest PATH` seeds the configured local agent's memory through
Coldstart's local instance API. It requires a valid nondefault Memory agent ID
in the existing extension settings and never falls back to shared storage or
a daemon request. `preview PATH` and `ingest PATH --dry-run` store nothing.
Omitting the path never searches the current directory. Approval and revocation
manage source permissions separately and never seed memory.

```shell
legionio coldstart preview ./guide.md
legionio coldstart ingest ./guide.md --approve
legionio ai gaia status --json
legionio coldstart ingest ./guide.md --revoke
```

The service supplies the active installation and verified human binding.
On a personal loopback listener with authentication off it uses the same
process principal as chat. With authentication enabled, supply the existing
`--identity-token-file` to the approval and revocation commands. Use `--port`
or `--tls` when the local listener requires it. A shared listener waits for
the person to authenticate. The host applies the project already bound to that person, when present.
These operations work with local storage alone.

Approval authorizes one Markdown or text revision as reference material.
For a separate release check, use a JSON file and `--purpose release_check`
on both commands. An optional `--expires-at` accepts an ISO 8601 timestamp
with a time zone. The command sends only the requested action to
`POST /api/coldstart/ingest`. A path, document, identity or scope in that
request is rejected. Knowledge keeps permission metadata in an owner-only
file under `.knowledge-sources` in the first settings directory. The default
directory is `~/.legionio/settings`.

GAIA rechecks permission and file revision before use. Reapprove an edited
or replaced file. Revocation takes effect on the next decision, even if the
document has already been removed. It applies only to the current person,
project, path, purpose and approved revision. Approved references can inform a first
conversation without counting as human observations. Installation progress
is available under `coldstart` in `legionio ai gaia status --json`.
`legionio coldstart status` reports the standalone command process.

Knowledge queries and retrieval use `extensions.knowledge.query.top_k`
when the caller omits `top_k` or sends `null`. Quality reports do the same
for `limit` using `extensions.knowledge.maintenance.quality_report_limit`.
For `POST /api/knowledge/status`, an explicit `path` takes priority over
`extensions.knowledge.corpus_path`, then the legacy
`knowledge.default_corpus_path` and `LEGION_CORPUS_PATH` settings.
The host still requires the process owner for access to local files.

### Search specific documents

Use `--source-labels` with one or more exact, case-sensitive filenames.
Quote each filename that contains spaces. `retrieve` returns passages.
`query` can also synthesize an answer from matching passages.

```shell
legionio knowledge retrieve "When should I water?" --source-labels garden.md --top-k 2
legionio knowledge query "When should I water?" --source-labels garden.md "West bed.md"
```

For `POST /api/knowledge/query` and `POST /api/knowledge/retrieve`, send
the filenames as an array in the request body.

```json
{ "question": "When should I water?", "source_labels": ["garden.md", "West bed.md"], "top_k": 2 }
```

Filtering requires LegionIO 1.9.70 or later and lex-knowledge 0.6.29 or
later. The CLI checks the daemon version before sending a scoped question.
The API rejects unsupported filtering with HTTP 503 and invalid lists
with HTTP 400. Omit `source_labels` to search all accessible sources.
The default limit is eight names. `extensions.knowledge.query.source_label_limit`
can lower it. Use filenames without directory paths. A missing match
returns no passages and skips synthesis.

### Test a GAIA partnership

Run `bundle exec ruby spec/support/gaia_client_restart.rb` from this checkout
to exercise the mounted proxy routes. The [client restart spec](spec/legion/api/gaia_client_restart_spec.rb)
uses the same isolated Unix socket, fixture provider and temporary SQLite
storage. It checks what the provider receives after restart without asking the
client to ingest a turn or acknowledge a response through a GAIA endpoint.

The JSON result pairs rollback with concise guidance and upgrade with
detailed guidance under `original`. The `swapped` pair reverses them.
The `replica` pair repeats them, and `corrected` shows upgrade with
detailed guidance. In the two `shared` cases, the available evidence
selects `fixture_replay` or `contract_diff`. The control has no method.

The 25 processes include a repeat with the same agent, owners and histories.
Check `shared.stale_contract.observed.choices` against
`shared.stale_sample.observed.choices`. Switching which source is stale
changes the method in both HTTP replies. Each person’s first check
keeps the focus learned from their history, either rollback or upgrade.
The fixture provider echoes guidance present in its request. This verifies
storage and HTTP delivery without evaluating a live model.

For a credential-free replay, run `bundle exec ruby scripts/gaia_partner_smoke.rb`
from this checkout with the sibling development bundle installed. The replays
use the fixture provider and registry factories in the adjacent `legion-llm/spec/support`
directory. They require a source checkout for those test fixtures. Each phase
uses a fresh process, synthetic signed identities, local SQLite and a fixture
provider. No daemon or external model is needed. The replay checks that
different histories change the next review after restart and that a
human correction changes only the intended preference.

The replay submits signed requests through `POST /v1/responses`. The proxy
selects the standing profile and current guidance. The check reads what the
provider received and waits for the Rack completion callback to confirm
delivery. The user’s question stays in its original block.

Use `bundle exec ruby scripts/gaia_partner_smoke.rb --timer` to check actual
scheduled work. A disposable lite service loads the tick actor and cognitive
extensions with no API listener or LLM. It must drain two turns, prepare one
rollback check while idle, continue ticking, and close the temporary store.
The first run checks that an unassigned worker receives neither successful
task credit nor a preparation. A fresh run grants one action to the synthetic
worker and verifies exactly one Executive completion and saved preparation.
It never drives the heartbeat manually.

To exercise multilingual conversations, run
`bundle exec ruby scripts/gaia_conversation_smoke.rb`. The isolated model
fixture supplies structured replies. The host and local gems validate human
ownership, interpret the conversation and resume goal work after a restart.
GAIA withholds a failed draft, revises it and verifies the result. The replay
then checks feedback and confirmed forgetting across another restart.
Quality in a particular language depends on the configured model.

Run `bundle exec ruby scripts/gaia_conversation_smoke.rb --rehearsal` to
replay seven synthetic Spanish turns with recorded responses from a local
MLX model. The replay makes no live model calls.

Use `bundle exec ruby scripts/gaia_conversation_smoke.rb --timer` to exercise
a scripted model with a real tick actor. It pauses and resumes pursuit,
checks that a foreground conversation can continue while GAIA plans, and
expects the actor to stop work once the person accepts the verified result.

Run `bundle exec ruby scripts/gaia_initiative_smoke.rb` to compare two
agents serving the same two synthetic people. Each person rates the initial
work differently on each agent. All four first encounters select
`diagnostic_questions`. On a new topic after restart, a helpful rating
leads to `diagnostic_questions` and an unhelpful rating to `checklist`.
Reversing the ratings across the two agents reverses those choices for
each person. The fixture model receives neither the vote nor the person’s
identity. The replay checks the selected excerpt in the assistant’s HTTP reply.

Use `bundle exec ruby scripts/gaia_owner_smoke.rb` to test the CLI's signed
requests to an isolated Rack host across five fresh processes. It verifies
that the owner can pause, correct and forget work across restarts and
that replaying an assistant message cannot create a human observation.

### Verify how earlier experience changes the next decision

These checks require the development bundle with Lex, Tasker, Scheduler,
Conditioner, Transformer, Synapse, Mind Growth and the GAIA extensions.
They use a scripted model, isolated SQLite databases, real jobs and fresh
Ruby processes. They leave the running daemon and its data alone.

- `bundle exec ruby scripts/gaia_workflow_smoke.rb` compares a fresh installation
  with one that saw two failed jobs. Only the second consults Synapse before
  drafting the checklist. The scheduled report closes the local failure
  episode. The Synapse prediction stays pending until a separate delivery
  on the enrolled workflow grades it. The grade survives a restart.
- `bundle exec ruby scripts/gaia_synapse_smoke.rb` sends the same signed
  `/v1/responses` requests to two installations. The owner rates a first
  result helpful on one and unhelpful on the other. After a restart one
  asks diagnostic questions and the other prepares a checklist. Both
  verify the work and record each completed follow-up once. A later request
  asks for the result. The test provider quotes the material that reached
  the prompt so the response can be checked against the verified work.
- `bundle exec ruby scripts/gaia_research_smoke.rb` imports different Markdown
  runbooks through Knowledge jobs. Given the same request after restart, one
  installation recommends an immediate rollback and the other checks again
  first. When the second Plexus reviewer shows how stale probes can mislead,
  the third installation calls for independent delivery logs. Each keeps its
  verified decision after another restart. One approved reference leads to
  two planning turns, three drafting turns and two verification turns.
  The review checks that withdrawal removes access. A shared listener
  cannot use the machine owner's documents. This check needs the sibling
  `lex-llm-plexus` checkout with per-review tool control.

### Select a project for GAIA

Project selection is optional. A binding in the daemon's settings ties one
short name to an existing owner and their stored project. A human process
with the canonical name `reader` on a loopback listener could use this entry.

```json
{
  "api": {
    "project_bindings": [
      { "principal_id": "system:reader", "name": "orchard", "project": "orchard-review" }
    ]
  }
}
```

Use the existing effective `requested_by.principal_id`. Authenticated logins
use an issuer-scoped or realm-scoped identifier. A display name or an
unqualified token subject cannot select that history. Keep the stored project
ID stable. Names use ASCII letters, digits, hyphens, periods and underscores,
start with a letter or digit and are limited to 128 characters.

To remove a binding, remove its entry from every contributing configuration
file and restart the host. Settings merges arrays across files. An empty array
in a later file does not clear an earlier assignment.

Send `X-Legion-Project: orchard` on an inference request and inspect the same
scope with the CLI. The response confirms the alias in that header. An
unknown or ambiguous name returns 403. The request body, prompt and query
cannot override the host binding.

```sh
bundle exec exe/legion gaia goals --project orchard --json
bundle exec exe/legion gaia review "$GOAL_ID" --stage work --project orchard
bundle exec exe/legionio dream --history --project orchard --json
```

Use the ID of a listed pursuit. The index shows IDs and progress, leaving
out drafts and source passages. The `mind` report still lists standing goals.
If research is unavailable, inspect the project's goal with
`legion gaia goal "$GOAL_ID" --project orchard`. The CLI checks the scope
of the returned goal before displaying research in text or JSON.

The same selector applies to Coldstart approvals, revocation, concept and
goal feedback. Before a change the CLI checks for project confirmation on
`HEAD /api/gaia/status`. This prevents an older service treating the change
as a standing edit. When enforcing RBAC, allow the check and the specific
routes in use.

### Inspect goal research and Synapse reviews

The daemon runs Tick and Executive as long as their extensions are active.
When GAIA has a supported need and an eligible action, she can plan, draft
and verify a result while idle. The CLI reads that work. It does not start
a goal or run another search.

```sh
bundle exec exe/legion gaia mind --json
bundle exec exe/legion gaia review "$GOAL_ID"
bundle exec exe/legion gaia review "$GOAL_ID" --stage work --json
```

Use a pursuit ID from `pursuits`. Each stage (`plan`, `work`, `verify`) shows
the attempts, rounds, questions, tool names, source identifiers, timings and
how the results were used. A stage can proceed without tools. Plan research
requires an approved reference. A verifier can request independent evidence.
The human, project and source permissions are checked again at review time.

For a source-backed conclusion the host checks the cited document revision
again using the active research owner. Knowledge 0.6.29 can return only
the cited passages for verification. The worker discards them if the owner
changes during the lookup. If a required source is missing, the proposal
cannot be presented as verified. Other goals can proceed without Knowledge.

Before enabling passage-by-passage checklists, upgrade all readers to
Memory 0.2.18, Language 0.1.48 and Executive 0.2.21. GAIA 0.13.24
writes the new display field only after review. Retain the readers
during a writer rollback because older Memory versions cannot read
that field.

The optional Tasker relationship starts a technical review when Executive
completes a goal with a verified `ready` result. Use Tasker 0.4.9 or later,
Synapse 0.4.54 or later and Executive 0.2.20 or later on the participating
nodes. Start the host so all three can register against the same catalog.
Use these commands on a host connected to that catalog.

```sh
bundle exec exe/legionio workflow gaia-review --status --json
bundle exec exe/legionio workflow gaia-review --enable --dry-run --json
bundle exec exe/legionio workflow gaia-review --enable --json
bundle exec exe/legionio workflow gaia-review --history --json
```

Enabling creates or reactivates `gaia.workflow.review` and enrolls that route
with Synapse. Repeating the command preserves the same IDs and cutoff. Only
newer goal tasks can trigger it. Use `--disable --dry-run` to preview stopping
the route, then `--disable` to stop new reviews and retain the history.

When the review is enabled, `--status` and `--history` report
`eligible_workflow_count`. Zero means there is no independent enrolled
workflow to observe. An empty `reviews` array means no verified review in
the displayed window.
A review with `measured: false` ran and found no qualifying independent
delivery. Synapse measures other enrolled relationships in the same tenant.
Configure the IDs of workflows you intend to measure in
`extensions.synapse.crystallize.relationship_ids`. Repeated failures can
produce a proposed check and a challenge. The next independent completion
grades that prediction. The review cannot score its own delivery. A
technical failure does not change the person's preferences.

A runner definition can opt into a bounded reason with
`outcome_code: { path: %i[gate_result reason], values: %w[generation_failed validation_failed] }`.
Only an enumerated code from the returned result is observed, never raw errors
or task bodies. Tasker 0.4.11 and Learning 0.1.23 preserve the code with a task ID,
attempt and opaque database/tenant scope. Upgrade those consumers before Core
1.9.82 workers. Private tasks remain excluded; diagnostic metadata is not an
independent verdict or a new repair authorization.

Use `bundle exec ruby scripts/gaia_workflow_smoke.rb` for a disposable
exercise of the installer, review, challenge and recovery. The example
creates its own work history. Its task IDs and grades stay in the test
database.

For local project validation, Mind Growth uses the installed Exec runner
and its approved project settings. The host development bundle recognizes
a compatible sibling `lex-exec` checkout. Automatic generation and execution
of generated specs require their own explicit settings.

For a capability inventory run `bundle exec exe/legionio ai mind-growth profile`.
The `health` command scores observed active extensions in the current process.
A fresh process can have no observations. Registration alone supplies no
fitness evidence. For workflow results, inspect the shared catalog with
`workflow gaia-review --history --json`. Check the predicted and observed
outcomes separately. A correct forecast can describe a failed delivery.

### Review a Mind Growth proposal

Run `bundle exec exe/legionio ai mind-growth status --json` from the same
installation. The command reads the configured local assessment without
starting a model call or a build. An optional `--config-dir` selects the
local configuration. A successful read can report a failed or unassessed
candidate. Look at the candidate ID, assessment, remaining checks, effect
and any held attempt. A static pass alone does not activate code.
With a configured reactor, `reactor` includes the controller and its bound
trial summaries. The CLI does not acquire leases. When the proposal cache
requires unresolved credentials, `proposal_cache` is `unavailable` and
`proposals` is null, not zero. Saved local receipts remain readable.
`GET /api/stats` shows the running reactor under `mind_growth` without
workspace paths, requests or proposal identities. `usage` lists the controller
first, then each bound trial. `complete: false` means the observed token count
is not a total. `waiting` identifies a scheduler with no runnable reservation.
`comparisons.changed_inputs` counts observed changes within unassessed pairs,
not improvements. `reported_gains` requires independently confirmed use.

The CLI reads the same extension switches as discovery. Omit an optional
switch to keep its default or set `enabled` to the Boolean `true`. The
strings `"true"` and `"false"` are invalid for this switch. If the Self
catalog is disabled, its absence does not erase a saved evaluation.

The status command can read a saved judgment without loading a model.
The text view identifies a missing capability inventory. With Mind Growth
0.3.25 or later, look for `measurement_effect` on a measured revision.
An interface can still fail the same check twice while losing individual
counts that used to pass. In that case `effect` is `unchanged` and
`measurement_effect` is `regressed`. Activation requires a separate
decision. The fitness table reports the visible invocation count alongside
the score. Health can start at a default value.

Use `legionio ai mind-growth proposals --json` to list visible proposals.
`history`, `report`, `approve` and `reject` use the same configured store.
Lite mode does not open an external cache. Owner approval can be unmeasured.
Only `cache_status: acknowledged` confirms that the cache accepted the
decision. Check it again in a fresh process when testing persistence.

A local `build ID` requires the approved build capability, an eligible proposal
and a configured project directory. Exec must be installed and unavailable
to remote and MCP callers. A successful check does not activate the extension.
`wire ID` checks registration in the current process. An explicit `--phase`
must match the registered phase. A CLI process cannot activate code in a
different process.

### Scheduled GitHub reviews

Use the registered `github.technical.eval` relationship to follow engineering
evidence independently of a person's preferences. Each configured repository
gets a Scheduler entry. Tasker delivers accepted changes to Eval. Synapse
links the source task, evaluation and any review to the same tenant.

Start the daemon with GitHub 0.3.13, Scheduler 0.4.5, Tasker 0.4.9,
Eval 0.3.26 and Synapse 0.4.54 or compatible later versions on the workers.
Enable `extensions.github.technical_events.enabled` and
`extensions.eval.canary.enabled`. Set
`extensions.github.technical_events.only` to `true` for a collector-only
installation. List independent projects under
`extensions.github.technical_events.repositories`. Use
`excluded_changes` for additional entries such as `LegionIO/LegionIO#265`.
The collector needs normal GitHub read access to the chosen repositories.

Run these commands from a host connected to the registered task catalog.

```sh
bundle exec exe/legionio workflow github-eval --enable --dry-run --json
bundle exec exe/legionio workflow github-eval --enable --json
bundle exec exe/legionio workflow github-eval --status --json
bundle exec exe/legionio workflow github-eval --history --limit 50 --json
```

Review the preview before enabling. Repeating the command reconciles the
managed schedules without resetting the evidence. Set
`extensions.github.technical_events.overlap_policy` to `forbid` to wait for
prior work or `allow_one_stale` to allow one later slot after a stale queued
delivery. `extensions.scheduler.stale_queue_after_seconds` controls the
minimum age. Preview changes before applying them. To stop future collection,
preview with `--disable --dry-run`, then run with `--disable`.

A completed poll proves collection only. Look for an evaluation task, its
status and a signal ID. Open issues and missing required checks cannot count
as success. Earlier failures on a recovered change remain historical evidence.
To review predictions about resolution, also enable the GAIA review described
above. In `issue_reviews`, distinguish a pending forecast from a graded one
and verify the specific closing change before using it as a reference.

### Local GAIA and authenticated deployments

Run the host from this checkout with Bundler. When adjacent GAIA, Mesh, Apollo
and agentic extensions are present, the development bundle resolves them locally.
The API defaults to loopback with authentication off. GAIA uses the human
identity of the running process for personal routes. Its local SQLite store
can recover the history on restart without a shared database lookup.

The following permissions apply to deployments with authentication enabled.

With RBAC enforcement, unmapped routes are denied. Check the test daemon's
`rbac.route_permissions` for each operation in use. The table lists the
exact routes for the CLI and the replay. Each `*` matches one ID segment.

| Operation | Route permissions |
| --- | --- |
| Chat | `POST /api/llm/inference` for interactive chat, `POST /api/gaia/ingest` and `POST /v1/responses` for the replay |
| Inspect | `GET /api/gaia/mind`, `GET /api/gaia/concepts`, `GET /api/gaia/concepts/*`, `GET /api/gaia/goals`, `GET /api/gaia/goals/*` |
| Inspect research | `GET /api/gaia/goals/*/review` and `GET /api/gaia/goals/*/review/*` with `read` on `gaia/goals` |
| Give feedback | `POST /api/gaia/concepts/*/feedback`, `POST /api/gaia/goals/*/feedback` |
| Forget a concept | `DELETE /api/gaia/concepts/*` |
| Request and inspect a review | `POST /api/gaia/dream`, `GET /api/gaia/dream`, `GET /api/gaia/mind` |

Chat also requires the `use` action on `llm/pipeline`. For the default
role resolution mode, verify that the human has that grant in the active
role assignment store. This is the database when available, otherwise
`rbac.static_assignments`. A human login alone grants no such permission.

Scheduled work uses a separate `worker` principal with the installation’s
GAIA agent ID. With RBAC enforcement, assign only the `execute` permissions
the worker needs. Executive goal advancement uses
`runners/agentic/executive/runners/goals/advance`. Language dream review
uses `runners/agentic/language/runners/dream/review`. These permissions also
apply in lite mode. Human chat can still run without a worker assignment,
but an unassigned worker cannot perform those jobs.

The timer replay configures a synthetic assignment inside its temporary
process. It does not change the daemon or its permissions.

The optional `POST /api/channels/slack/webhook` route requires a running
Slack adapter, `gaia.channels.slack.enabled`, a configured
`gaia.channels.slack.signing_secret` and a valid Slack signature on the
original request body. Host authentication and route permissions still
apply. A Slack signature alone cannot satisfy a separate host login requirement.
GAIA accepts original text from a human in a one-to-one direct message.
The webhook acknowledges the event without generating a chat reply.

A local daemon on `127.0.0.1:4567` with API authentication off uses the named
human running the process for both conversation and GAIA owner commands.
Run `bundle exec legion gaia mind --json` directly. Local clients share that
person's history. Worker, service and anonymous identities have no personal history.

For a daemon that requires authentication, supply an unexpired human Legion
JWT in an owner-only regular file. Pass its path with `--identity-token-file`.
Use `--tls` for non-loopback hosts.

Interactive chat sends the token in the Authorization header to the configured
LLM daemon. Use an HTTPS daemon URL outside loopback. Start a new conversation
when changing credentials.

```sh
bundle exec legion chat interactive --identity-token-file "$TOKEN_FILE"
bundle exec legion gaia mind --identity-token-file "$TOKEN_FILE" --json
bundle exec legion gaia feedback "$GOAL_ID" resolved --evidence-id "$FEEDBACK_ID" --identity-token-file "$TOKEN_FILE"
```

Only mark a goal resolved after checking the actual result. Read `GOAL_ID`
from your report. Use a fresh `FEEDBACK_ID` per outcome and reuse it on retries.
The GAIA commands are also available under `legionio ai gaia`.

For a local check, submit a recurring problem in two signed GAIA turns,
then inspect the selected goal and its evidence. Restart the daemon with the same
agent identity and database and check again. A different authenticated subject
should have no access to the first person's report. Human ownership is derived
from the credential issuer, tenant or realm, and exact subject. A missing profile
returns HTTP 409. Local history settings do not guarantee that a provider or
audit sink omits a turn. Only submit original human text for learning.

### Inspect and correct what GAIA learned

With `gaia.learning.understand_conversations` and `gaia.learning.pursue_goals`
enabled, GAIA uses `Legion::LLM.structured` as the `gaia:mind` service.
Configure a provider that supports structured output and grant that service
permission to use `llm/pipeline` when RBAC is active. Standard routing, audit
and metering settings apply. Tick submits due steps to the Executive runner.
The offline parser remains available while the LLM is stopped.
A past assistant reply can supply context only when the server can match a
delivered reply to your current conversation.
It cannot create a human instruction or authorize an action.

List your standing concepts and tentative hypotheses, then use an ID from
that list for the specific operation you want. The correction command reads
one UTF-8 line of up to 320 bytes with terminal echo disabled. You can also
redirect standard input from a private file. Keep correction text out of
command arguments. Each mutation accepts an optional `--evidence-id`.

```sh
bundle exec legion gaia concepts --limit 20 --identity-token-file "$TOKEN_FILE"
bundle exec legion gaia concept "$CONCEPT_ID" --identity-token-file "$TOKEN_FILE" --json
bundle exec legion gaia confirm "$CONCEPT_ID" --identity-token-file "$TOKEN_FILE"
bundle exec legion gaia correct "$CONCEPT_ID" --identity-token-file "$TOKEN_FILE"
bundle exec legion gaia reject "$CONCEPT_ID" --identity-token-file "$TOKEN_FILE"
bundle exec legion gaia forget "$CONCEPT_ID" --confirm --identity-token-file "$TOKEN_FILE"
```

These are alternatives. Confirm a tentative item, replace an incorrect one,
reject a claim or explicitly forget an item. After a correction, refresh the
list before using its ID again. Forgetting acts on GAIA's private learned state.
It does not erase separately saved CLI sessions or an external provider's history.
New CLI transcripts and newly created session directories are owner-only.
Existing file and directory permissions stay unchanged.

### Request a dream review

Run `legionio dream --history` to read recent narration for the current person
and project. Add `--json` for timestamps, sources and evidence categories.
Reading history leaves the review schedule unchanged. Use `--wait` only
when requesting a new review.

When a dream produces a learning goal, `legion gaia mind` shows the question,
what could change GAIA’s interpretation, and the next action. Only a relevant
conversation can put that question to the person. An unanswered question
remains separate from established preferences and active work.

Use `legionio dream` or `/dream` in local chat. GAIA checks the current
person, project, idle time and budget through the same scheduler used for
automatic reviews. A request can be `queued`, `not_due` or `unavailable`.
Check `legion gaia mind` for the latest review outcome.

In an interactive local terminal, the chat tool `legion.trigger_dream`
uses the same owner client and chat permissions. Its `trigger` action
requests a review. Its `journal` action returns status and timing only.
Unbound, headless and remote sessions cannot use this tool.

On a listener requiring human authentication, use
`legionio dream --identity-token-file "$TOKEN_FILE"`. Add `--tls` off
loopback. Use `--json` for a receipt or `--wait` to watch the owner report
after queueing. The default wait is 300 seconds, polling once a second.
Configure the client’s `gaia.channels.cli.review_wait_timeout` and
`gaia.channels.cli.review_poll_interval` in seconds. Both must be
positive and finite, with the interval no longer than the wait. A queued
or narrating attempt is still in progress. A deferred review, unavailable
service or timeout exits with a nonzero status.

### Inspect work and stop a goal

Run `legion gaia mind` or `legionio ai gaia mind` for current goals and
recent activity. The report shows the last dream review and time, the next
review or wait reason, and work still pending. When the host supplies a
project, its activity is separate from standing goals and decisions.

For the original fields, run `legion gaia mind --json`. Inspect
`activity.dream.last_outcome`, `last_attempt_at`, `next_due_at` and
`reason`. Under `activity.work`, look for `pending_measurements` and the
selected `focus` and `method` when available.

The understanding summary shows the latest interpretation status, why a
fallback ran and how many turns used each path. A `partial` status means
that GAIA could not verify every proposed change. The `goal` command explains
why GAIA chose the work and shows its steps, number of constraints, replans,
verification criteria and any verified artifact. Check the result yourself
before relying on it. Choose one feedback outcome per event.

Use a `GOAL_ID` from `goals` for a standing goal. For feedback on a
reviewed result, pick a `PURSUIT_ID` from `pursuits` with status `ready`
and stage `feedback`. Confirm that `verified` is true and open the work.
Only rate a result you can review. If its evidence has expired, the CLI
withholds the draft and shows whether a retry is available.

```sh
bundle exec legion gaia goal "$GOAL_ID" --identity-token-file "$TOKEN_FILE"
bundle exec legion gaia goal "$PURSUIT_ID" --identity-token-file "$TOKEN_FILE"
bundle exec legion gaia feedback "$PURSUIT_ID" helpful --identity-token-file "$TOKEN_FILE"
bundle exec legion gaia feedback "$PURSUIT_ID" cancelled --identity-token-file "$TOKEN_FILE"
bundle exec legion gaia feedback "$PURSUIT_ID" forgotten --confirm --identity-token-file "$TOKEN_FILE"
```

Use `helpful` or `unhelpful` to judge a result and `cancelled` to stop further
work on a pursuit. The owner can use `retry` on blocked work. A retry respects
the existing work budget. `resolved`, `abandoned` and `disconfirmed` remain available
for applicable goals. Only `forgotten` requests forgetting and requires
`--confirm`. The CLI never accepts a partner identity or project name as proof
of ownership. Private operations always use the authenticated person's scope.

### Resolve a pending forget request

When a conversation suggests forgetting a concept or pursuit, GAIA puts its
use on hold. Look for `forget_pending: true` in `concepts` or in the
`pursuits` array of `legion gaia mind --json`. Check the ID before choosing
the matching command to keep the item.

```sh
bundle exec legion gaia keep "$CONCEPT_ID" --identity-token-file "$TOKEN_FILE"
bundle exec legion gaia feedback "$PURSUIT_ID" kept --identity-token-file "$TOKEN_FILE"
```

To delete it, use the corresponding `forget` or `feedback ... forgotten`
command above with `--confirm`. A model suggestion cannot confirm deletion.
Confirming a hypothesis and keeping a held item are separate actions.
When a held concept pauses a dependent goal, resolve the concept first.
The paused goal does not offer its own keep action or display the artifact.

### Nested extension loading

Each installed LEX owns its loading phase, even when another gem defines its
parent namespace. For example, loading `lex-llm` leaves Ledger for its own
entry point so retention settings exist before consumers start.

Identity providers load in phase 0. Other extensions use
`extensions.default_phase` (1) unless their category specifies a phase.
After a successful drain, the host reads the installed packages and the
`extensions.agentic.allowed` and `extensions.agentic.blocked` lists again.
An empty allowlist excludes every agentic package.

The host prepares subscriptions in parallel and activates them in order.
`transport.subscription_pool_size` defaults to 16 workers and
`transport.subscription_prepare_timeout` defaults to 30 seconds. Lite mode
registers the callback on its in-process queue during activation.

The host builds bundled runner and actor modules under their parent gem.
They inherit the parent's `remote_invocable?` default unless they override it.
A local-only parent keeps its timers and explicitly declared subscriptions
without generating a RabbitMQ consumer for each runner. A sibling checkout of
`lex-agentic-imagination` is picked up by the same local Gemfile list as the
other agentic extensions.

### Configure agentic extensions

Extension defaults load into their own namespaces. Move existing overrides before upgrading.
The host leaves the operator's files unchanged. Explicit values, including `false`, zero and
empty lists, take precedence over defaults on startup and reload.

| Setting | Configuration path |
|---|---|
| Heartbeat cadence in seconds | `extensions.tick.heartbeat_interval` |
| Trace store, snapshots, agent and tenant scope | `extensions.agentic.memory` |
| Forecasts and learning preferences | `extensions.agentic.learning` |
| Containment and archive policy | `extensions.extinction` |
| Screening, redaction and embedding thresholds | `extensions.privatecore` |
| Peer capabilities | `extensions.mesh.capabilities` |

GAIA keeps its own runtime settings under `gaia`. Configure a stable agent ID
and tenant scope for the memory store where required. Set the extension options
directly instead of relying on legacy top-level settings to populate them.

Mesh uses the active host client name for both the peer queue and preference
responses. The host refreshes that name when an identity provider binds or
upgrades the process identity. A separate Mesh setting cannot override it.

### Check host readiness

If a local test node lacks the shared database schema, it can still open its
enabled local store. Disabled local storage stays disabled. The host checks
GAIA readiness after startup and lets outstanding writes drain before closing
the store. If GAIA cannot finish within the bounded drain window, the host
reports incomplete shutdown or reload and leaves shared services open.

Shutdown and reload first set `client.shutting_down` so background work can
finish its current checkpoint. GAIA keeps a failed final tracker write available
for the next attempt. The host cancels new ticks and waits for admitted
`Every`, `Poll`, `Once` and `Loop` callbacks, subscription deliveries and queued
local jobs. They share the `extensions.shutdown_timeout` limit, which must be
a positive number of seconds. Tools and storage stay available until work
finishes. A subscription can acknowledge an admitted delivery before closing
its channel. A successful reload starts with fresh discovery and dispatch.

An incomplete call returns `{ stopped: false, quiescing: true, component: :extensions }`
for outstanding extension work, `:gaia` for GAIA work or `:service` when another
lifecycle call is active. An embedded host can retry the same operation to
finish the drain. The CLI reports incomplete shutdown with exit status 1.

## Verify the claims yourself

Every number above is reproducible from public source. A few one-liners:

```bash
# tick and dream phase counts (16 and 10)
git clone https://github.com/LegionIO/lex-tick && \
  grep -A20 'PHASES = ' lex-tick/lib/legion/extensions/tick/helpers/constants.rb

# legion-llm test surface (269 spec files, ~3,050 examples)
git clone https://github.com/LegionIO/legion-llm && \
  find legion-llm/spec -name '*_spec.rb' | wc -l

# router tiers and circuit-breaker defaults
grep -n 'TIER_RANK\|failure_threshold' legion-llm/lib/legion/llm/router.rb \
  legion-llm/lib/legion/llm/router/health_tracker.rb
```

Engineering docs are public in each repo, including the
[router design doc](https://github.com/LegionIO/legion-llm/tree/main/docs/work/planning)
and the [debugging methodology](https://github.com/LegionIO/legion-llm/blob/main/docs/work/planning/nxn-debugging-method.md)
the routing layer is held to. They are the most accurate picture of how this project
is actually built.

## Project status, honestly

LegionIO is built primarily by one engineer, with a disciplined process: PR-based flow,
CI on every repo, RSpec and RuboCop green before merge, conventional commits. The
GitHub org dates to 2018 (the job engine's first life); the AI platform is a 2025–2026
rebuild, which is why most public repos are young. It runs production workloads daily.
It is early, it is small, and the code is real. Read the source before betting on it —
that's what it's there for.

The commit history shows the shape plainly: a 2018-era org, early gems from 2019, and an intense 2025–2026 rebuild sprint. That rebuild was heavily AI-assisted — and the LLM traffic behind it was routed through LegionIO itself, which means the production metrics published here are largely the workload of building the thing they describe. The 1:1 test-to-code ratio, PR-gated flow, and conventional commits are what make that velocity safe; the audit ledger is its receipt trail.

LegionIO is also published through [Optum Open Source](https://github.com/Optum/LegionIO), where it first shipped publicly; this org is the active development home, and updates are periodically merged back upstream. The enterprise provenance is why a framework this young ships RBAC, an audit ledger, and identity integration — a real production deployment required them.

## Requirements

- Ruby >= 3.4
- Nothing else in lite mode. Full mode: RabbitMQ; optional PostgreSQL/MySQL/SQLite,
  Redis/Memcached, HashiCorp Vault.

## License

Core framework: [Apache-2.0](https://www.apache.org/licenses/LICENSE-2.0).
Extensions: [MIT](https://opensource.org/licenses/MIT).
