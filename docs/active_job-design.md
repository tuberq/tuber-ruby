# Tuber in Rails: design and plan

Status on 2026-12-23: `Tuber::Worker` is on this repo's main branch, unreleased. The
adapter and its options are in [tuberq/tuber-rails](https://github.com/tuberq/tuber-rails).
Its worker command, generator and recurring jobs are still a plan. "The brief" below is
this plan's first version, of 2026-09-16, on the `rails-design` branch.

## Is ActiveJob a good match for Tuber?

For putting jobs, yes. For working them, only partly. So there are two layers, and
an app can use both in one process.

| Tuber feature | Through ActiveJob? |
|---|---|
| Tube, priority, delay | Yes, ActiveJob has them: queue, priority, `wait` |
| `idp:`, `con:`, `rate:`, `grp:`, `aft:`, `ttr` | Yes, as options on a job |
| `put-batch` | Yes, behind `perform_all_later` |
| Weights, sessions, `keep_alive`, bury reasons | Yes, in the worker. A job's code never sees them |
| Recurring schedules | Yes: an entry's body is a serialized job |
| **Working a batch of jobs together** | **No.** ActiveJob runs one job at a time |
| **`release`: retrying the same job, with its id, keys and groups** | **No.** An ActiveJob retry is a new put |
| **Bodies that aren't ActiveJob's**, from other languages or for speed | **No** |
| Live limits, listing and kicking buried jobs, `cancel`, stats | Not about a job's code. Use the client |

The three in bold are what apps go around ActiveJob for today: pushing a thousand
updates to a search server in one request, sorting a batch of downloads by host to
reuse connections, and working bodies of their own.

So `Tuber::Worker`, in tuber-ruby, does all three, and ActiveJob is one kind of handler
it can run. A handler is given the job itself, and its client with it, so whatever the gem
can do it can do. The adapter is a good default, and not the limit.

## Two gems

| tuber-ruby (`tuber`) | tuber-rails |
|---|---|
| `Tuber::Worker`: threads, weights, batches, retries by release, `keep_alive`, outages, shutdown | The ActiveJob adapter |
| `Tuber.current_job` | Job options: `set(group:, after:, ...)` and the class-level `tuber` |
| | Railtie, `config/tuber.rb`, the worker command and its generator |
| | Recurring jobs from `config/recurring.yml` |

The brief chose one gem. Two suit it better: tuber-ruby supports Ruby 2.7 and plain
beanstalkd and has no dependencies, where the adapter needs a Rails version matrix and
can then declare what it needs. An app still adds one line, as tuber-rails depends on
tuber.

- **Rails 8.0 and up**, so Ruby 3.2 and up. Rails 7.2's support ended in August
  2026. Lowering the floor later is easy, and
  raising it isn't.
- **The module is `TuberRails`.** `Tuber` is a class, and with a `Tuber::Rails` in it,
  `Rails.logger` in any code inside `class Tuber` would mean the wrong `Rails`.

## What apps have learned

Five Rails apps that use tuber each have an adapter, a worker loop and a schedule sync of
their own, about 2,500 lines between them. They are the specification, more than the
brief was:

| What happened | So |
|---|---|
| A worker thread died in a short outage. The process went on looking healthy, and did nothing for a day | A dead thread stops the process, with a non-zero exit |
| Jobs longer than their TTR ran in six copies at once | `keep_alive` around every job |
| One thread is kept for `default`, so that slow jobs can't take them all | Lanes: groups of threads with their own tubes |
| Mail jobs ran before the transaction that queued them committed, and failed | After commit by default |
| An idle worker polled ten times a second | Reserve with a timeout |
| One outage made thousands of error reports | An outage is reported once, by the gem's `on_outage` |
| A schedule entry whose body has a new `job_id` or `enqueued_at` changes at every deploy | Recurring bodies are the same for every build |

## `Tuber::Worker`

```ruby
worker = Tuber::Worker.new

worker.lane tubes: { "critical" => 6, "default" => 2 }, threads: 4 do |job|
  import(job.body)
end

worker.lane tubes: "search-updates", batch: 1000, retries: 5 do |jobs|
  search.push(jobs.map(&:body))
end

worker.on_connect { |client| client.cons.default("shopify", limit: 4) }
worker.run   # until TERM or INT
```

- **A client for each thread**, as threads that reserve can't share one.
- **A job that returns is deleted, and one that raises is buried** with the error's class
  as its reason. One the handler released, buried or deleted itself is left alone.
  A batch is the same: whatever the handler didn't settle is deleted, or buried.
- **`retries: 5`** releases a failed job with a growing delay instead, and buries it when
  they run out, counting from its last kick. The default is 0.
- **`keep_alive`** touches every 30 seconds, or a third of the job's TTR if that's less,
  for at most 4 hours. The TTR then says only how long a killed worker's job waits.
- **On TERM** it stops reserving and lets jobs finish for `shutdown_timeout`, 8 seconds
  unless set, as Docker kills after 10. It releases what's left, so those run again at
  once.
- **`on_connect`** is given each thread's client before it takes a job. An app that sets
  default limits for its `con:` and `rate:` keys does it on every worker connection, so
  that a tuber which lost them has them back before a job is reserved. The client puts
  them back itself after a reconnect. An error stops the worker, but for a server that's
  away.
- **`Tuber.current_job`** is the job this thread is running. It's a thread variable and
  not `Thread.current[]`, which code inside an Enumerator wouldn't see.
- **No forking, and no memory limit.** Run more processes, or stop the worker from a
  thread of the app's own with `worker.stop!`.
- **A batch is what's ready now.** The worker doesn't wait for one to fill, or pause
  between two. See [below](#left-out-for-now).

## The adapter

| ActiveJob | Tuber |
|---|---|
| `queue_name` | The tube, with Rails' own `queue_name_prefix` if set |
| `priority` | `pri`, lower first in both |
| `wait`, `wait_until` | `delay`, worked out again for each try |
| `perform_all_later` | `put_batch` for each tube. Jobs with `after:` go last |
| `provider_job_id` | The id the put returned |
| `stopping?` (Rails 8.1's continuations) | True once the worker is told to stop |
| `retry_on`, `discard_on` | ActiveJob's own. The worker deletes the original |
| An error nothing handled | The worker buries the job |

### Options

```ruby
class ImportRowJob < ApplicationJob
  tuber idempotency: ->(row) { "row-#{row.id}" },
        concurrency: ->(row) { "account-#{row.account_id}" }, concurrency_limit: 3,
        rate: "supplier-api",
        ttr: 60
end

rows.each { |row| ImportRowJob.set(group: "import-7").perform_later(row) }
SummaryJob.set(after: "import-7").perform_later
```

Each can be given either way, and `set` wins. `idempotency_ttl: 300` keeps the key after
the job is deleted, and `idempotency_until: :reserved` only until it starts. Every job
class has them, mailers included.

They are kept in the job's payload, and `set` adds to them. Otherwise a retry loses
them: `retry_on` calls `set` again with only its own options.

### Three ways to lose a job

Each was tested on 2026-12-22, with ActiveJob 8.1.4.1, and the first with tuber 0.35.0.

1. **A retry that's a duplicate of itself.** A retry is a new put, made while the original
   is still reserved and holds the key. Tuber answers `INSERTED 1 RESERVED`, the worker
   deletes job 1, and the retry is gone. One app avoids it by putting
   `job.executions` in each key by hand.
   - The adapter compares the id with `Tuber.current_job`, and if it's the same job, puts
     again without the key. Tested: the retry then runs.
   - Until that retry has run, another put with the key gets in. That's as long as the
     retry's `wait`, not the moment the brief thought.
   - With `idempotency_until: :reserved` there's no collision, and the retry keeps its key.
   - Any other duplicate is a real one: the job has the original's `provider_job_id`,
     and `tuber_deduplicated?` is true.
2. **A retry that tuber refuses**, as when it's full. If the adapter raises
   `ActiveJob::EnqueueError`, as Rails suggests, ActiveJob swallows it, and the worker
   deletes the original. So the adapter raises the gem's own error, and the original is
   buried. In a web request `perform_later` raises too, where `EnqueueError` would have
   it return false, which few callers check.
3. **A put whose reply is lost.** Tuber may have the job or not. The adapter sends it
   again, so a job without a key can run twice, but isn't lost.

### Wrong in the brief

- **Rails doesn't find an adapter by its path.** `queue_adapter = :tuber` raises
  `NameError` unless the file is loaded, so the railtie loads it.
- **`enqueue_after_transaction_commit?` on the adapter is only in Rails 7.2.** From 8.0
  it's a setting on the job class, and 8.1's default is false. The railtie sets it to
  true on `ActiveJob::Base`, where an app or a job class can change it.
- **`after:` with `wait:` works.** Tuber checks the group when the delay is up. Tested.
- **Jobs that queue jobs don't need the worker's own connection.** Threads can share a
  client for puts since gem 0.21.
- **The worker needn't wrap jobs in the Rails executor.** ActiveJob's railtie does.
- **Batch reserve isn't a detail of the worker.** Four of the five apps reserve in
  batches, and two need to see the whole batch.

## The Rails worker

`bin/rails generate tuber:install` writes `bin/jobs` and `config/tuber.rb`:

```ruby
# config/tuber.rb
active_job queues: { default: 10, mailers: 5, slow: 2 }, threads: 3
active_job queues: :default, threads: 1

batch "search-updates", size: 1000, retries: 5 do |jobs|
  SearchIndex.push(jobs)
end
```

`on_connect` and `on_error` can go there too, as for `Tuber::Worker`.

Recurring jobs are in `config/recurring.yml`, and are sent to tuber when
the worker starts. An entry's idempotency key is its name, so a fire is skipped while the
last is still queued.

## Order of work

Each step is of use without the next.

1. **tuber-ruby 0.24.0**: `Tuber.current_job` and `Tuber::Worker`, tested against a real
   tuber and the outage proxy its tests have. Built, and to be released.
2. **tuber-rails 0.1.0**: the adapter, options, railtie and worker, tested on Rails 8.0
   and 8.1. The three ways to lose a job are its first tests. The worker is left to do.
3. **One app moves to it**, the one whose adapter and worker are nearest to this. Whatever
   doesn't fit changes the design while it's still cheap.
4. **tuber-rails 0.2.0**: recurring jobs, then the other apps, one at a time. An app with
   its own envelope around a job's payload needs a release that reads both.
5. **The benchmark** against Sidekiq, GoodJob and Solid Queue.

## Left out for now

- **Waiting for a batch to fill, or between batches.** One app sends its search updates
  that way, a few large requests rather than many small ones. It moves later, and what it
  needs then can shape this better than a guess now.
- **A plain-Ruby job class.** `Tuber::Worker` takes a block, which is enough.
- **Batches in ActiveJob classes**, such as a `perform_batch`. The `batch` lane may be
  enough, and the first apps to move will show whether it is.
- **`rpl:<id>` on a put**, for the server: replace the job I hold with this one, in one
  step. A retry would then keep its key. It's worth it if the gap in 1 above bites
  someone who can't use `idempotency_until: :reserved`.
