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
LEGION_MODE=lite legion start   # no RabbitMQ, no Redis, no database required
```

## What this is

LegionIO is a distributed async job engine (RabbitMQ-backed, in the Sidekiq/Celery
family) that chains tasks into dependency graphs, plus a set of optional layers that
install as separate gems:

| Layer | Gem | What it adds | Requires |
|-------|-----|--------------|----------|
| Task engine | [legionio](https://github.com/LegionIO/LegionIO) | Task chains, scheduling, 8 actor types, CLI, REST API | nothing (lite mode) |
| LLM gateway | [legion-llm](https://github.com/LegionIO/legion-llm) | Any-client-to-any-provider routing, tiered escalation, mid-stream failover, context curation, fleet dispatch to pooled workstation GPUs | usable standalone |
| MCP server | [legion-mcp](https://github.com/LegionIO/legion-mcp) | Exposes tasks and extensions as MCP tools (stdio or HTTP) | legion-llm |
| Knowledge store | [legion-apollo](https://github.com/LegionIO/legion-apollo) | RAG retrieval, embeddings, confidence-decayed knowledge | activated by lex-apollo / lex-knowledge |
| Access control | [legion-rbac](https://github.com/LegionIO/legion-rbac) | Vault-style flat policies | usable standalone |
| Cognitive layer | [legion-gaia](https://github.com/LegionIO/legion-gaia) | Experimental: tick-cycle scheduling over agentic extensions | see "The experimental part" below |

The composition rules are simple and enforced by gemspecs, not documentation: every
layer is optional, dependencies between layers are declared where they exist
(legion-mcp depends on legion-llm; Apollo does little until a lex-* extension activates
it), and installing a core gem you don't use adds a contract, not overhead. You can run
the LLM gateway without the task engine, the task engine without any AI, or the whole
stack together.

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

The `lex-agentic-*` gems are a research layer: 16 gems containing 369 actor and runner
modules that model cognition-inspired behaviors on top of the job engine. The honest
mechanical description is that each is a scheduled job or subscription that adjusts
persistent state. The interesting research idea is what that state does: task-routing
connections strengthen when chains succeed and
[decay](https://github.com/LegionIO/lex-synapse) when unused, so frequently-successful
paths get cheaper to select. A
[16-phase tick cycle](https://github.com/LegionIO/lex-tick/blob/main/lib/legion/extensions/tick/helpers/constants.rb)
schedules this work in budgeted modes (dormant 0.2s, sentinel 0.5s, full 5.0s), and a
10-phase idle-time cycle consolidates memory and feeds what it learns about your usage
back into RAG retrieval for the LLM layer.

Whether this framing earns its keep is an open question we're running in production to
answer. If you don't install these gems, none of this exists in your deployment.

## Interfaces

```bash
legion start                 # the engine
legion chat                  # agentic REPL with tools, memory, subagents
legion task run http.request.get url:https://example.com
legion mcp                   # MCP server over stdio or streamable HTTP
curl http://localhost:4567/api/v1/tasks   # REST API (OpenAPI 3.1 spec in legionio-spec)
```

Every CLI command supports `--json`. MCP tools are discovered at runtime from
installed extensions, so the tool list reflects what your deployment can actually do.

Embedded Ruby callers can supply independent streams without replacing process globals:

```ruby
require 'legion/cli'
require 'stringio'

output = StringIO.new
Legion::CLI::Main.start(
  %w[version --json], input: StringIO.new, output: output, error_output: StringIO.new
)
```

Stream configuration follows nested commands; omitting it preserves normal terminal behavior.
Configured loggers, protocol servers, and external programs retain their own IO.
Standalone launchers send startup logging to stderr so JSON command output stays
parseable; daemon startup can subsequently configure its normal logging destination.

Extension HTTP invocation uses subscription admission's policy precedence: per-runner
settings, extension settings, an explicit runner declaration, an extension declaration,
then default allow. A function's `remote_invocable: false` remains an unconditional
deny. `mcp_exposed` controls MCP discovery, not REST access.

### Native ChatGPT connections

Requires the native Auth facade from `lex-llm-openai >= 0.6.7`; that provider release
must be published before this integration ships.

```bash
legion connect chatgpt --instance personal
legion connect chatgpt --instance personal --device
legion connect status --provider chatgpt --instance personal
legion connect disconnect chatgpt --instance personal
```

The instance name is required. Login displays a browser authorization URL or device
instructions; it does not launch a browser or import Codex/OMP credentials.
Credentials belong to **the host and OS account running the command**. Run device
login on the credential-owning headless host; a local login does not authenticate a
remote daemon account.

Status reports cached credentials only, without refreshing tokens or checking live
model readiness. Missing credentials and required reauthentication return a nonzero
exit status. Disconnect removes only the selected instance's local login and cancels
pending local logins; it does not revoke external sessions. An already-missing login
is reported as missing rather than a successful disconnect.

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

## Graceful actor shutdown

On shutdown or reload, Legion stops actor intake and waits for active actor work
and local dispatch jobs before closing shared dependencies. Subscription channels
remain open until their buffered deliveries finish and delivery workers exit.
Messages still ready at RabbitMQ remain queued for another consumer or restart.

`extensions.shutdown_timeout` defaults to 15 seconds; missing or `nil` values
use that default. Reload drains share a deadline. An expired actor/LLM drain or
incomplete cancellation leaves the service unready and retains its dependencies
for another attempt rather than force-closing active work.
Partially started LLM workers also require cleanup before another startup attempt,
even if startup failed before the connected flag became true.

Terminal `SIGTERM`/`SIGINT` shutdown also has a process-wide grace deadline.
An incomplete drain, expired grace period, or second termination signal causes
an explicitly logged nonzero forced exit, bypassing potentially blocked exit
hooks. Forced exit is not reported as graceful completion.

Subscriptions defer initialization, preparation, and activation while their
RabbitMQ session reports `connection.blocked`. Scheduled recovery checks the
session's existing alarm state and registers consumers after unblocking; it does
not replace transport callbacks. Deferred actors remain owned by shutdown, and
cancelled actors cannot restart when the alarm clears. This actor recovery does
not change transport-wide channel-open timeouts or DLX provisioning.
Framework-generated default bindings have one owner per queue class; other
workers defer on the same recovery schedule without blocking unrelated queues.

RabbitMQ retry handoffs use confirmed durable quorum queues named
`legion.retry.v2.<source-hash>.<attempt>.<delay-ms>`. Ambiguous confirmations leave
the original unacknowledged, then requeue it after backoff to release prefetch
capacity; duplicate delivery remains possible. Refused retry-queue declarations
dead-letter the original instead of creating an unchanged redelivery loop.
Retry queues expire after an idle lease of `4 * delay-ms + 60000`; declarations
renew the lease, and broker cleanup is asynchronous. Grant configure permissions
for `legion.retry.v2.*` alongside source queue access. Pre-v2 retry queues (names
without `.v2.`) require operator cleanup after their delayed messages have drained.

Reloads and shutdowns have one lifecycle owner. An incomplete reload restores
the API control plane while keeping the service unready; it does not pretend
that cancelled actors are healthy. Intentional API teardown does not request
process exit. `SIGHUP` requests a process reload. HTTP `POST /api/reload` requires
authenticated `admin` claims, returns `202`, and begins reload after its response
completes. Anonymous callers remain denied even when global API authentication
is disabled. Successful reload restores LLM readiness and restarts Apollo,
audit archival, and certificate rotation with their dependencies. Disabled
audit archival stays disabled. Certificate rotation reads `crypt.mtls.enabled`,
not the legacy `security.mtls.enabled` flag.

Daemon startup forks before loading settings and starting service workers.
Startup keeps the caller's working directory; the daemon changes to `/` only
after service initialization.

## Tool discovery metadata

Declare function-specific words with the existing `Legion::Extensions::Definitions`
DSL on the runner, alongside its other function metadata:

```ruby
definition :status,
           desc:          'Return git porcelain status and parsed working tree state',
           mcp_prefix:    'exec.git.status',
           mcp_category:  'exec_git',
           mcp_tier:      :standard,
           idempotent:    true,
           inputs:        { properties: { path: { type: 'string' } }, required: ['path'] },
           trigger_words: %w[git status changes working-tree]
```

Generated tools publish `trigger_sources` with `extension`, `runner`, `function`,
and `declared` buckets. `trigger_words` is their stable, deduplicated union in
that order, not a separately mutable copy. Function words come only from
`definition_for`; extension and runner defaults remain available without a
function declaration. Generated tools leave `declared` empty. For manual tool
classes, the existing `trigger_words(...)` setter replaces the `declared` bucket
without changing the other sources. Rediscovery replaces the complete source
object, so removed declarations do not leave stale words behind.

The settings registry publishes the actual function identity separately from
the tool name, including when `mcp_prefix` overrides that name.
`GET /api/extensions/tools` exposes `trigger_sources` alongside the existing
`trigger_words` and catalog fields. `?triggered=true` still selects tools with
nonempty effective words; extension, runner and deferred filters are unchanged.
Publishing provenance does not change tool exposure or deferral, and does not
by itself change an LLM consumer's tool-selection policy.

The provenance producer requires `legion-settings >= 1.4.7`. Coordinated CI
checks use an immutable companion checkout; this does not replace publishing
the required gem for normal installations.

Explicit input schemas remain authoritative. Synthesized schemas mark required
positional and keyword arguments as required; arguments without type metadata
use an unconstrained property schema instead of a fabricated string type.

## Runner outcomes

Framework execution results are Hash envelopes. Raw runner return values,
including Arrays, scalars, and nil, are preserved under `result`. Explicit
failure classifications and original exception diagnostics survive through
ingress and HTTP dispatch. Local execution follows the same outcome contract
without creating task records or publishing subtasks.

Catalog invocation endpoints return `201` for completed work, `422` for explicit
failures, `403` for blocked work, `500` for execution exceptions, and `504` for
timeouts. Explicit numeric execution error statuses are preserved. Queued AMQP
dispatch still returns `202`; acceptance is not proof that the runner completed.

YAML functions with `type: script` are trusted shell source executed with
`/bin/sh -c`, including glob expansion and multiline commands. Invocation kwargs
arrive as JSON on stdin and are never interpolated into the authored command.

## Monitoring event contracts

Runner outcomes use `task.completed` and `task.failed`; authorization denials use
the established `rbac.denied` event. Authenticated non-admin reload requests and
inactive-worker requests emit identity-free denial payloads at the decision point.
Authentication failures remain distinct and do not increment the denial metric.

Default alerts and chat notifications consume the event Hash delivered by
`Legion::Events`. An `alert.fired` event retains its own event name and identifies
the triggering event separately as `trigger_event`.

The local `metering.recorded` consumer still requires its external writer
integration. The LLM transport message `llm.metering.event` is not a local
`Legion::Events` publication; this change does not create a second metering writer.

## LLM capability consumers

CLI and API consumers require `legion-llm >= 0.16.41`. Provider health reads
instance availability and models from one inventory snapshot; it does not
invent circuit-breaker state. Chat costs and budget enforcement use configured
`llm.pricing` rates per million tokens, with the metering owner's
`llm.metering.unknown_model_price` policy for unlisted models. Daemon-backed chat
charges every daemon round in a completed tool turn against its actual routed
model, including rounds that only requested tools. Totals are derived from
per-model usage; the accumulated cost is checked before allowing the next turn.
Shared sessions also accept content-only responses. Missing accounting metadata
contributes no measured usage; available tokens without routing metadata are
priced against the selected chat model.

Arbitrage and escalation status tools have been removed because their backing
features no longer exist. Digital-worker consent remains governed by the worker
registry; worker identities are not passed to the unrelated cognitive consent
domain API.

## Extension secret identity

Implicit per-user secret operations resolve the current
`Legion::Crypt.kerberos_principal`, then the process canonical name when its trust
is `verified` or `authenticated`. Resolution occurs at access time, so existing
accessors follow identity rebinding and reset without a separate startup hook.
Without a trusted principal, the existing `USER` environment fallback applies.
Explicit `user:` and `shared: true` namespaces are unchanged; Vault still enforces
access to the selected path.
Changing the resolved principal selects a different namespace; existing secrets
are not automatically copied between identities.

## Shared PostgreSQL and client-node recovery

This is the operator runbook for [#239](https://github.com/LegionIO/LegionIO/issues/239),
not evidence that an affected fleet has been repaired.

**Do not repair shared-PG grants until
[Gaia #48](https://github.com/LegionIO/legion-gaia/issues/48) is merged AND deployed
on the affected fleet.** Missing grants currently contain a partner-private-data
promotion leak. Record deployment evidence before authorizing SQL writes.

### PostgreSQL: audit first, repair only after the privacy gate

Preserve the existing inherited application DML contract; keep migration DDL
separate. Current process profiles do not select PostgreSQL credentials.
Framework migrations are gated on infra mode, but execute as the connection's
current role, not automatically as a named migrator role. Standalone Data calls
without `Legion::Mode` can also migrate. Identify the actual object-creating
principal; role membership alone does not establish ownership.

Use an approved libpq service profile, not credentials in shell history. Set
`PGSERVICE`, `APP_ROLE`, and `RUNTIME_ROLE` from the affected deployment. The
incident uses `legionioapp`; some infrastructure templates use `legionio_app`.
Do not assume they are interchangeable or infer live Vault grants from templates.

```sh
PGSERVICE="${PGSERVICE:?Select the approved connection profile}" \
  psql -X --set=ON_ERROR_STOP=1 \
  --set=app_role="${APP_ROLE:?Identify the inherited application role}" \
  --set=runtime_role="${RUNTIME_ROLE:?Identify the affected login role}"
```

Read-only audit; retain its output privately, including existing ACLs:

```sql
SELECT current_database(), session_user, current_user, current_setting('role');
SELECT rolname, rolinherit, rolcanlogin, rolvaliduntil,
       rolsuper, rolcreatedb, rolcreaterole
FROM pg_roles WHERE rolname IN (:'runtime_role', :'app_role');
SELECT pg_has_role(:'runtime_role', :'app_role', 'MEMBER') AS member,
       pg_has_role(:'runtime_role', :'app_role', 'USAGE') AS inherited_now,
       has_schema_privilege(:'runtime_role', 'public', 'USAGE') AS schema_usage,
       has_schema_privilege(:'runtime_role', 'public', 'CREATE') AS schema_create;
SELECT nspname, nspowner::regrole AS owner, nspacl
FROM pg_namespace WHERE nspname = 'public';
SELECT member::regrole AS member, roleid::regrole AS granted_role, admin_option
FROM pg_auth_members;
SELECT c.relname, c.relkind, c.relowner::regrole AS owner, c.relacl,
       p.privilege, has_table_privilege(:'runtime_role', c.oid, p.privilege) AS allowed
FROM pg_class c JOIN pg_namespace n ON n.oid = c.relnamespace
CROSS JOIN (VALUES ('SELECT'), ('INSERT'), ('UPDATE'), ('DELETE')) p(privilege)
WHERE n.nspname = 'public' AND c.relkind IN ('r', 'p', 'v', 'm', 'f')
ORDER BY c.relname, p.privilege;
SELECT c.relname, c.relowner::regrole AS owner, c.relacl,
       p.privilege, has_sequence_privilege(:'runtime_role', c.oid, p.privilege) AS allowed
FROM pg_class c JOIN pg_namespace n ON n.oid = c.relnamespace
CROSS JOIN (VALUES ('USAGE'), ('SELECT')) p(privilege)
WHERE n.nspname = 'public' AND c.relkind = 'S'
ORDER BY c.relname, p.privilege;
SELECT defaclrole::regrole AS owner, defaclnamespace, defaclobjtype, defaclacl
FROM pg_default_acl
WHERE defaclnamespace IN (0, 'public'::regnamespace::oid);
SELECT to_regclass('public.functions') AS functions_table;
SELECT extname, extversion FROM pg_extension WHERE extname = 'citus';
```

Check each privilege separately: comma-separated privilege lists test whether
*any* privilege is present, not whether all are present. Default ACL namespace
`0` means all schemas. An ACL row's presence alone does not prove the app role
has the required privileges. Include every actual future migration owner.

After the privacy gate, freeze concurrent migrations and have the database owner
approve the object scope, ACL snapshot, and rollback plan. On Citus, also obtain
platform-owner verification of inherited privileges on worker shards; a
coordinator-only check is insufficient. If role membership or schema USAGE is
missing, correct the separately owned credential configuration rather than
granting privileges directly to ephemeral Vault users.

In an authorized maintenance session, bind `migration_owner` to one verified
creating role with psql's `--set=migration_owner="$MIGRATION_OWNER"`. Then:

```sql
BEGIN;
SET LOCAL lock_timeout = '2s';
SET LOCAL statement_timeout = '30s';
GRANT SELECT, INSERT, UPDATE, DELETE ON ALL TABLES IN SCHEMA public TO :"app_role";
GRANT USAGE, SELECT ON ALL SEQUENCES IN SCHEMA public TO :"app_role";
ALTER DEFAULT PRIVILEGES FOR ROLE :"migration_owner" IN SCHEMA public
  GRANT SELECT, INSERT, UPDATE, DELETE ON TABLES TO :"app_role";
ALTER DEFAULT PRIVILEGES FOR ROLE :"migration_owner" IN SCHEMA public
  GRANT USAGE, SELECT ON SEQUENCES TO :"app_role";
```

Repeat only the two default-privilege statements for each verified creating role.
Re-run the audit in the same transaction. Require effective DML on `functions`
and other approved tables, sequence USAGE/SELECT, and matching owner-scoped
default ACLs. Runtime roles must not gain schema CREATE, ownership, SUPERUSER,
or role-creation privileges. Do not use `GRANT ALL`.

Only then issue `COMMIT;`; on any error or failed predicate, issue `ROLLBACK;`.
Before commit, rollback restores the exact prior ACLs. After commit, recovery
requires an owner-reviewed inverse of the captured changes, not blanket
`REVOKE ALL`. Verify a normal registration/Apollo path and an authorized fresh
runtime connection. PostgreSQL login expiry and Vault lease revocation/renewal
are different checks; successful SQL does not prove lease health.

### Affected node: ordered recovery

Use the affected node's service account and approved maintenance window. Do not
copy private identities, tokens, local database contents, or ACL snapshots into
issues or VCS.

1. **Reconcile Ruby, gems, and launchers.** Record the executable paths and
   activated versions before changing anything:

   ```sh
   command -v ruby gem legion legionio
   type -a legion legionio
   ruby -v
   gem env home
   gem list --local '^legionio$'
   gem list --local '^legion-llm$'
   legionio version --json --full
   bundle exec legionio version --json --full
   bundle exec ruby -e 'puts %w[legionio legion-llm].map { |name| s = Gem.loaded_specs.fetch(name); "#{name} #{s.version} #{s.full_gem_path}" }'
   ```

   Select a published, compatible release set or an explicitly approved locked
   deployment; do not reinstall the incident's historical versions blindly.
   Remove only confirmed obsolete versions from the owned Ruby environment with
   `gem uninstall "$OBSOLETE_GEM" --version "$OBSOLETE_VERSION" --no-executables`.
   Reinstall the approved locked bundle with `BUNDLE_FROZEN=true bundle install`,
   regenerate that environment's shims if applicable, and run `hash -r`.
   Repeat the inventory: both launchers, loaded Core/LLM paths, and the service's
   Ruby must agree. Do not remove versions used by other services.

2. **One-time Teams delegated reauthentication.** With the daemon's Entra
   tenant, application, callback URL, and consented scopes already configured,
   run `legionio auth teams`. This is a workaround while the refresher fix is
   unavailable, not proof of automatic renewal. Require the CLI's successful
   callback result; do not print stored tokens. The CLI's tenant/client options
   do not configure the daemon. Revalidate renewal after deploying the refresher
   with persisted refresh-token, tenant, and client metadata.

3. **Remove only confirmed seeded local entries, after bond-formation and
   seed-removal fixes are deployed.** Stop all writers to the affected node's
   local database during the approved maintenance window. Apollo Local uses
   `Legion::Data::Local.connection`, not the global Apollo store; resolve that
   deployment's actual SQLite path as `LOCAL_DB`. There is no public local
   deletion API. Global entry deprecation is not a substitute.

   Privately review exact IDs, content hashes, identity scope, source, and
   version ancestry. Create a headerless `incident-entries.csv` containing only
   approved `id,content_hash` pairs in a private working directory. Never select
   deletions by a name substring, wildcard, or tag alone. Back up the entire
   local database, including its other framework tables:

   ```sh
   umask 077
   test -f "${LOCAL_DB:?Identify the affected local SQLite database}" &&
     test ! -e apollo-local-before-recovery.sqlite3 &&
     sqlite3 -readonly "$LOCAL_DB" '.backup apollo-local-before-recovery.sqlite3'
   ```

   Verify the backup opens and passes `PRAGMA integrity_check;` before proceeding.
   Open the existing database with `sqlite3 -bail "$LOCAL_DB"`. The following
   transaction rejects empty/stale manifests and deletion of a parent with an
   unapproved surviving child. It removes FTS entries before their content rows:

   ```sqlite
   PRAGMA foreign_keys = ON;
   BEGIN IMMEDIATE;
   CREATE TEMP TABLE incident_entries(id INTEGER PRIMARY KEY, content_hash TEXT NOT NULL);
   .import --csv incident-entries.csv incident_entries
   CREATE TEMP TABLE recovery_guard(ok INTEGER NOT NULL CHECK (ok = 1));
   INSERT INTO recovery_guard
   SELECT (SELECT COUNT(*) FROM incident_entries) > 0
     AND NOT EXISTS (
       SELECT 1 FROM incident_entries i LEFT JOIN local_knowledge k
         ON k.id = i.id AND k.content_hash = i.content_hash WHERE k.id IS NULL
     )
     AND NOT EXISTS (
       SELECT 1 FROM local_knowledge k
       WHERE k.parent_knowledge_id IN (SELECT id FROM incident_entries)
         AND k.id NOT IN (SELECT id FROM incident_entries)
     );
   DELETE FROM local_knowledge_fts WHERE rowid IN (SELECT id FROM incident_entries);
   DELETE FROM local_source_links WHERE entry_id IN (SELECT id FROM incident_entries);
   DELETE FROM local_knowledge WHERE id IN (SELECT id FROM incident_entries);
   PRAGMA integrity_check;
   PRAGMA foreign_key_check;
   ```

   Commit only after integrity checks pass and the exact approved IDs/source
   links are absent while unrelated rows remain unchanged; otherwise roll back.
   SQLite `-bail` exits on a failed guard, rolling back the open transaction.
   Do not automatically expand the manifest to include descendants. Resume the
   node only with the deployed seed/bond fixes, and verify its own authenticated
   identity auto-bonds without recreating the removed entries.

4. **Reopen imprint only after coldstart and route-registration fixes are
   deployed.** Verify coldstart is loaded on the affected node, not merely
   advertised by another fleet member. Set `LEGION_API_URL` to that node's
   approved HTTPS origin or loopback endpoint. Keep its authorized Legion bearer
   header in a mode-0600 curl config at `LEGION_API_CURL_CONFIG`; never put the
   credential in argv. Use the registered runner route, not a guessed
   coldstart-specific API or a bypass for a missing route:

   ```sh
   curl -q --config "${LEGION_API_CURL_CONFIG:?Use the protected credential file}" \
     --fail-with-body --silent --show-error \
     -H 'X-Legion-Sync: true' \
     -H 'Content-Type: application/json' --data-binary '{"force":true}' \
     "${LEGION_API_URL:?Select the affected node}/api/extensions/coldstart/runners/coldstart/begin_imprint"
   ```

   Require HTTP `200`, `status == "task.completed"`, `result.started == true`,
   `result.imprint_active == true`, and `result.observation_count == 0`.
   `force: true` resets observations; do not repeat it as a polling command.
   Poll the same node's registered progress runner; `legionio coldstart status`
   reads a separate process-local bootstrap, not the running daemon:

   ```sh
   curl -q --config "${LEGION_API_CURL_CONFIG:?Use the protected credential file}" \
     --fail-with-body --silent --show-error \
     -H 'X-Legion-Sync: true' \
     -H 'Content-Type: application/json' --data-binary '{}' \
     "${LEGION_API_URL:?Select the affected node}/api/extensions/coldstart/runners/coldstart/coldstart_progress"
   ```

   A `404` means the registration/deployment prerequisite is still unmet,
   not permission to skip it.

5. **Teams manual replay is currently blocked by a missing operator entry
   point.** Core has no supported CLI/API or daemon console for invoking the
   token-resolving `Legion::Extensions::MicrosoftTeams::Actor::ApiIngest#manual`
   flow. Do not treat an ordinary IRB process as attached to the daemon, or use `Service.new` as a
   maintenance shortcut: normal startup also initializes background services,
   and enabling extensions starts scheduled actors.

   **Do not send a Graph token through a runner/task HTTP request or CLI task
   arguments.** Those paths persist task arguments. The actor resolves the
   delegated token internally and invokes `ingest_api` without task generation,
   but its Ruby method is not an executable operator procedure.

   Keep this step blocked until a supported node-local replay entry point is
   deployed with the Teams ingest fixes. It must retain the affected node's
   resolved identity, delegated credential source, memory partition and Apollo
   stores without starting duplicate actors or recording the Graph token.
   Quiesce scheduled ingestion and honor the active Graph throttle window
   before invoking that entry point once.

   Require `stored > 0` or `fetch_failures > 0`, never silent zero for this
   incident. A fetch failure is diagnostic progress, not successful ingestion.
   A nil outcome can mean missing authentication, throttle deferral, or an
   exception; it is not success. Inspect the owner logs and do not loop retries.
   Resume scheduled ingestion only after the maintenance checks and applicable
   throttle window.

   Compare this read-only query on the identified local database before and
   after replay; check source and identity as well as timestamps, not total row
   count alone:

   ```sqlite
   SELECT id, source_channel, source_agent, identity_canonical_name,
          identity_principal_id, identity_id, access_scope,
          parent_knowledge_id, created_at, updated_at
   FROM local_knowledge
   WHERE is_latest = 1
   ORDER BY updated_at DESC, id DESC LIMIT 20;
   ```

   Recovery is complete only when relevant latest knowledge advances under the
   correct identity and normal operation remains healthy. Keep #239 open while
   deployment, grant repair, or these affected-node checks remain outstanding.
