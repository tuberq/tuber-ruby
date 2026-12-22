# ActiveJob support for the tuber gem — design notes

Status: design agreed in discussion, nothing implemented yet.
Written 2026-09-16 from a design conversation; intended as the brief for the
implementation work.

## 1. Where we are

The gem is a protocol client (a beaneater fork). It has no ActiveJob support of
any kind: no adapter, no worker, no Rails integration. The only framework-ish
piece is `Tuber::Jobs#register` / `#process!`. A Rails app cannot point
`config.active_job.queue_adapter` at Tuber today.

The tuber server README benchmarks against Sidekiq, Solid Queue and GoodJob.
Users of all three arrive through ActiveJob, so without an adapter the
comparison is against tools a Rails developer can actually install and Tuber is
not one of them.

## 2. The decision

"An adapter that works as closely as possible" and "the ideal Tuber-native
system" are not two products. They are one adapter plus one opt-in mixin, and
both ship in this gem.

Reasoning:

- The core ActiveJob contract maps onto Tuber with **no loss** (see §3).
- The Tuber-only features (idempotency, concurrency keys, groups, after,
  weighted tubes, batch reserve) have no ActiveJob equivalent, but that is the
  position every serious adapter is in. Solid Queue's `limits_concurrency`,
  GoodJob batches and sidekiq-unique-jobs are all adapter-specific extensions
  layered on the plain contract. Nobody expects them from ActiveJob core.
- A plain-Ruby (non-Rails) job DSL is deferred until someone asks. The worker
  and the mixin already deliver every Tuber feature; the non-ActiveJob Ruby job
  market is tiny.

## 3. Core contract mapping

| ActiveJob                 | Tuber                                           |
| ------------------------- | ----------------------------------------------- |
| `queue_name`              | tube (with `queue_name_prefix` applied, see §7) |
| `priority` (lower first)  | `pri` (same direction, 0..2^32-1; clamp/document negatives; nil → config default) |
| `wait` / `wait_until`     | `delay` (`enqueue_at` → `max(ts - now, 0)`)     |
| `retry_on`                | AJ re-enqueues itself: a new `put` with delay   |
| `discard_on`              | worker deletes                                  |
| uncaught exception        | worker buries (configurable, see §6.2)          |
| `provider_job_id`         | id returned by `put`                            |
| `enqueue_after_transaction_commit?` (7.2+) | true                           |
| `enqueue_all` (7.1+, optional) | loop of puts for now; pipelining later if the server grows a batch put |
| `stopping?` (8.1 continuations) | worker shutdown flag                      |

Payload on the wire: `JSON.dump(job.serialize)` plus a `"tuber"` key (see §5.2).
Execution: `ActiveJob::Base.execute(job_data)`.

## 4. Components and build order

1. **Framework-agnostic worker** (`Tuber::Worker`, CLI `tuber-worker`).
   Reserve loop, thread pool with one connection per thread (a connection is
   request/response; it cannot be shared across concurrent reserves), touch
   heartbeat, bury/delete on failure, TERM/INT handling with drain, queue
   weights and reserve mode as config. The existing `process!` loop is the
   seed. ActiveJob is the first dispatch target, not the only possible one.
2. **Adapter** `ActiveJob::QueueAdapters::TuberAdapter` at
   `lib/active_job/queue_adapters/tuber_adapter.rb`, so Rails autoloads it from
   `queue_adapter = :tuber`. Sidekiq pattern: file lives in this gem, **no
   activejob dependency in the gemspec**, loads only when required.
   Subclass `ActiveJob::QueueAdapters::AbstractAdapter` when it exists (7.2+).
3. **Extensions mixin** `Tuber::ActiveJob` (name TBD; avoid clashing with the
   `ActiveJob::` namespace) providing class-level `tuber ...` and per-call
   `set(...)` support for the four Tuber options (§5).
4. **Railtie** (optional, tiny): logging, `config.tuber` block, prefix handling.
5. Deferred: plain-Ruby job DSL.

## 5. Getting the four Tuber options in

### 5.1 API shape

Two kinds of option, by where the value comes from:

- **Idempotency and concurrency** derive from the job's arguments → class-level
  lambdas, evaluated with `instance_exec(*arguments, &lambda)` at enqueue time
  (same feel as Solid Queue's `limits_concurrency key: ->(contact) { ... }`).
- **Group and after** are per-workflow ids the caller knows at enqueue time →
  `set(...)`.

Support both forms for all four; per-call overrides class-level. Those are just
the natural homes.

```ruby
class ImportRowJob < ApplicationJob
  include Tuber::ActiveJob
  tuber ttr: 600,
        idempotency: ->(row) { "import-row-#{row.id}" }, idempotency_ttl: 300,
        concurrency: ->(row) { "account-#{row.account_id}" }, concurrency_limit: 3
end

rows.each { |row| ImportRowJob.set(group: "import-#{batch.id}").perform_later(row) }
SendSummaryJob.set(after: "import-#{batch.id}").perform_later(batch)
```

`ttr` is also a class-level option. The client default of 120s is wrong for
typical Rails jobs; per-class config plus the worker heartbeat covers it.

Naming: Solid Queue uses `group:` inside `limits_concurrency` to mean a
*concurrency* group. Ours means a fan-out set. Keep the Tuber vocabulary
(`group`, `after`, `idempotency`, `concurrency`) but call the difference out
in the README for people migrating.

### 5.2 Mechanics inside ActiveJob (three overrides, all documented extension points)

1. **`set(options)`** — capture `:idempotency`, `:idempotency_ttl`,
   `:concurrency`, `:concurrency_limit`, `:group`, `:after`, `:ttr` onto
   instance attributes, then `super`. ActiveJob's own `set` silently ignores
   unknown keys, which is why plain `set(group:)` does nothing today.
   `ConfiguredJob#perform_later` → `job.enqueue(options)` → `set(options)`, so
   both `MyJob.set(...).perform_later` and `job.enqueue(...)` flow through it.
2. **`serialize` / `deserialize`** — add a `"tuber"` hash to the job payload
   (`super.merge("tuber" => ...)` / `super; self.tuber_options = job_data["tuber"]`).
   This is what makes retries work: `retry_on` re-enqueues the **same
   deserialized instance**, so group, concurrency key, ttr etc. are already on
   it. Priority and queue name survive retries by exactly this mechanism.
3. **Adapter put** — evaluate lambdas, build `idp:` / `con:` / `grp:` / `aft:`
   options and pass them to `Tube#put`, which already speaks all four tags
   (`idp: [key, ttl]`, `con: [key, limit]`, `grp:`, `aft:`). Set
   `job.provider_job_id` from the response id.

### 5.3 Concurrency — nothing to design

Pure put option; the worker is oblivious. A retry is a fresh put with the same
key (from the deserialized options) and the original is deleted afterwards.

### 5.4 Group / after — works as-is, one favourable accident, two caveats

Server facts (checked in `server.rs` put path and `docs/protocol.md`):
- `aft:` on a group that is empty or already complete → job goes straight to
  ready.
- Buried jobs block group completion.

- **Favourable accident — retry ordering.** The retry `put` joins the group
  *before* the worker deletes the original, so the group count never touches
  zero mid-retry and the fan-in job cannot fire early. If the worker deleted
  first this would be a race. Keep this ordering.
- **Caveat — enqueue ordering.** Members must be put before the `after:` job.
  Inside a transaction with `enqueue_after_transaction_commit` the deferred
  enqueues flush in order, so this holds; `perform_all_later` across the two
  classes would not guarantee it. Document.
- **Caveat — exhausted retries.** When `retry_on` gives up the exception
  escapes, the worker buries, and the buried job blocks the group until kicked.
  Probably correct for a pipeline, but the worker needs `--on-failure
  bury|delete` and the README needs a kick story.
- **To verify on the server:** in the put path the `delay > 0` branch is taken
  *before* the `hold_for_group` check, so a delayed `after:` job relies on the
  group being re-checked when the delay expires (there is a check near the
  promotion path, `server.rs` ~L1459). Write a test for `set(after:, wait:)`
  before wiring them together.

### 5.5 Idempotency — the one with a real bug to design around

Server facts: `idp:` dedupes against a live job in **any** state, including
`RESERVED`, and answers `INSERTED <id> <STATE>`. The connection already parses
`STATE` into `res[:state]` (present only on a dedup hit). The server behaviour
is right and must not change: a retry and a duplicate are indistinguishable on
the wire, and "retry" is a client-framework concept. The `STATE` token is
exactly what the client needs.

The trap: ActiveJob retries by putting a new job with an updated body
(`executions` and `exception_executions` live in the payload) and the worker
deletes the original afterwards. The original is reserved for the whole of
`perform`, so any keyed put from inside that job can only collide with itself:
the server returns the original id, ActiveJob swallows the error, the worker
deletes the original, the retry is gone. The same trap catches a job that
reschedules itself with the same key at the end of `perform` (fresh instance,
`executions == 0`, so a retry-count rule would miss it).

**Adapter rule, covers both cases:**
- The worker records the job it is running in a thread-local (id, connection).
- On a dedup hit, the adapter compares the returned id with the current job.
  Match + state `RESERVED` ⇒ self-collision ⇒ re-put **without** the
  idempotency key.
- Any other dedup hit is a genuine duplicate: set `job.tuber_deduplicated = true`
  and carry the original's `provider_job_id`. Do **not** return `false` from
  `perform_later` — that already means "an enqueue callback aborted".
- Enqueues from a web process have no current job, so nothing changes there.
- (Optional optimisation: skip the key up front when `executions > 0` to save a
  round trip on retries. Not needed for correctness.)

**Cost, to document:** the retried/rescheduled job runs unkeyed. Between the
original's delete and the replacement's run, a new enqueue with the same key
can get in and two copies exist. Narrow window, only for keyed jobs mid-retry.

**Rejected approaches:**
- `release` as the retry (native beanstalk retry keeps id/key/group, which is
  what we want) — bodies are immutable, and the per-exception attempt counts
  that `retry_on` needs cannot be reconstructed from job stats
  (`reserves`/`releases` are totals). Would retry forever.
- Delete-then-put from the adapter — the enqueue connection cannot delete a job
  another connection holds reserved; and even on the worker's connection the
  group count touches zero between the two commands and fires fan-in early.

**Clean fix, later, only on evidence someone hits the window — a server
primitive:**

```
put <pri> <delay> <ttr> <bytes> idp:K rpl:<id>
```

"Supersede job `<id>`, which this connection holds reserved": insert the new
job, then delete the old one, as one operation. Dedup check ignores `<id>`,
group accounting never dips, the replacement keeps its idempotency key,
concurrency key and group. Not ActiveJob-specific: any framework that stores
attempt counts in the body has the same problem. Requires in-job enqueues to
run on the worker's own connection — which the worker should do anyway
(thread-local connection, no pool checkout inside `perform`).

## 6. Worker design notes

### 6.1 Reserve modes are worker config, not job API

ActiveJob has no opinion about workers. The contract is `enqueue`,
`enqueue_at` and `Base.execute`; everything about reserving belongs to the
adapter gem's worker. Every Rails app already has several queues (`default`,
`mailers`, `active_storage_analysis`, `active_storage_purge`, Action Mailbox),
so the worker **must** watch multiple tubes. Weighted mode is exactly Sidekiq's
`-q critical,5 -q default,1`. Batch reserve + `touch_all` is an internal
optimisation ActiveJob never sees.

Proposed CLI:

```
tuber-worker -q critical,6 -q default,2 -q mailers,1 \
             --mode weighted|fifo --threads 5 --batch 10 \
             --on-failure bury|delete --url localhost:11300
```

### 6.2 Failure semantics

- `retry_on` handled by AJ (new put + worker deletes original).
- `discard_on` → AJ swallows → worker deletes.
- Uncaught → bury by default (keeps the job for inspection / kick). `--on-failure delete` for people who don't want buried jobs blocking groups.
- TTR heartbeat: a timer thread calling `touch` (or `touch_all` when batching)
  at ~ttr/2. `DeadlineSoonError` on reserve must be handled.

### 6.3 Connections

- One connection per worker thread. Thread-local so in-job enqueues reuse it.
- Enqueue side (Puma): a connection per thread or a pool. The TODO already
  notes the pool doesn't evict dead connections; Rails as a client will expose
  that.

## 7. Packaging, compatibility, tests

- Single gem, optional `require "tuber/active_job"`; adapter file at the
  ActiveJob autoload path; no runtime dependency on activejob.
- `queue_name_prefix` (`myapp_production_default`) must be applied identically
  on the enqueue side and in worker queue config. Tube names allow
  `A-Za-z0-9-+/;.$_()` up to 200 bytes; validate/raise on bad AJ queue names.
- Ruby floor stays 2.7 for the client; ActiveJob 7.2+ needs Ruby 3.1, so the
  adapter CI matrix is narrower. Add Rails 7.1 / 7.2 / 8.x jobs to CI using the
  tuber container CI already spins up.
- Tests (write them first, watch them fail):
  - adapter: enqueue / enqueue_at / priority / prefix / provider_job_id
  - mixin: `set` capture, serialize round-trip, lambda evaluation, per-call
    override of class-level
  - idempotency: genuine dedup sets flag; self-collision on retry re-puts
    unkeyed and the retry actually runs; self-reschedule pattern works
  - groups: retry mid-group does not fire fan-in; exhausted retries bury and
    block; `after:` + `wait:` (server behaviour check)
  - concurrency: limit respected across worker threads
  - worker: multi-tube watch, weights, touch heartbeat, drain on TERM,
    bury vs delete

## 8. Implementation order

1. Worker core (reserve loop, threads, heartbeat, signals, CLI) — usable with
   `jobs.register` handlers immediately.
2. Adapter + `Base.execute` dispatch in the worker.
3. Mixin: `ttr`, `concurrency`, `group`/`after`.
4. Idempotency with the self-collision rule and `tuber_deduplicated?`.
5. Railtie, README section, CHANGELOG.
6. Later / server: `rpl:` supersede tag; batch put for `enqueue_all`.
