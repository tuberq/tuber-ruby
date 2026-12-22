# Tuber

The Ruby client for [Tuber](https://github.com/tuberq/tuber), the simple, fast job queue server. One binary, zero dependencies — with unique/idempotent jobs, concurrency keys, job group pipelines, weighted tubes and batch operations built in.

Tuber (the server and this gem) is wire-compatible with [beanstalkd](https://github.com/beanstalkd/beanstalkd): point this client at a stock beanstalkd and everything except the Tuber-only extensions works unchanged. The gem is a fork of [beaneater](https://github.com/beanstalkd/beaneater), so it is also a drop-in beaneater replacement — see [Migrating from beaneater](#migrating-from-beaneater).

## Quick Start

```ruby
@tuber = Tuber.new('localhost:11300')

@tube = @tuber.tubes["my-tube"]
@tube.put '{"key": "foo"}', pri: 5
@tube.put '{"key": "bar"}', delay: 3

while @tube.peek(:ready)
  job = @tube.reserve
  puts job.body
  job.delete
end

@tuber.close
```

## Installation

Install the [tuber server](https://github.com/tuberq/tuber) (a single binary; `brew install tuberq/tuber/tuber`, Docker image `ghcr.io/tuberq/tuber`, or a [release binary](https://github.com/tuberq/tuber/releases)) — or use an existing beanstalkd — then add the gem:

```ruby
# Gemfile
gem 'tuber'
```

## Migrating from beaneater

Tuber forked from beaneater 1.1.4. The rename is the only breaking change — every
method, option and return value is unchanged. Two things to update:

```ruby
require 'beaneater'                        # before
require 'tuber'                           # after

@beanstalk = Beaneater.new('localhost:11300')  # before
@beanstalk = Tuber.new('localhost:11300')      # after
```

That includes the nested constants (`Beaneater::Job` → `Tuber::Job`), the error
classes (`Beaneater::NotConnected` → `Tuber::NotConnected`) and the configuration
block (`Beaneater.configure` → `Tuber.configure`). In most codebases a
case-sensitive `Beaneater` → `Tuber` and `beaneater` → `tuber` replacement is the
whole migration.

The `BEANSTALKD_URL` environment variable is still honoured (it's a beanstalkd
convention, not a beaneater one), though `TUBER_URL` now takes precedence.
Likewise `config.beanstalkd_url` remains as an alias for `config.tuber_url`.

## Usage

### Configuration

To setup advanced options for tuber, you can pass configuration options using:

```ruby
Tuber.configure do |config|
  # config.default_put_delay   = 0
  # config.default_put_pri     = 65536
  # config.default_put_ttr     = 120
  # config.job_parser          = lambda { |body| body }
  # config.job_serializer      = lambda { |body| body }
  # config.tuber_url           = 'localhost:11300'
  # config.connect_timeout     = nil
  # config.resolv_timeout      = nil
  # config.read_timeout        = nil
  # config.write_timeout       = nil
  # config.keepalive           = true
  # config.keepalive_idle      = 30
  # config.keepalive_interval  = 10
  # config.keepalive_count     = 3
  # config.logger              = nil
  # config.connect_retries        = 0
  # config.connect_retry_interval = 1
  # config.wait_for_server        = true
  # config.on_outage              = nil
  # config.outage_after           = 30
end
```

The above options are all defaults, so only include a configuration block if you need to make changes.

`connect_timeout` and `resolv_timeout` are passed through to `TCPSocket.new` on Ruby 3.0 and newer (ignored on Ruby < 3.0 for compatibility).

`read_timeout` is how long to wait for a reply before raising `IO::TimeoutError`, *beyond* any wait the command asks for: `reserve-with-timeout 30` and `reserve_batch(10, 30)` get their 30 seconds added on, and a plain `reserve` has no client deadline at all. `write_timeout` is how long a write may block on a server that has stopped reading. Both need Ruby 3.2 or newer (`IO#timeout`). On older Rubies they fall back to `SO_RCVTIMEO`/`SO_SNDTIMEO`, which Ruby's non-blocking sockets ignore from 3.0 on.

`keepalive` turns on TCP keepalive (see "Surviving a server restart" below). The `keepalive_*` timings are in seconds, and each is set only where the platform has the option.

### Connection

```ruby
@tuber = Tuber.new('10.0.1.5:11300')

# Or use ENV['TUBER_URL'] (or ENV['BEANSTALKD_URL'])
@tuber = Tuber.new

@tuber.close
```

#### Sharing a client between threads

Threads can share a client to put jobs, peek, kick and read stats, so a web process
needs only one, with no lock around it:

```ruby
module Queue
  def self.client
    @client ||= Tuber.new
  end
end

Queue.client.tubes["emails"].put(body) # from any thread
```

Its commands go out one at a time, each thread in turn, and each put reaches its own
tube whatever the others are using. From Tuber 0.32.0 the put names its tube, so it's
one round trip however often the tube changes; the first put on a connection asks for
the server's `stats`, to know its version. Any other server needs a `use` before a
put to another tube than the last, and the gem keeps the two together.

Make the client after the process forks, as each process needs its own.

Give each thread that reserves a client of its own:

- **A `reserve` keeps the connection until a job arrives**, so other threads'
  commands wait for it, a `delete` or a `touch` included.
- **`Tuber::DeadlineSoonError` is about any job the client holds**, so one thread
  would be told of another's. `jobs.touch_all` and `jobs.keep_alive` touch them all
  too.

The clients need no session names: each has a [session](#keeping-jobs-when-the-connection-drops)
of its own.

#### Unix sockets

`unix:` and a path connects to a server on the same machine by a Unix socket,
which saves finding each project's server a port:

```ruby
@tuber = Tuber.new('unix:/run/tuber.sock')
```

The server is a Tuber 0.24.0 or a beanstalkd started with the same address, as in
`tuber server -l unix:/run/tuber.sock`. A relative path, such as
`unix:tmp/tuber.sock`, is relative to the directory the process is in when it
connects first. The system limits the path to about 100 bytes, counting that
directory. The timeouts for connecting and the keepalive settings are TCP's, and
do nothing on a Unix socket.

#### HTTP and TLS

An `http://` or `https://` address connects over HTTP, which a Tuber 0.30.0
started with `--http-port` takes. The connection starts as an HTTP request and
then carries the ordinary protocol, so everything works as it does over TCP. It's
there so that a proxy can stand in front and add TLS:

```ruby
@tuber = Tuber.new('https://queue.example.com')   # a proxy with TLS, port 443
@tuber = Tuber.new('http://10.0.1.5:8080')        # tuber's --http-port itself
```

With `tuber server --http-port 8080`, this is all that
[Caddy](https://caddyserver.com) needs, as it gets the certificate by itself:

```caddyfile
queue.example.com {
	reverse_proxy 127.0.0.1:8080
}
```

- **The port** is 80 for `http://` and 443 for `https://` unless given.
- **A path** replaces `/tuber`, where Tuber takes these connections. Behind a
  proxy's `/client1` it's `https://queue.example.com/client1/tuber`, with the proxy
  taking `/client1` off.
- **The certificate** has to be one the system trusts. For a private authority,
  such as Caddy's `tls internal`, set the environment variable `SSL_CERT_FILE` to
  its certificate before the process starts.
- **There's no authentication yet.** The gem can't send a credential, and refuses an
  address with a user or password in it. Until it can, keep the proxy somewhere
  only your own hosts can reach.
- **When it can't connect**, `Tuber::NotConnected` says what answered and what that
  likely means. A `502` from a proxy whose tuber is down, or a `503` from a tuber
  that's starting, is tried again as a refused connection is (below). A `401`, a
  `403`, a bad certificate, or tuber's queue port given as `http://` isn't, as
  trying again won't change it.
- **The other way round**, an `--http-port` given as `host:port` raises
  `Tuber::NotConnected` saying to give it as `http://`. Its `cause` is a
  `Tuber::UnexpectedResponse` whose `status` is `"HTTP/1.1"`, so a caller can tell
  it from a connection that dropped.
- **`read_timeout` and `write_timeout`** work over `https://` from Ruby 3.4, or on
  3.2 and 3.3 with version 3.3 or newer of the `openssl` gem.

#### Surviving a server restart

An established connection heals itself: when a command notices the socket has
died, the connection reconnects, replays its tube state, and re-sends the
command (except for the non-idempotent verbs — `put`, `delete`, `release`,
`bury`, `touch`, `kick` — where a blind re-send could duplicate a job or act on
a reservation that died with the old socket, so the original error is raised
for the caller to decide). In a [session](#keeping-jobs-when-the-connection-drops)
the reservation doesn't die with the socket, so those on a reserved job are
re-sent too.

That healing gets three connect attempts a second apart. A connection that
drops before its tube state is back, or within seconds of the command being
sent again, counts as one of them, as a refused one does: a Docker port forward
takes connections and drops them while its container restarts.

**A worker has no such limit**: what it does with jobs waits for the server for as
long as it's away. See [Workers wait for the server](#workers-wait-for-the-server).

For everything else a server restart typically takes longer than three seconds,
so give the client a budget that outlasts it:

```ruby
Tuber.configure do |config|
  config.connect_retries        = 15   # extra attempts, 0 = a single attempt
  config.connect_retry_interval = 1    # seconds between them
end
```

Both settings cover a cold start (`Tuber.new` while the server is down) and
reconnects on a client you already hold. `connect_retries` defaults to `0` — a
single attempt — which is the historical behaviour.

A consumer blocked in `reserve` is waiting on the server, so it only notices
the socket has died if the server's host says so. A clean restart closes the
connection, but when the host vanishes without a word — a reboot that takes the
network down before the server, a power cut, a partition — the old connection
is left half-open. TCP keepalive (on by default) probes an idle connection after
`keepalive_idle` seconds, every `keepalive_interval` seconds, and gives up after
`keepalive_count` unanswered probes. The blocked read then fails (about 60
seconds with the defaults) and the connection heals as above: the `reserve` is
re-sent on a fresh socket, and the caller never sees the error.

If the server is still down when those attempts run out, a command that doesn't
wait raises `Tuber::NotConnected`, naming why the last connect failed. The connection isn't
given up on: each later command first makes one connect attempt, so commands
fail fast while the server is down, and the first one after it is back
reconnects, replays the tube state and goes ahead. A loop that rescues
`Tuber::NotConnected` and carries on picks up by itself once the server returns.
A connection you closed with `close` stays closed until you call `reconnect!`.

To wait for the server in one place, with a bigger budget than one attempt,
heal the client you have rather than building a new one:

```ruby
begin
  @tube.put 'job'
rescue Tuber::NotConnected
  @tuber.reconnect!   # watched tubes, their weights, the used tube and the
  retry               # reserve mode all come back with it
end
```

A fresh `Tuber.new` starts with no tube state, so a worker that reconnects that
way has to re-watch and re-weight every tube by hand — and will silently fall
back to FIFO if it forgets the reserve mode. `reconnect!` replays all of it.
It takes the same budget as the config, overridable per call:
`@tuber.reconnect!(tries: 30, retry_interval: 2)`.

`reconnect!` waits for a command another thread has in progress on the
connection, and a plain `reserve` is in progress until a job arrives, so it
won't free a worker blocked in one. Keepalive does that: a `reserve` on a server
that vanished fails after about a minute with the defaults.

#### Workers wait for the server

A worker has nothing to do while the server is away, and a job it has finished runs
again if its `delete` never arrives. So these don't run out of tries:

| Command | Waits |
|---|---|
| `reserve` | For as long as it takes |
| `delete`, `release` or `bury`, and `delete_batch`, of a job this client holds | For as long as it takes, if the server has [kept it](#keeping-jobs-when-the-connection-drops) for this client. Otherwise it raises, as there's nothing to wait for |
| `reserve` or `reserve_batch` with a timeout | Up to the timeout, then it raises `Tuber::NotConnected`. A loop of them carries on, and can look at its own stop flag between them. (The one that was waiting when the connection dropped has the usual tries) |
| Anything else, such as a `put` or a new client's first connect | No: it has the tries [above](#surviving-a-server-restart), so a web request doesn't hang |

The tries come after 1, 2, 4 and 8 seconds, and then every 10, starting from
`connect_retry_interval`. What trying again can't fix, such as an address that
answers as something other than Tuber, still raises.

- **To stop one that's waiting**, call `@tuber.close` from another thread. It raises
  `Tuber::NotConnected` within half a second. `jobs.stop!` doesn't end the wait, as it
  doesn't a `reserve`.
- **Another thread's command on the same client waits too**, a `put` included, as it
  does for a `reserve` in progress. Give it a client of its own.
- **It says so**, once when it can't reach the server and once when it can again, in
  `config.logger`, or on standard error without one.

To have an error tracker know as well, set `on_outage`. It's called once an outage
has lasted `outage_after` seconds, so an ordinary restart is none, and again when
it's over:

```ruby
Tuber.configure do |config|
  config.outage_after = 30
  config.on_outage = lambda do |outage|
    next if outage.over?   # it lasted outage.seconds

    ErrorTracker.notify(outage.error, queue: outage.address)
  end
end
```

Each client has outages of its own, so ten workers report ten. It's called from the
thread that's reconnecting, which waits for it, and mustn't use that client. An
error it raises is logged, and the worker carries on.

`config.wait_for_server = false` turns the waiting off, so that a worker raises
`Tuber::NotConnected` once its tries are spent, as before. That suits one that should
exit, for a supervisor to start again.

#### Keeping jobs when the connection drops

After Tuber 0.30.0, a worker keeps the jobs it has reserved when its connection
drops: a proxy or a container restarts, the network blips, or Tuber itself is
upgraded. Before, they went back to the queue at once, so another worker could
start a job the first was still doing, and the first one's `delete` raised.

There's nothing to set up. Before its first reserve, a connection starts a
session under a random ID, and it resumes that when it reconnects:

```ruby
job = @tuber.tubes.reserve
work(job)     # the proxy restarts meanwhile
job.delete    # reconnects, and deletes it. No other worker was given it
```

- **The jobs wait until their TTR runs out**, with their `con:` keys. The client
  [waits for the server](#workers-wait-for-the-server) to settle them, and `touch`
  works as ever once it's back.
- **Over a restart of Tuber** they're kept if it runs with `-b`. Their TTR starts
  again, or 30 seconds if that's longer. After a crash the last `--sync-interval`
  can be lost, a `delete` included, so a job can still run twice then.
- **A worker that exits** gives its jobs back at once, whether it called `close`,
  failed or was sent `SIGTERM`. **One that's killed outright** (`SIGKILL`, out of
  memory, `exit!`) can't, and Tuber can't tell that from a dropped connection, so
  its jobs wait out their TTR, where without a session they'd go back at once.
- **`release` and `bury` can still raise**, if the connection dropped after Tuber
  got the command but before its answer came back. For a `delete`, the gem asks
  whether the job is gone.
- **A forked child** gets a session of its own when it reconnects.

A job whose TTR is long because its work is can have a short one instead, with
[`keep_alive`](#jobs-that-outlast-their-ttr), so it doesn't wait long for a
worker that was killed. Or you can turn sessions off, for every client or one:

```ruby
Tuber.configure { |config| config.sessions = false }
Tuber.new('127.0.0.1', session: false)
```

Or give a worker's session a name. Started again under it, the worker gives back
the jobs it was killed with as soon as it reserves, and they count as lost, so
one that kills its worker every time is still buried in the end:

```ruby
Tuber.new('127.0.0.1', session: "worker-#{slot}")
```

Only one client may use a name at a time, so it's not for workers that overlap
in a deploy: a second one takes the first's jobs, and the first goes on under a
random ID. Anyone who knows a session's ID can take its jobs, too.

Beanstalkd and older Tubers have no sessions, and jobs go back to the queue there
as they did before.

### Tubes

Tubes are named work queues. Jobs are `put` into the used tube and `reserve`d from watched tubes. Each tube has a _ready_, _delayed_, and _buried_ queue.

```ruby
@tube = @tuber.tubes.find("some-tube")

# Watch tubes for reserving jobs
@tuber.tubes.watch!('some-tube')        # watch only these tubes
@tuber.tubes.watch('another-tube')       # append to watch list
@tuber.tubes.ignore('some-tube')         # stop watching

# List tubes
@tuber.tubes.all       # => [<Tube name='foo'>, <Tube name='bar'>]
@tuber.tubes.used      # => <Tube name='bar'>
@tuber.tubes.watched   # => [<Tube name='foo'>]

# Manage tubes
@tube.pause(3)        # pause for 3 seconds
@tube.clear           # delete all jobs
@tube.flush           # delete all jobs, returns count
@tube.flush_buried    # delete only buried jobs (Tuber only), returns count
```

Each client manages two separate concerns: **use**/**using** controls where `put` places jobs, and **watch**/**watching** controls where `reserve` takes jobs from. These are fully orthogonal.

A tube's name is up to 200 bytes of letters, digits and `- + / ; . $ _ ( )`, not
starting with `-`, as for beanstalkd and Tuber. `use`, `watch`, `ignore` and a
tube's own commands raise `Tuber::InvalidTubeName` before sending anything for a
name outside that, so a name built from user input can't break the command line:
sent, `"jobs\r\nflush-tube default"` would empty the default tube.

### Jobs

A job has a body (string) and metadata. The typical lifecycle:

```
   put            reserve               delete
  -----> [READY] ---------> [RESERVED] --------> *poof*
```

Jobs are in one of three states:

| State   | Description |
| ------- | ----------- |
| ready   | Waiting to be reserved and processed. |
| delayed | Waiting to become ready after a delay. |
| buried  | Held aside after failure, waiting to be kicked. |

#### Inserting jobs

```ruby
@tube.put "job-data-here"
@tube.put({foo: 'bar'}.to_json)
@tube.put "job-data-here", pri: 1000, delay: 50, ttr: 200
```

- **pri** — integer < 2^32, lower values run first (default: 65536)
- **delay** — seconds to wait before the job becomes ready (default: 0)
- **ttr** — time to run, seconds a worker has to finish the job (default: 120)

On Tuber, `put` also takes `idp:`, `con:`, `rate:`, `grp:` and `aft:` (see below).
Their keys are up to 200 bytes of letters, digits and `- + / ; . $ _ ( )`, not
starting with `-`. `put` raises `ArgumentError` before sending anything for a
key outside that, or for a `pri`, `delay` or `ttr` that isn't a whole number, so
a key built from user input can't break the command line.

A reply the command can't have raises `Tuber::MalformedReply`: a word no reply
to it starts with, such as a put answered `STORED 1`, or one that isn't a number
where the reply has one, as in `INSERTED one`. It isn't a success, and it isn't
a refusal either: what the command did is unknown, as when the connection drops
before the reply, so the put may have stored its job. Where the next reply starts
can't be known, so the connection drops the socket, and the next command
reconnects. `e.reply` and `e.cmd` have the two lines.

#### Inserting many jobs

`put_batch` takes `[body, options]` pairs, each as `put` takes them, and returns
what `put` returns for each job:

```ruby
results = @tuber.tubes["emails"].put_batch([
  ["body 1", { pri: 10 }],
  ["body 2", { idp: "report-42" }],
  ["body 3"],
])
# => [{status: "INSERTED", id: "41"}, {status: "INSERTED", id: "7", state: "READY"}, ...]
```

On a Tuber with `put-batch` (it reports `max-put-batch` in `stats`), the jobs go
up to 1000 at a time in one command: one round trip, and on a server that
fsyncs every write (`--sync-interval 0`), one fsync. Everywhere else
(beanstalkd, Tuber up to 0.17) the gem sends one `put` per job. The results and
errors are the same either way.

The jobs are tried in order, and the first one the server refuses stops the
call, so the jobs that got in are always the first ones. The refusal raises the
error `put` would, and its `inserted` holds the results of the jobs before it:

```ruby
begin
  @tube.put_batch(jobs)
rescue Tuber::OutOfStorageError, Tuber::OutOfMemoryError => e
  retry_later(jobs.drop(e.inserted.size)) # the refused job and the ones never tried
end
```

- A draining server is waited on and the refused job resent, as for `put`.
- A body over the server's `max-job-size` raises `Tuber::JobTooBigError` naming
  it, before any job is sent.
- A job with an option `put` would refuse raises `ArgumentError`, before any
  job is sent.
- If the connection drops, the socket error is raised (or `Tuber::NotConnected`,
  if the reconnect after it fails) and nothing is resent, as for `put`: the
  jobs sent last may or may not have got in.
- Each job is a pair even without options (`["body"]`): a Hash can't stand for a
  job, because bodies can be Hashes too.

Every error `put_batch` raises that the server or the connection caused is
tagged `Tuber::PutBatchFailure`, keeping its class. Its `inserted` holds the
results of the jobs that got in, and its `in_doubt` how many after those may
have: the chunk whose reply was lost when the connection dropped, or the one
`put` where the server has no `put-batch`, and 0 otherwise. The jobs after those
were never sent:

```ruby
begin
  @tube.put_batch(jobs)
rescue Tuber::PutBatchFailure => e
  retry_later(jobs.drop(e.inserted.size + e.in_doubt))      # never sent
  check_by_hand(jobs.drop(e.inserted.size).first(e.in_doubt)) # may be in already
end
```

Jobs with `idp:` keys can be sent again from the first one in doubt,
`jobs.drop(e.inserted.size)`: the server takes each key only once.

A wrapper that sends the jobs over more than one call can say what got in
across them with `Tuber::PutBatchFailure.tag(error, inserted, in_doubt)`, which
replaces what the error says and returns it. Tests can use it to make the
error a failed `put_batch` would raise.

#### Reserving and processing jobs

```ruby
job = @tuber.tubes.reserve      # blocks until a job is available
job = @tuber.tubes.reserve(5)   # wait up to 5 seconds

puts job.body
puts job.tube
puts job.stats.state  # => 'reserved'
puts job.reserve_stats.releases  # => 2, as of the reserve (Tuber 0.20.0+)
puts job.reserve_stats.releases_since_kick  # => 0 if it was kicked after those (Tuber 0.34.0+)
puts job.reserve_stats.time_ready  # => 4, the seconds it was ready before that (Tuber 0.25.0+)

job.touch    # extend ttr (see below for work that outlasts it)
job.delete   # success
job.release delay: 5  # retry later
job.bury     # set aside for inspection
job.bury reason: error  # and say why (see below)
```

A bury's `reason:` is one word that says why, for telling a tube's buried jobs
apart: an exception, for the name of its class, or a name of your own. It's in
the job's stats until the job is kicked. A message raises `ArgumentError`, as
Tuber would refuse it: use an error tracker for those. Reasons need a Tuber
after 0.30.0. Beanstalkd and older Tubers refuse one, so the gem buries the job
again without it, which costs a round trip more.

```ruby
begin
  fetch(job.body)
rescue Net::ReadTimeout => error
  job.bury reason: error
end

@tube.peek(:buried).stats.bury_reason  # => "Net::ReadTimeout"
@tube.peek(:buried).stats.buried_at    # => 2026-12-15 14:03:11.482019 UTC
```

Tuber gives a reason for the jobs it buries itself: `timeout` or `disconnect`
for one lost too many times in a row, and `unreadable-body`.

From Tuber 0.20.0, a reserved job comes with its stats, `job.reserve_stats`:
the connection asks for them with `reserve-meta on` before its first reserve.
`tube` and `ttr` come from them, and while you hold the job so do the pri and
delay `release` and `bury` default to, so none of those asks the server with
`stats-job`. The exception is the pri of a job put with an `idp:` key: a put
with the same key while you hold it is a duplicate, and raises the job's pri
if the put's is more urgent, so `release` and `bury` ask for it and keep the
raise. They're as of the reserve: `job.stats`, `job.pri` and `job.delay`
still ask, for the job as it is now. From beanstalkd or an older Tuber,
`reserve_stats` is nil and each of those asks `stats-job`, as before. To go
without them, send `reserve-meta off` yourself: the connection keeps that
across reconnects.

#### Peeking and kicking

```ruby
@tuber.jobs.find(123)       # peek at a specific job
@tube.peek(:ready)              # peek at next ready job
@tube.peek(:buried)
@tube.peek(:delayed)

@tuber.tubes['some-tube'].kick(3)  # kick 3 buried jobs back to ready
```

#### Listing buried jobs, and retrying some (after Tuber 0.30.0)

`list_buried` says which of a tube's jobs are buried, since when and what for,
the longest buried first:

```ruby
@tube.list_buried.map(&:bury_reason).tally  # => {"Net::ReadTimeout"=>41, "KeyError"=>3}

job = @tube.list_buried(reason: KeyError).first
job.id         # => 42
job.buried_at  # => 2026-12-15 14:03:11.482019 UTC
job.releases   # => 2, and the rest of a job's stats
@tuber.jobs.find(job.id).body
```

`reason:` takes what `bury` does, and has to match whole. `after:` lists only jobs
buried after a time, such as a deploy. Once the `KeyError` is fixed, retry those
and leave the rest buried:

```ruby
@tube.kick_buried(1000, reason: KeyError)  # => 3, how many were kicked
```

A list is at most 1000 jobs, or `limit:` if that's less. To go through more, ask
for those after the last one, until there are none:

```ruby
page = @tube.list_buried
until page.empty?
  page.each { |job| puts job.id }
  page = @tube.list_buried(after: page.last.buried_at)
end
```

To retry a lot of jobs a few at a time, give every call the time you started as
`before:` (Tuber 0.32.0+). A job that fails again is buried again behind the
rest, so without it you'd come round to the same jobs and never run out:

```ruby
started = Time.now
sleep 10 until @tube.kick_buried(100, before: started).zero?
```

`kick_buried` without a reason kicks the longest buried, and unlike `kick` it
never kicks delayed jobs. If the connection drops before its answer comes back
it raises, as `kick` does, since jobs may have been kicked already.

`@tuber.jobs.list_reserved` lists the jobs this connection has reserved, with
each one's `time_left`. Beanstalkd and older Tubers raise
`Tuber::UnknownCommandError` for all three.

A worker that gives up on a job after so many tries should count them with
`releases_since_kick`, not `releases`. It goes back to 0 when the job is kicked, so
a job buried for using up its tries, then kicked once the bug is fixed, has all its
tries again (Tuber 0.34.0+). `releases` never goes back, so with it the job is
buried again the first time it fails. Beanstalkd and older Tubers have only
`releases`. `process!` [does this](#automatic-processing) itself.

#### Cancelling a stuck job (Tuber 0.34.0+)

A job whose worker hangs but keeps touching it, or went away and left it in a
[session](#keeping-jobs-when-the-connection-drops), can stay reserved for hours,
with its `con:` and `idp:` keys. `delete` from another client is
`Tuber::NotFoundError`, but `cancel` deletes a job in any state, whoever has it:

```ruby
@tuber.jobs.cancel(42)  # => true
@tuber.jobs.cancel(42)  # => false, there's no such job
```

**It doesn't stop the work.** The worker finds out when it next touches, deletes,
releases or buries the job, which raise `Tuber::NotFoundError`, and its `con:` key
is free at once, so another job with that key can start beside it. To stop the
work, stop the worker.

The work wasn't finished, so its `idp:` key starts no cooldown, and a put with that
key queues a new job. The job leaves its `grp:` groups, so `aft:` jobs waiting on
one it was last in can run: cancel them first if they shouldn't. If the connection
drops before the answer it raises, rather than send it again and get `false` for a
job the first one cancelled. Beanstalkd and older Tubers raise
`Tuber::UnknownCommandError`.

#### Jobs that outlast their TTR

A TTR long enough for the longest job is also how long that job is stuck when its
worker is killed, with its `con:` and `idp:` keys. `keep_alive` touches the jobs a
client holds for as long as the block runs, so the TTR can be short:

```ruby
@tube.put feed_url, ttr: 120

job = @tuber.tubes.reserve
@tuber.jobs.keep_alive(every: 30, max: 4 * 3600) { import(job.body) }  # returns what the block does
job.delete
```

| What happens | Result |
|---|---|
| The import takes an hour | The job stays reserved, and is then deleted as usual |
| The worker is killed | The job goes back to its queue within 2 minutes |
| The connection drops | The next touch reconnects. In a [session](#keeping-jobs-when-the-connection-drops) the job is still this client's |
| The import hangs | The touches stop after 4 hours, and the job goes back when its TTR runs out |

It covers a whole `reserve_batch` with one `touch-all`, less the jobs the block has
settled. On beanstalkd, which has no `touch-all`, it touches each job instead.

- **Lower the TTR too.** A touch gives a job its own TTR again, so one put with 23
  hours still waits that long for a killed worker. Make it at least three times
  `every`: a touch is late when the block is busy with another command on the same
  client, such as a reserve, or in C code that stops Ruby's other threads.
- **`max` is for work that hangs**, which touches alone would keep reserved for ever.
  Make it longer than the work should ever take. The block isn't interrupted, so
  work that's only slow can then run twice, and a worker that's stuck stays stuck
  until something restarts it.
- **It warns** when it stops at `max`, and when a job was lost all the same, since
  another worker may then be running it too, unless it was
  [cancelled](#cancelling-a-stuck-job-tuber-0340). That goes to `config.logger`, or
  to standard error without one.

#### Running a worker

`Tuber::Worker` runs jobs on several threads until the process is sent `TERM` or
`INT`:

```ruby
worker = Tuber::Worker.new

worker.lane(tubes: { "critical" => 6, "default" => 2 }, threads: 4) do |job|
  import(job.body)
end

worker.lane(tubes: "search-updates", batch: 1000, retries: 5) do |jobs|
  search.push(jobs.map(&:body))
end

worker.on_connect { |client| client.cons.default("shopify", limit: 4) }
worker.on_error { |error, job| ErrorTracker.notify(error) }
worker.run
```

Each lane has threads of its own, so slow jobs in one don't hold up another's.

`on_connect` is given each thread's own client before it takes a job, for the limits of
[`con:`](#limits-on-the-key-tuber-0220) and [`rate:`](#rate-keys-tuber-0240) keys, say, or
`client.tubes.reserve_mode(:weighted)` for a lane whose weights should work that way. The
client puts all of those back itself when it reconnects, so it isn't called again.

| Option | |
|---|---|
| `tubes:` | One, an Array, or a Hash with weights. Weights share out the threads' time (Tuber's `weighted-fair` mode); without them the most urgent job in any of the tubes comes first |
| `threads:` | How many, 1 unless given. Each has its own connection |
| `batch:` | Gives the block up to this many jobs at once, as an Array: those that are ready, without waiting for more (Tuber only) |
| `retries:` | How often to try a job again when the block raises, 0 unless given. The waits start at about 5 seconds and double, up to 5 minutes. A kick starts the count again (Tuber 0.34.0+) |
| `keep_alive:` | Seconds a job may take before its TTR is left to run out, 4 hours unless given (see [above](#jobs-that-outlast-their-ttr)) |

| What happens | The worker |
|---|---|
| The block returns | Deletes the job |
| It raises | Logs it, calls `on_error`, and releases the job for a retry or buries it, with the error's class as the reason |
| It deleted, released or buried the job itself | Leaves the job alone. In a batch, that goes for each job |
| The server is away, at the start or later | [Waits for it](#workers-wait-for-the-server) |
| `TERM`, `INT` or `worker.stop!` | Takes no more jobs, and gives those running 8 seconds, or `Tuber::Worker.new(shutdown_timeout: 25)`. It releases what's left, so another worker can start it at once |
| A thread dies, as of `NoMemoryError`, or `on_connect` raises | Stops, and `run` raises the error, so that whatever runs the process starts a whole one again |

Everything it logs goes to `config.logger`, or to standard error without one. With
`Tuber::Worker.new(session: "worker-1")`, a worker that was killed gives its old jobs
back as soon as it's started again: the name is a
[session's](#keeping-jobs-when-the-connection-drops), so only one worker may use it at
a time.

`Tuber.current_job` is the job the current thread is running, here and in `process!`.
A batch has several, so there it's nil unless the block says which one it's on, with
`Tuber.with_current_job(job) { ... }`.

#### Automatic processing

`process!` is the older loop, on one thread. [`Tuber::Worker`](#running-a-worker) does more.

Register handlers for tubes and let `process!` loop over incoming jobs:

```ruby
@tuber.jobs.register('some-tube', retry_on: [SomeError]) do |job|
  do_something(job)
end

@tuber.jobs.register('other-tube') do |job|
  do_something_else(job)
end

@tuber.jobs.process!
```

The loop reserves a job, calls the matching handler, then: deletes on success, releases on `retry_on` errors, and buries on other exceptions. A handler that releases, buries or deletes its own job keeps that choice: the loop leaves the job alone. Raise `AbortProcessingError` to stop the loop.

A job the loop buries has the error's class as its reason, so `stats.bury_reason` is `"KeyError"`, say (after Tuber 0.30.0). For a job that ran out of retries it's the last error's.

`max_retries` counts the releases since the job was last kicked, so kicking a job that ran out of retries gives it all of them again (Tuber 0.34.0+). Beanstalkd and older Tubers don't keep that count, so there the loop counts all of a job's releases, and a job kicked after running out is buried again the first time it fails.

From Tuber 0.20.0 a job the loop deletes, releases for a retry or buries costs two round trips: the reserve, and the delete, release or bury. The tube that picks the handler, and the release count and pri a retry needs, come with the job. A job whose retries are used up costs a `stats-job` more, to check that it's still there before it's buried. From beanstalkd or an older Tuber, the tube, the release count and each pri cost a `stats-job` as well. A bury costs one round trip more from beanstalkd or a Tuber up to 0.30.0, which refuse its reason.

### Job Dependencies (Tuber only)

When using [Tuber](https://github.com/tuberq/tuber), you can group related jobs and chain dependent work using the `grp:` (group) and `aft:` (after) options on `put`. After-jobs are held until every job in the group they depend on has been deleted:

```ruby
# Fan-out: enqueue grouped work
@tube.put "import-row-1", grp: "import"
@tube.put "import-row-2", grp: "import"

# Fan-in: this job waits until all "import" jobs are deleted
@tube.put "send-summary", aft: "import"
```

Chain stages together by combining `aft:` and `grp:` on the same job to build a simple DAG pipeline:

```ruby
@tube.put "row-1", grp: "extract"
@tube.put "row-2", grp: "extract"
@tube.put "transform", aft: "extract", grp: "transform"
@tube.put "load",      aft: "transform"
```

Here `transform` waits for the extract group to finish, then becomes part of the `transform` group. `load` waits for `transform` to complete.

Buried jobs block group completion — kick them to let the group finish. Group names are global and can span multiple tubes.

Two groups can need the same work. Put it twice with one [`idp:` key](#unique-jobs--idempotency-tuber-only) and each group's `grp:`, and the one job is in both, so both wait for it (Tuber 0.33.0+):

```ruby
@tube.put "price-book-9", idp: "book-9", grp: "list-a"
@tube.put "price-book-9", idp: "book-9", grp: "list-b"
@tube.put "total-list-b", aft: "list-b"

@tuber.jobs.find(1).stats.groups  # => ["list-a", "list-b"]
```

A put that would make groups wait on each other raises `Tuber::BadFormatError` and changes nothing. Up to Tuber 0.32.0 the second put's group was dropped without an error, so `total-list-b` could run too early. There, `groups` is nil and `group` has the job's one group.

To find why an after-job isn't running, list the unfinished groups (Tuber 0.23.0+) and look for one with jobs waiting on it:

```ruby
@tuber.tubes.list_groups
# => ["import", "transform"]

stats = @tuber.tubes.stats_group("import")
stats.waiting_jobs  # => 1, after-jobs held until the group finishes
stats.buried        # => 1, what's holding it up
stats.buried_jobs   # => [42], their ids, oldest bury first (Tuber 0.34.1+)
```

`buried_jobs` names at most 50, and is `[]` when none are buried. Kick or delete
them to let the group finish. To know when to look, `@tuber.stats.current_groups_stuck`
counts the groups with a buried job and after-jobs waiting (Tuber 0.34.1+): alert
when it's above 0.

### Unique Jobs / Idempotency (Tuber only)

Prevent duplicate jobs with the `idp:` (idempotency key) option. If a job with the same key already exists in the tube, the original job's id is returned, with its state, instead of creating a duplicate:

```ruby
@tube.put "send-report", idp: "daily-report"
# => {status: "INSERTED", id: "1"}

@tube.put "send-report", idp: "daily-report"
# => {status: "INSERTED", id: "1", state: "READY"}  (same job, no duplicate created)
```

The key is scoped to the tube and cleared when the job is deleted, so the same key can be reused afterwards.

If the job is buried, the put kicks it and the state is `"KICKED"`, so asking for the work again tries it again (Tuber 0.32.0+). It runs with its own body, not the new put's, unless tuber can't read that, as when the disk damaged it: then it takes the put's body (Tuber 0.34.0+). Up to Tuber 0.31.0 the state is `"BURIED"` and nothing runs until the job is kicked or deleted, and so it is in 0.32.0 and 0.33.0 for a job whose body can't be read.

Add a cooldown TTL to keep deduplicating for N seconds after deletion — useful for preventing rapid resubmission:

```ruby
@tube.put "send-report", idp: ["daily-report", 300]
```

Or hold the key only until a worker reserves the job, with `:until_reserved` (Tuber 0.33.0+). A put while the job runs then queues another, which is what you want when the running job may have read its data before the change:

```ruby
@tube.put "index-product-7", idp: ["product-7", :until_reserved]
# => {status: "INSERTED", id: "1"}

# A worker reserves job 1, then product 7 changes twice:
@tube.put "index-product-7", idp: ["product-7", :until_reserved]
# => {status: "INSERTED", id: "2"}
@tube.put "index-product-7", idp: ["product-7", :until_reserved]
# => {status: "INSERTED", id: "2", state: "READY"}  (job 2 hasn't started, so it will see this change too)
```

The two can run at once, and job 1 could finish last and save the older answer. If that matters, add a `con:` key to run them one at a time: `idp: ["product-7", :until_reserved], con: "product-7"`. A job that's released or buried, or whose worker is lost, takes its key back. An older Tuber raises `Tuber::BadFormatError` and queues nothing, so update it first.

To see what a key names without putting a job, ask for its stats (Tuber 0.23.0+):

```ruby
@tube.stats_idp("daily-report").state          # => "ready"
@tube.stats_idp("daily-report").cooldown_left  # => 280, once the job is deleted and its state is "deleted"
@tube.stats_idp("never-put")                   # => nil: a put with this key would queue a new job
```

While a job put with `:until_reserved` is reserved, that's nil too. `idempotency_until`, there and in the job's stats, is `"reserved"` for such a job and `"deleted"` for any other with a key (Tuber 0.33.0+).

### Concurrency Keys (Tuber only)

Limit parallel processing of related jobs. When a job with a concurrency key is reserved, other ready jobs sharing the same key are hidden from `reserve` until the reservation ends:

```ruby
# Only one job per user can be processed at a time
@tube.put "process-user-42", con: "user-42"
@tube.put "process-user-42-again", con: "user-42"
```

The second job won't be reserved until the first is deleted, released, or buried. Set a higher limit to allow N concurrent reservations:

```ruby
# Allow up to 3 concurrent API jobs
@tube.put "api-call-1", con: ["api", 3]
@tube.put "api-call-2", con: ["api", 3]
```

#### Limits on the key (Tuber 0.22.0+)

`tuber.cons.set` gives a key a limit in the server, which overrides every job's
`[key, n]` at once, up or down, across every tube and worker:

```ruby
tuber.cons.set("shopify", limit: 4)
# => #<struct Tuber::Cons::SetResult limit=4, applied=true>
@tube.put url, con: "shopify"
```

`limit: 0` pauses the key, leaving its running jobs to finish, and `nil` clears
the limit. `if_limit:` makes it a compare-and-set against the limit in force: if
that isn't the one given, nothing changes and `applied?` is false. `nil` there
expects no limit set, and 0 a paused key.

`tuber.cons.stats("shopify")` shows the key's limit and whether it's set, and its
reserved and ready jobs; `tuber.cons.list` lists the keys with a limit set.

To limit how often a key's jobs start, see [Rate Keys](#rate-keys-tuber-0240).

**Tuber 0.22.0 and 0.23.0 hold limits in memory only**, so a restart puts them
back to the jobs' `[key, n]`. Later ones keep them, if they have a WAL (`-b`).
For one that doesn't, register your app's limits with `default` when it starts.
The connection sends them now and on every reconnect, each only if the key has
none, so they come back when tuber does, before the command that found it gone,
and a value changed by hand stays:

```ruby
tuber.cons.default("shopify", limit: 4)
```

Since a key that has a limit keeps it, a changed `default` takes effect only once
the key has none: change a key's limit with a plain `set`. A default refused on a
reconnect is skipped with a warning on stderr.

From Tuber 0.22.0 a job's `concurrency_limit`, in `reserve_stats` and `stats`,
is its key's limit in force, not the `n` the job was put with. Tuber deprecates
`[key, n]` in favour of the key's limit, and drops it at 1.0.

### Rate Keys (Tuber 0.24.0+)

A rate key limits how often its jobs start, across every tube and worker. The
job names the key, and the interval, the least time in milliseconds between
starts, is set in the server, so it can be changed for jobs already queued:

```ruby
# At most 2 requests a second to Shopify, however many workers there are
tuber.rates.set("shopify", interval: 500)
@tube.put order.to_json, rate: "shopify"
```

A key without an interval holds nothing back, so jobs can carry one from the
start and be slowed later. An interval is measured from the key's last start, and
an idle key saves nothing up, so there are no bursts. While a key waits its
interval out, `reserve` hands out other jobs, and a reserve that's waiting takes
the key's next job the moment it ends.

`rate:` says how often jobs start and `con:` how many run at once. They're
separate, so a job can have both:

```ruby
# One job at a time for each order, all of them within Shopify's rate limit
@tube.put order.to_json, con: "order-#{order.id}", rate: "shopify"
```

`nil` clears an interval, and an `ActiveSupport::Duration` works as one.
`interval: 0` raises `ArgumentError`: it could be meant as a pause, and would be
the opposite. To pause, use `tube.pause`, or `tuber.cons.set(key, limit: 0)` for a
con key.

`if_interval:` makes `set` a compare-and-set, so a worker that's throttled can
back off without ten workers each doubling the interval:

```ruby
rescue TooManyRequests
  seen = (job.reserve_stats || job.stats).rate_interval
  slower = (seen * 2).clamp(1000, Tuber::Rates::MAX_INTERVAL)
  tuber.rates.set("shopify", interval: slower, if_interval: seen)
```

All but the first get `applied?` false, and the interval in force.

`tuber.rates.stats("shopify")` shows the key's interval, how long until it lets
another job start, and its ready jobs; `tuber.rates.list` lists the keys with an
interval.

With a WAL (`-b`), Tuber keeps intervals over a restart. Without one, register
your app's with `default` when it starts. The connection sends it now and on every
reconnect, each time only if the key has none:

```ruby
tuber.rates.default("shopify", interval: 500)
```

As with `cons.default`, a key keeps an interval it has, so change one with `set`.

An older Tuber refuses a put with `rate:`, raising `Tuber::BadFormatError`, so
upgrade the server before the apps that use it.

#### Moving from `con:` intervals

Before 0.17, `tuber.cons` set intervals too, for a `con:` key. Its `interval:` and
`if_interval:` now raise `ArgumentError`. To move an app to `rate:`:

1. Upgrade Tuber.
2. In one deploy, update the gem, add `rate:` to the puts that had a paced `con:`
   key, and set the interval with `tuber.rates`.
3. When nothing runs the older gem, and the jobs put before the deploy are done,
   clear the old interval. Restarting Tuber clears them all, or for one key:

```ruby
tuber.connection.transmit("con-set shopify interval=-")
```

Until step 3 the server still applies the old interval. That paces the jobs put
without `rate:`, but it also holds back the new ones, if it's the longer.

### Weighted Tubes (Tuber only)

By default, `reserve` picks the highest-priority job across all watched tubes. Switch to weighted mode to select tubes randomly in proportion to their weight:

```ruby
@tuber.tubes.watch('email')
@tuber.tubes.watch('notifications', weight: 2)
@tuber.tubes.watch('batch-jobs', weight: 6)

@tuber.tubes.reserve_mode(:weighted)

job = @tuber.tubes.reserve  # batch-jobs selected 6x as often as email
```

Tubes default to weight 1. Switch back with `reserve_mode(:fifo)`.

Weights and reserve mode are per-connection server state. The client remembers
both and replays them if the connection has to be re-established, so a worker
that heals across a server blip keeps reserving by weight.

### Batch Reserve (Tuber only)

Reserve multiple jobs atomically in a single call:

```ruby
jobs = @tuber.tubes.reserve_batch(10)  # up to 10 jobs

jobs.each do |job|
  process(job)
  job.delete
end
```

A count over the server's limit (`max-reserve-batch` in `stats`, or 1000 on a
Tuber that doesn't report it) asks for that many instead.

By default `reserve_batch` is non-blocking — it returns whatever is ready
immediately, possibly an empty array. Pass a timeout (in seconds) to long-poll
instead: the call blocks until the first job arrives, then drains everything
ready up to `count`, or returns an empty array when the timeout elapses. This
avoids hot-looping a worker on empty polls.

```ruby
jobs = @tuber.tubes.reserve_batch(10, 30)  # block up to 30s for the first job
```

While blocked, a positive-timeout batch reserve may raise
`Tuber::DeadlineSoonError` if one of the connection's already-reserved jobs
is about to hit its TTR — service that job, then reserve again.

### Batch Touch (Tuber 0.12.0+)

A batch reserve starts the TTR clock on every job at the same instant, but a
worker processes them serially — so the tail of a large batch can expire and
return to the queue while the worker is still busy. `touch_all` extends the TTR
of every job the connection currently holds in a single command:

```ruby
jobs = @tuber.tubes.reserve_batch(10)

jobs.each do |job|
  process(job)
  job.delete
  @tuber.jobs.touch_all   # heartbeat whatever is still held
end
```

No ids are sent: the server tracks the reserved set per connection, so jobs
already deleted, released, buried or lost to a TTR timeout are simply absent.
Each job keeps its own TTR — deadlines are extended individually, not levelled
onto a common value.

That needs a job to be done well within the TTR.
[`keep_alive`](#jobs-that-outlast-their-ttr) sends it from a thread instead.

The return value is how many jobs the connection *actually* still holds. A count
lower than expected means jobs hit their TTR and went back to the queue while the
worker was busy — otherwise invisible, since nothing notifies a worker that it
lost a job.

### Recurring Schedules (Tuber only)

Tuber can run an app's recurring jobs itself, so the app needs no scheduler
process (whenever, rufus-scheduler, sidekiq-cron, a `bin/scheduler` container).
The app sends its complete schedule under a name of its choosing, the *owner*,
and tuber puts each entry's body into its tube at the times the entry names. A
fire is an ordinary put: workers reserve, delete and bury it like any other job.

```ruby
tuber = Tuber.new

result = tuber.schedules.sync("splat") do |s|
  s.add "monitor_evaluation", tube: "splat.checkins", every: 60,
        body: { class: "Monitors::EvaluateJob", args: [] }.to_json,
        idp: "monitor_evaluation", pri: 1024
  s.add "histogram_rollup", tube: "splat.maintenance", cron: "5 * * * *",
        body: { class: "Analytics::HistogramRollupJob", args: [] }.to_json,
        idp: "histogram_rollup", con: "maintenance", pri: 1024
  s.add "data_retention", tube: "splat.maintenance",
        cron: "0 2 * * *", zone: "Australia/Melbourne",
        body: { class: "Maintenance::RetentionJob", args: [] }.to_json,
        idp: "data_retention", con: "maintenance", pri: 1024
end
result.to_h  # => {added: 3, changed: 0, removed: 0, unchanged: 0}
```

- **Send the complete set every time.** An entry you leave out is removed. An
  edited entry keeps its name and is updated in place. An identical sync changes
  nothing, not even when entries next fire, so every replica may run it.
- **An empty set is refused** with `ArgumentError`, since it would remove every
  entry the owner has. Pass `allow_empty: true` when that is what you mean.
- **Sync when a release starts, not on reconnect.** Use a release step (a Kamal
  `pre-deploy` hook, a Heroku `release` phase) or sync once at process boot.
  Tuber keeps schedules across its own restarts (with `-b`), and during a
  rolling deploy an old process re-syncing after a reconnect would put back
  entries the new release removed. The gem never syncs on its own.
- A sync uses a short-lived connection of its own, so a worker blocked in
  `reserve` on the client's connection doesn't hold it up.

`s.add` takes the entry's name and:

| Option | |
| --- | --- |
| `tube:`, `body:` | Required. The body goes through `job_serializer`, as for `put` |
| `cron:` | 5-field cron or a macro (`"@daily"`); `zone:` adds an IANA zone (default UTC) |
| `every:` | Seconds, or `"10m"`, `"1h"`, `"1d"`, aligned to the Unix epoch; `offset:` shifts it |
| `spec:` | The spec as tuber reads it, instead of `cron:` or `every:` |
| `pri:`, `delay:`, `ttr:` | As for `put`, with the same defaults |
| `idp:`, `con:`, `rate:`, `grp:`, `aft:` | As for `put`: `idp: "key"`, `["key", ttl]` or `["key", :until_reserved]`, `con: "key"` or `["key", limit]` |
| `catchup:` | For ticks missed while tuber was down: `:once` (default) fires once for the gap, an Integer fires it only if at most that many seconds late, `:never` skips it |

A `con:` value is a key, not a number: every job with `con: "maintenance"`
shares one slot, so entries that share it run one after another.

Anything tuber would refuse that the gem can see — a bad name, two specs, a body
that isn't a String — raises `ArgumentError` before anything is sent. When tuber
refuses the sync, it raises `Tuber::ScheduleSyncError`, and nothing changed: the
previous schedule keeps running. `#entry` names the refused entry (nil when tuber
refused the sync as a whole) and `#status` gives tuber's reply, such as
`BAD_SCHEDULE` for a zone typo like `Australia/Melborne`. The one exception is
`#applied?`: the commit took effect but tuber couldn't write it to disk
(`INTERNAL_ERROR`). It runs until tuber restarts, so sync again once the disk is
fixed.

```ruby
begin
  tuber.schedules.sync("splat") { |s| ... }
rescue Tuber::ScheduleSyncError => e
  Rails.logger.error(e.message)  # names the entry and the reason
end
```

To see what tuber holds:

```ruby
tuber.schedules.list            # => [["splat", "data_retention"], ...] across owners
tuber.schedules.list("splat")
stats = tuber.schedules.stats("splat", "data_retention")  # nil if there's no such entry
stats.next_fire                 # => 2026-10-12 02:00:00 +1100 (next_fire_2, next_fire_3 too)
stats.last_result               # => "INSERTED 4711"
stats.buried_streak             # => 0
```

**`idp:` and buried jobs.** With `idp:`, a fire is skipped while the previous
fire's job is still in the tube, which is what you want when a run outlasts its
interval. With `[key, :until_reserved]` (Tuber 0.33.0+) it's skipped only
while that job waits for a worker. A *buried* job keeps its key too. From Tuber
0.32.0 the next fire kicks it, so it's tried again once for each fire that finds
it buried. Up to 0.31.0 every later fire queues nothing until it is kicked or
deleted.
`buried_streak` counts the fires in a row that found it buried: alert when it is
above 0.

Tuber's [scheduling guide](https://github.com/tuberq/tuber/blob/main/docs/scheduling.md)
covers spec syntax, daylight saving, catch-up and monitoring.

### Stats

```ruby
@tuber.stats                            # server-wide stats
@tuber.tubes['some-tube'].stats         # tube stats
@tuber.jobs[some_job_id].stats          # job stats
```

To count jobs, `total_jobs` starts again at each restart, and counts the jobs a
restart replays from the WAL as well as new puts. `total_jobs_created` (Tuber
0.34.1+) is every job the server has ever created: the newest job's id, which
with `-b` a restart keeps. From beanstalkd or an older Tuber
`@tuber.stats[:total_jobs_created]` is nil.

```ruby
@tuber.stats.total_jobs          # => 3, since the last restart
@tuber.stats.total_jobs_created  # => 1_284_113, ever
```

#### How long jobs wait and run (Tuber 0.25.0+)

A tube's stats have how long its jobs waited to start (`time_ready_*`), were held
by a worker (`time_reserved_*`), and took from put to delete (`time_total_*`).
Each has a `mean`, `p50`, `p95`, `p99`, `sum`, `samples` and `within`, in seconds:

```ruby
stats = @tuber.tubes['some-tube'].stats

stats.longest_time_ready  # => 12, how long the longest-waiting job has waited: alert on this
stats.time_ready_p95      # => 1.835008
stats.time_reserved_mean  # => 2.402161

# The share of jobs that started within 30 seconds. `within` counts the jobs that
# took up to each of 16 times, from 0.001 to 86400.
stats.time_ready_within[30].fdiv(stats.time_ready_samples)  # => 0.94

# The kinds of job in the tube, by how long they run: 68.9% take about 35 ms,
# and 31.1% about 5.8 seconds.
stats.time_reserved_groups  # => { 0.035 => 0.689, 5.82 => 0.311 }
```

The `within` counts, `sum` and `samples` are since the tube was created, and the
rest are of recent jobs. Tuber drops a tube, stats and all, once it has no jobs
and no connection is using or watching it, so they can start again from 0. All
of them are nil from an older Tuber or beanstalkd.

Jobs wait because no worker is free, or because a `con:` or `rate:` key or a
pause is holding them back, and more workers help only with the first.
`time_short_of_workers` (Tuber 0.26.0+) tells you which:

```ruby
# The seconds the tube has had a job that could start, and no worker free to take it.
stats.time_short_of_workers  # => 84.1
```

It's a running total, so compare it with a reading from a few minutes before. If
jobs are waiting and it's growing, more workers would start them sooner. If it
isn't growing, they're being held back. [More, with Prometheus
alerts](https://github.com/tuberq/tuber/blob/main/docs/statistics.md#short-of-workers).

Tuber's [statistics reference](https://github.com/tuberq/tuber/blob/main/docs/statistics.md#times)
has the details. All these replace `processing_time_*` and `queue_time_*`, which
go at Tuber 1.0.

### Capacity (Tuber only)

Tuber refuses puts once one of two budgets is spent: memory (`--max-jobs-size`,
`Tuber::OutOfMemoryError`) and, on a persistent server, disk
(`--max-storage-bytes`, `Tuber::OutOfStorageError`). `capacity` reports how full
each one is, from a single `stats` round trip:

```ruby
capacity = @tuber.capacity
capacity.memory_used       # => 1_572_864 bytes: jobs plus recurring schedules
capacity.memory_limit      # => 1_073_741_824
capacity.storage_used      # => 20_971_520 bytes: WAL plus bodies
capacity.storage_limit     # => 10_726_932_480: --max-storage-bytes less a WAL segment
capacity.memory_fraction   # => 0.0015
capacity.storage_fraction  # => 0.0020
capacity.fraction          # => 0.0020, the fuller of the two
```

That's enough to save the remaining room for work that matters:

```ruby
fraction = @tuber.capacity.fraction
if fraction && fraction >= 0.8
  # skip the background put; user-facing puts still go through
end
```

A budget reads as **unlimited** when no limit is set (`--max-jobs-size 0`, or a
server without `-b`, which doesn't enforce `--max-storage-bytes`). Then its
`*_limit` and `*_fraction` are nil, `*_used` is still reported, and
`memory_unlimited?` / `storage_unlimited?` is true. A budget reads as
**unknown** when the server doesn't report it (beanstalkd, or a Tuber older
than the field). Then every field for it is nil and `memory_known?` /
`storage_known?` is false. `fraction` is nil when neither budget is known and
limited, so a `fraction &&` guard fails open on both.

`storage_limit` is `--max-storage-bytes` less one WAL segment, which tuber keeps
back for the deletes and other changes that free room. A put is refused once its
body and 64 bytes of headers won't fit in `storage_limit - storage_used`, so at a
fraction of 1.0 every put is. The fraction can pass 1.0, as those changes can use
the segment kept back. On a persistent server, job bodies are stored on disk, so
the memory budget mostly tracks how many jobs there are, not how big they are.

Each call asks the server. Cache the result yourself if you check it on every
put.

From Tuber 0.28.0 a monitor can read the same figures without Ruby:
`GET /status` on the metrics port has `memory_percent`, `storage_percent` and
`percent_full`, which is `fraction` as a percent. It has `refused_15m` as well:
how many puts were refused for being full in the last 15 minutes, which is the
one to alert on, as clients that didn't try again have lost those jobs. `stats`
counts them since the server started:

```ruby
@tuber.stats.puts_refused_memory   # => 0, refused with OUT_OF_MEMORY (Tuber 0.28.0+)
@tuber.stats.puts_refused_storage  # => 12, refused with OUT_OF_STORAGE
```

[Tuber's README](https://github.com/tuberq/tuber#readiness--health-checks) has
the rest of `/status`.

## Configuration

```ruby
Tuber.configure do |config|
  config.default_put_delay   = 0
  config.default_put_pri     = 65536
  config.default_put_ttr     = 120
  config.job_parser          = lambda { |body| body }
  config.job_serializer      = lambda { |body| body }
  config.tuber_url           = 'localhost:11300'

  # Connect attempts; see "Surviving a server restart" above.
  config.connect_retries        = 0
  config.connect_retry_interval = 1

  # See "Workers wait for the server" above.
  config.wait_for_server        = true
  config.on_outage              = nil   # called with a Tuber::Outage
  config.outage_after           = 30    # seconds

  # TCP keepalive: notice a server whose host vanished in about
  # idle + interval * count seconds. See "Surviving a server restart".
  config.keepalive           = true
  config.keepalive_idle      = 30
  config.keepalive_interval  = 10
  config.keepalive_count     = 3
  config.logger              = nil   # where the gem's warnings go; nil for standard error
end
```

The `job_serializer` is applied to every `put` body — useful for automatic JSON encoding:

```ruby
Tuber.configure do |config|
  config.job_serializer = lambda { |body| JSON.dump(body) }
end
```

## Error Handling

| Error                         | Description |
| ----------------------------- | ----------- |
| Tuber::NotConnected       | Cannot connect to the server. |
| Tuber::InvalidTubeName    | Tube name is not valid. |
| Tuber::NotFoundError      | Job or tube not found. |
| Tuber::TimedOutError      | Reserve timed out. |
| Tuber::JobNotReserved     | Action requires a reserved job. |
| Tuber::BuriedError        | Beanstalkd couldn't queue a job being released, for want of memory above all, and buried it: it runs again only once it's kicked. Tuber never does this. |
| Tuber::OutOfStorageError  | A persistent Tuber's disk budget (`--max-storage-bytes`) is spent. |
| Tuber::JobTooBigError     | A body is over the server's `max-job-size`. |
| Tuber::ScheduleSyncError  | Tuber refused a schedule sync; see Recurring Schedules. |

An error raised by `put_batch` is tagged `Tuber::PutBatchFailure`, with
`inserted`, the results of the jobs that got in, and `in_doubt`, how many after
those may have (see Inserting many jobs). `inserted` is nil on an
`UnexpectedResponse` from any other call.

See the [Tuber protocol](https://github.com/tuberq/tuber/blob/main/docs/protocol.md) (a superset of the [beanstalk protocol](https://github.com/beanstalkd/beanstalkd/blob/master/doc/protocol.txt)) for additional error types.

## Resources

 * [Tuber](https://github.com/tuberq/tuber)
 * [Tuber protocol](https://github.com/tuberq/tuber/blob/main/docs/protocol.md)
 * [Tuber on RubyGems](https://rubygems.org/gems/tuber)
 * [Beanstalkd](https://github.com/beanstalkd/beanstalkd) and the [beanstalk protocol](https://github.com/beanstalkd/beanstalkd/blob/master/doc/protocol.txt)
 * [Backburner](https://github.com/nesquena/backburner) — Ruby job queue for Rails/Sinatra

## Contributors

Tuber is maintained by [Dan Milne](https://github.com/dkam), and builds on the work of
everyone who wrote beaneater, from which it is forked:

 - [Nico Taing](https://github.com/Nico-Taing) - Creator and co-maintainer of beaneater
 - [Nathan Esquenazi](https://github.com/nesquena) - Contributor and co-maintainer
 - [Keith Rarick](https://github.com/kr) - Much code inspired and adapted from beanstalk-client
 - [Vidar Hokstad](https://github.com/vidarh) - Replaced telnet with correct TCP socket handling
 - [Andreas Loupasakis](https://github.com/alup) - Improve test coverage, improve job configuration
