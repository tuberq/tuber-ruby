# CHANGELOG for the tuber gem

The tuber gem is a fork of [beaneater](https://github.com/beanstalkd/beaneater), taken at
beaneater 1.1.4. Entries from 1.1.4 down are beaneater's history, kept for reference.
(0.0.1 was an empty placeholder published to claim the gem name.)

## 0.24.0 (December 23 2026)

A worker with threads, batches and retries. For Tuber 0.34.1: the ids of a group's
buried jobs. Fixes for what the tuber-client-conformance suite found, which the gem now
passes: replies it couldn't read taken for success, and tube names that could break the
command line. And the repository's new name.

Some things raise that didn't: a reply the command can't have, a tube name or job id
that would break the command line, and a release that beanstalkd answers `BURIED`.

* `Tuber::Worker` runs jobs on several threads, in lanes with their own tubes, weights and block. A lane can take jobs in batches, and try those that fail again with growing waits. Jobs can outlast their TTR, an outage of the server is waited out, and on `TERM` running jobs get 8 seconds before they're released for another worker. If a thread dies the worker stops and raises, rather than carry on with fewer. `on_connect` is given each thread's client before it takes a job, to set `con:` and `rate:` keys' limits, say. `process!` is unchanged. [More](README.md#running-a-worker).
* `Tuber.current_job` is the job the current thread is running, in a `Tuber::Worker` or `process!`, and `Tuber.with_current_job(job) { ... }` sets it for a loop of your own. A put that's answered with its id is a duplicate of the job that made it.
* A reply the command can't have raises the new `Tuber::MalformedReply`, where it was taken for success. A put answered with a word no reply to a put starts with, such as `STORED 1`, or with `INSERTED` and something that isn't a number for its id, was reported as a job put that no queue had. Each command's replies are checked now, and the numbers in them. It's an `IOError`, not a refusal: what the command did is unknown, as when the connection drops before the reply, so `put_batch` counts the job in doubt. The socket is dropped, as where the next reply starts can't be known, and the next command reconnects. A command the gem doesn't know, sent with `connection.transmit`, still takes any reply. A `put_batch` reply whose count couldn't be read raised `Tuber::UnexpectedResponse`, and now raises this. [More](README.md#inserting-jobs).
* A tube's name is checked before it's sent. `use`, `watch`, `ignore` and a tube's own commands raise `Tuber::InvalidTubeName` for a name that isn't up to 200 bytes of letters, digits and `- + / ; . $ _ ( )`, not starting with `-`, the rule beanstalkd and Tuber have. One with a CRLF was sent as it was: `tubes.use("jobs\r\nflush-tube default")` emptied the default tube. One tuber refused for its characters raised `InvalidTubeName` from `use` and `watch` already, but `Tuber::BadFormatError` from `stats`, `pause` and the others. `stats_group` checks its group as `grp:` keys are checked, raising `ArgumentError`. And `connection.transmit` refuses a line break in a command without a body, such as in a job id given to `jobs.find`, with `ArgumentError`, sending nothing. [More](README.md#tubes).
* `Tuber::NotConnected` for a `host:port` address that answers in HTTP, as tuber's `--http-port` does, keeps its cause: a `Tuber::UnexpectedResponse` whose `status` is `"HTTP/1.1"`. The message said what to do, but without the cause a caller couldn't tell it from a connection that dropped.
* An `http://` address can have an `@` in its path, as in `http://q.example.com/a@b/tuber`, which a proxy may route on. It was refused as a user or password. Those are still refused.
* `tubes.stats_group(name).buried_jobs` is an Array of the ids of the group's buried jobs, oldest bury first, for Tuber 0.34.1. It came back as the String `"[42, 57]"`, and `"[]"` for none, which is true in an `if`. Any list of numbers in a reply is now read this way, as maps of numbers are. Anything else in brackets stays text. [More](README.md#job-dependencies-tuber-only).
* The README has two more of Tuber 0.34.1's `stats`: `total_jobs_created`, every job the server has ever created, which a restart with `-b` keeps where `total_jobs` starts again; and `current_groups_stuck`, the groups a buried job holds up. The gem passes them through as it does any field.
* The repository is now [tuberq/tuber-ruby](https://github.com/tuberq/tuber-ruby), named for its language as clients in others join it. The gem is still `tuber`, and links to tuberq/tuber-gem go to the new name.
* Connecting over `http://` or `https://` sends `User-Agent: tuber-ruby/<version>`, where it sent `tuber-gem/<version>`, to match tuber-rs's `tuber-rs/<version>`.
* `Job#release` raises the new `Tuber::BuriedError` when beanstalkd answers it `BURIED`: it couldn't queue the job, for want of memory above all, and buried it, so the job runs again only once it's kicked. It returned `{status: "BURIED"}`, which looks like a success to a caller that doesn't check, as `process!` didn't for a retry. `process!` leaves such a job buried and goes on to the next, as it did. Tuber never answers a release so. It's a `Tuber::UnexpectedResponse`, as the other refusals are. [More](README.md#error-handling).

## 0.23.0 (December 17 2026)

For Tuber 0.34.0: cancelling a stuck job, and `process!` giving a kicked job its
retries again. And a fix for threads that share a client, which waited for each
other's reconnects when the server went away.

* `@tuber.jobs.cancel(42)` deletes a job whatever its state, even one another worker has reserved, for Tuber 0.34.0. It's for a job that's stuck, as when its worker hangs but keeps touching it, or went away and left it in a session. It returns false if there's no such job. It doesn't stop the work: the worker finds out when it next touches, deletes, releases or buries the job, which raise `Tuber::NotFoundError`. The job's `idp:` key starts no cooldown. It isn't sent again if the connection drops before the answer. Beanstalkd and older Tubers raise `Tuber::UnknownCommandError`. [More](README.md#cancelling-a-stuck-job-tuber-0340).
* `jobs.process!` counts a job's `max_retries` from its last kick, on Tuber 0.34.0, so a job buried for running out of retries, then kicked once its bug is fixed, has all of them again. It went by all the job's releases, which a kick doesn't reset, so the job was buried again the first time it failed. Beanstalkd and older Tubers don't keep that count, so there it's as before. `job.stats.releases_since_kick`, and `reserve_stats`' and `list_buried`'s, have the count. [More](README.md#listing-buried-jobs-and-retrying-some-after-tuber-0300).
* `keep_alive`'s warning that it lost a job says that the job may have been cancelled.
* The README says what Tuber 0.34.0 does with a put whose `idp:` key a buried job has, when tuber can't read that job's body: it takes the put's, and the state is `"KICKED"`. 0.32.0 and 0.33.0 leave it buried, and the state is `"BURIED"`.
* Fix threads that share a client waiting for each other's reconnects when the server goes away. Those whose commands failed on the connection just lost each made the full set of connect tries, one thread after another: 2 seconds each with the default settings, so the last of 8 raised `Tuber::NotConnected` after up to 16, and 15 seconds each with `connect_retries = 15`. Now the first spends the tries and the others make one connect apiece, as later commands do.

## 0.22.0 (December 17 2026)

For Tuber 0.33.0: an `idp:` key can be held only until a worker reserves the job, so
that a change made while it runs queues another. **Update Tuber first** if you use it.

* `put "7", idp: ["product-7", :until_reserved]` holds the key only until a worker reserves the job, for Tuber 0.33.0. A put while that job runs queues another, and more puts are duplicates of that one, so a change made after the running job read its data isn't missed. `put_batch` and schedules take it too. An older Tuber raises `Tuber::BadFormatError` and queues nothing. `stats`, `reserve_stats` and `stats_idp` have `idempotency_until`, `"deleted"` or `"reserved"`. [More](README.md#unique-jobs--idempotency-tuber-only).
* `job.stats.groups` is an Array of the groups a job is in, for Tuber 0.33.0, where a put that's an `idp:` duplicate adds its `grp:` to the job already there. `group` is still the first. [More](README.md#job-dependencies-tuber-only).
* `tube.kick_buried(100, before: started)` kicks only the jobs buried before a time, for Tuber 0.32.0, so that kicking a lot of them a few at a time doesn't come round to those that failed again. An older Tuber raises `Tuber::BadFormatError` and kicks none.
* The README says what Tuber 0.32.0 does with a put, or a schedule's fire, whose `idp:` key a buried job has: it kicks the job, and the put's `state:` is `"KICKED"`. Look for code that checks it for `"BURIED"`.

## 0.21.0 (December 16 2026)

For Tuber 0.32.0: a put names its tube, so threads can share a client, with no lock
around it or client for each. And a worker rides out any outage of the server.

**A worker now waits for a server that's away, for as long as it takes**, where it
raised `Tuber::NotConnected` after about two seconds. If yours relies on that error to
exit, set `config.wait_for_server = false`.

* `reserve`, and the `delete`, `release` or `bury` of a job the server has kept for the client, no longer run out of reconnect tries. They try after 1, 2, 4 and 8 seconds and then every 10, so a worker picks up by itself after any outage, and a job it finished meanwhile is deleted and not run again. A `reserve` or `reserve_batch` with a timeout on a connection that's already lost waits that long before it raises, where it raised at once. Everything else, such as a `put` or a new client's first connect, still fails fast. `close` from another thread ends the wait. [More](README.md#workers-wait-for-the-server).
* A worker's connection logs when it can't reach the server and when it can again, to `config.logger`, or to standard error without one.
* `config.on_outage` is called with a `Tuber::Outage` once an outage has lasted `config.outage_after` seconds (30), and again when it's over, for an error tracker.
* Fix jobs going to the wrong tube when threads share a client. A put sends `use <tube>` and then the job, and another thread's `use` could come between the two, as the lock around them was each `Tuber::Tube`'s own. The job went to the other thread's tube without an error, and so could a whole `put_batch`. `peek` and `kick` could act on the wrong tube too. Two threads changing tubes at once, or a reconnect just then, could also leave the gem wrong about which tube was in use, and every put to that tube then went to another until the next change. It was rare: a few puts in 20,000, in a test made to provoke it. The lock is now the connection's. Threads that reserve still each need a client of their own. [More](README.md#sharing-a-client-between-threads).
* `connection.transmit("use <tube>")` is noticed, so a put to the tube used before it no longer goes to that one.
* From Tuber 0.32.0 a put names its tube, with `tube:`, and so does each job of a `put_batch`. It can't go to another, whatever else is sent on the connection, and changing tubes costs no `use`. The first put on each connection asks for the server's `stats`, for its version. On 0.32.0 that takes the place of the first `use`. An older Tuber and beanstalkd still need the `use`, so there it's one round trip more for each connection. Two things differ on 0.32.0:
  * `tubes.used` is no longer the tube of the last put. Call `tubes.use` before sending a `peek-ready` or `kick` with `connection.transmit`. `tube.peek` and `tube.kick` do it themselves.
  * `tube.stats` raises `Tuber::NotFoundError` for a tube that's empty and has no worker, even for the client that last put to it. The `use` kept that one tube.
* Threads that share a client get it in turn. One that put jobs in a loop kept the others waiting until it was done, unless it stopped for something else between them, such as a database query.

## 0.20.0 (December 15 2026)

For Tuber 0.31.0: the names it gives two sets of stats, and
`jobs.keep_alive`, which keeps jobs reserved while they're worked on, so that a
ttr needn't cover the longest job. **Stats are renamed**: look for `running` on a
`con:` key's stats and `total_idp_dedups_*` on a tube's before updating, as both
are now nil.

* **`tuber.cons.stats(key).running` is now `reserved`**, the name Tuber 0.31.0 gives it, and `tube.stats` has `total_deduped_ready`, `_reserved`, `_delayed`, `_buried` and `_deleted` in place of `total_idp_dedups_ready` and the rest. The gem uses the new names with older Tubers too. The old ones are now nil, not an error, so look for them before updating. An earlier gem passes on whichever names the server sends.
* `jobs.keep_alive(every: 30, max: 4 * 3600) { work }` touches every job the client holds, every 30 seconds while the block runs, so a job's ttr needn't be as long as its work can take. The jobs of a worker that's killed then go back to their queues in minutes, where with a ttr of hours they stay reserved that long after Tuber 0.30.0 (see 0.19.0), with their `con:` and `idp:` keys. After `max` seconds the touches stop and the ttr runs out, so a job that hangs isn't kept for ever. It covers a whole `reserve_batch`, and warns when a job was lost all the same. Put the jobs with a shorter ttr to gain from it: a touch gives each its own again. [More](README.md#jobs-that-outlast-their-ttr).
* `config.logger`, such as `Rails.logger`, is where those warnings go. Without one they go to standard error.

## 0.19.0 (December 15 2026)

For Tuber 0.30.0 and the one after: connecting over HTTP, so that a proxy such
as Caddy can stand in front of tuber and add TLS, keeping reserved jobs when the
proxy, the network or tuber itself drops the connection, and giving a reason for
a bury, to list and retry the jobs buried for it. **Update to this before
updating Tuber past 0.30.0** if you read the times in `schedules.stats`.

* A worker keeps its reserved jobs when its connection drops or tuber restarts, with the Tuber after 0.30.0. They went back to the queue at once, so another worker could start a job the first was still doing, and the first one's `delete` raised. A connection now starts a session (tuber's `session <id>`) before its first reserve and resumes it when it reconnects, and a `delete`, `release`, `bury` or `touch` that found the connection dead is sent again if tuber still has the job reserved for it. Over a restart of tuber it needs `-b`. **A worker that's killed outright now leaves its jobs waiting for their ttr**, as tuber can't tell that from a dropped connection. One that exits, or is sent `SIGTERM`, gives them back at once, as before. `Tuber.configuration.sessions = false`, or `Tuber.new(address, session: false)`, goes back to the old way, and `session: "worker-1"` names the session. Beanstalkd and older Tubers answer `UNKNOWN_COMMAND`, once for each connection that reserves, and work as before. [More](README.md#keeping-jobs-when-the-connection-drops).
* `Tuber.new('https://queue.example.com')`, or such a `TUBER_URL`, connects through a proxy that adds TLS, and `http://` to one that doesn't or to Tuber 0.30.0's `--http-port` itself. The port is 80 or 443 unless given, and a path replaces `/tuber`. Certificates are checked, against the system's authorities or those in `SSL_CERT_FILE`. A restart of the proxy or of tuber behind it is ridden out as one of tuber's is. There's no way to send a credential yet. An address of this kind that can't be connected to raises `Tuber::NotConnected` as any other does, and when the server answered with something else its `cause` is a `Tuber::NotUpgraded`, with the HTTP `status`. [More](README.md#http-and-tls).
* `schedules.stats` reads its times whether the server quotes them or not. Tuber quotes them after 0.30.0, and the gem up to 0.18.0 then returns `next_fire` and the others as Strings, not Times: **update the gem before Tuber** if you use them.
* Fix puts being lost without an error when the address is an HTTP port, such as tuber's `--metrics-port` or Tuber 0.30.0's `--http-port`. The gem took any first word it didn't know as success, so the `HTTP/1.1 400 Bad Request` such a port answers a command with made `put` and `put_batch` return as if the jobs had got in. Every command now raises `Tuber::NotConnected`, saying it's an HTTP port. A reply cut off partway by a lost connection was taken the same way, and is now an `EOFError`, as a connection lost before its reply is.
* `job.bury(reason: error)` (Tuber after 0.30.0) says why a job was buried: an exception gives the name of its class, and a String or Symbol a name of your own. `job.stats.bury_reason` has it until the job is kicked. It's one word, such as `Net::ReadTimeout`, and a message raises `ArgumentError`, with nothing sent. Beanstalkd and older Tubers refuse a reason, so the job is then buried without one, in a second round trip.
* `jobs.process!` gives the class of the error as the reason for each job it buries: the handler's error, or the last one when a job has run out of retries. Against beanstalkd or an older Tuber each of those buries costs a round trip more.
* `tube.list_buried` lists a tube's buried jobs, with when each was buried, its reason and its stats (Tuber after 0.30.0). `limit:`, `after:` and `reason:` narrow it, and a list is at most 1000 jobs: the last one's `buried_at` as `after:` gives the next. `tube.kick_buried(count, reason: KeyError)` retries only the jobs buried for that reason, and returns how many. `jobs.list_reserved` lists the jobs the connection has reserved. [More](README.md#listing-buried-jobs-and-retrying-some-after-tuber-0300).
* `job.stats.buried_at` is a Time.

## 0.18.0 (December 11 2026)

For Tuber 0.25.0 to 0.28.0: stats-tube's histograms come as Hashes, and
`capacity` agrees with Tuber 0.28.0's `/status`, which changes the storage
figures it gives.

* **`capacity`'s storage figures change**, to agree with Tuber 0.28.0's `/status`, whose `percent_full` is now `capacity.fraction * 100`. `storage_used` was the WAL and bodies plus the WAL segment tuber keeps back and 64 bytes, against all of `--max-storage-bytes`. It's now the WAL and bodies, and `storage_limit` is `--max-storage-bytes` less that segment, as tuber has them. Both reach 1.0 where puts are refused, but the old fraction read higher before that: 0.25 for an empty server with a 40 MiB limit and 10 MiB segments, where it's now 0. So a check such as `fraction >= 0.8` trips later, and the same as an alert on `percent_full` over 80. Older Tubers refuse puts by the same sum, so it holds for them too.
* Fix `capacity` reading a `--max-storage-bytes` of 0 as unlimited on a persistent server. `-b` requires a limit, and 0 refuses every put, so a `fraction &&` guard let through puts that were all refused. It now reads as a `storage_fraction` of 1.0, as does a limit under one WAL segment.
* `stats-tube`'s maps of numbers, from Tuber 0.25.0, are Hashes: `tube.stats.time_ready_within[30]` is how many jobs started within 30 seconds, where it was the 31st character of the text. Their keys and values are Integers or Floats, as the server writes them. Anything else in braces stays text.
* The README has how long jobs wait and run (Tuber 0.25.0+), `time_short_of_workers` to tell whether more workers would help (Tuber 0.26.0+), and `/status`'s fields and the puts refused for being full, `stats.puts_refused_memory` and `puts_refused_storage` (Tuber 0.28.0+).

## 0.17.0 (December 10 2026)

For Tuber 0.24.0: `rate:` keys, which limit how often jobs start, and Unix
sockets. **`tuber.cons` no longer sets intervals**, so an app that sets one has to
move it to `rate:`, and needs Tuber 0.24.0 first.

* **Breaking:** `tuber.cons` sets only limits. `cons.set` and `cons.default` raise `ArgumentError` for an `interval:` or `if_interval:`, `Tuber::Cons::MAX_INTERVAL` is gone (it's `Tuber::Rates::MAX_INTERVAL`), and `Tuber::Cons::SetResult` has no `interval`. Tuber 0.24.0 deprecates a `con:` key's interval and doesn't keep it over a restart. Older Tubers have no `rate:`, so an app that sets intervals on one stays on gem 0.16.1. An interval that an older gem set stays in force until Tuber restarts or it's cleared: the README's "Moving from `con:` intervals" has the steps.
* `rate: "key"` on a `put`, a `put_batch` job or a schedule puts the job under a `rate:` key, and `tuber.rates.set("key", interval: 500)` has at most one of the key's jobs start every 500 ms, across every tube and worker. A job can have a `con:` key as well, and it needn't be the same one: one job at a time for each order, say, and all of them within one rate limit. Until now a put ignored `rate:` without a word. An older Tuber refuses it with `Tuber::BadFormatError`.
* `tuber.rates` also has `default`, which puts an interval back on every reconnect as `cons.default` does a limit, for a Tuber without a WAL; `stats(key)`; and `list`. `set` takes `nil` to clear the interval, an `ActiveSupport::Duration`, and `if_interval:` to change it only if it's still the one given. An interval of 0 raises `ArgumentError`, as it could be meant as a pause.
* `Tuber.new('unix:/run/tuber.sock')`, or such a `TUBER_URL`, connects to a server on a Unix socket: Tuber 0.24.0's `-l unix:<path>`, or beanstalkd's. A relative path is relative to the directory the process is in when it first connects, and reconnects use the same one. A missing file counts as a server that's restarting, as Tuber removes it when it's shut down.

## 0.16.1 (December 10 2026)

Fixes `cons.default` not putting a key's interval back after a restart of a
Tuber that kept its limit, as the one after 0.23.0 does with a WAL.

* Fix `tuber.cons.default(key, limit:, interval:)` leaving the key with no interval after such a restart, so its jobs ran unpaced. It sent both in one `con-set`, whose `if-` checks are all or nothing: the limit the server had kept failed the check, and the interval wasn't set either. Up to Tuber 0.23.0 a restart clears both, so both went back. Each is now a `con-set` of its own, and sets its own setting if the key has none. So a process whose default gives only a limit no longer stops another's interval, and a default that sets just one of the two, the key having the other, reports `applied?` false.

## 0.16.0 (December 10 2026)

Fixes two ways a client could get an outage wrong when something in front of
the server, such as a Docker port forward, takes connections and drops them:
giving up after one try, or reconnecting without end. Adds
`tubes.list_groups` and `tube.stats_idp`, for Tuber 0.23.0.

* Fix a reconnect giving up after one try when the new connection dropped while its tube state was replayed. Its tries covered only the connect, so `reconnect!(tries: 30)`, and the reconnect a command makes by itself, raised `Tuber::NotConnected` with the rest unspent. Such a drop now spends a try, as a refused connect does, and the next one replays it all. A command on a connection already given up on still makes one try, so it fails fast.
* Fix a command reconnecting without end while its connections dropped. A client with no tube state to replay found out only when it sent the command again, and then reconnected and sent it again at once: thousands of connects a second at full CPU, until the server came back or the local ports ran out, without raising. A connection that drops within 5 seconds of the command being sent again now spends one of the reconnect's tries and waits `connect_retry_interval`, and `Tuber::NotConnected` is raised once they're spent. One that held for longer gives the next a full set of tries, so a worker's `reserve` still outlasts any number of proxies cutting idle connections.
* `tubes.list_groups` lists the unfinished job groups, for Tuber 0.23.0's `list-groups`: those with jobs not yet deleted, or `aft:` jobs waiting. `tubes.stats_group` shows why an `aft:` job is stuck, but only once you know which group to ask about.
* `tube.stats_idp(key)` shows what an `idp:` key names in the tube without putting a job, for Tuber 0.23.0's `stats-idp`: the job's `id` and `state`, or, in cooldown, `"deleted"` and `cooldown_left`. It's nil when a put with the key would queue a new job.

## 0.15.1 (December 10 2026)

Fixes a held job's `release` and `bury` undoing the pri a duplicate put
raised it to.

* Fix a default `release` or `bury` of a held job undoing a raise of its pri. Since 0.14 they took the pri from the stats the job was reserved with, on the grounds that only the holder can change it, but a put with the job's `idp:` key is a duplicate, and Tuber raises the job's pri to the put's if that's more urgent, reserved or not. The release or bury then put back the pri it was reserved with, and so did `process!` releasing a job for a `retry_on` error. A held job with an idempotency key now asks `stats-job` for its pri, and `process!` leaves the pri to `release`. Its delay is still the holder's alone, so `release` asks only for the defaults it's missing: `release(pri: 7)` on such a job asks nothing.

## 0.15.0 (December 9 2026)

Sets a `con:` key's limit and interval in the server, for Tuber 0.22.0's
`con-set`, with `tuber.cons`. `tuber.cons.default` puts an app's settings
back each time its connection reconnects, as after a tuber restart, which
clears them.

* `tuber.cons` sets a `con:` key's limit and interval in the server, for Tuber 0.22.0's `con-set` (tuberq/tuber#12). `tuber.cons.set("shopify", limit: 4, interval: 500)` allows 4 of the key's jobs at once and starts one at most every 500 ms, across every tube and worker. The limit overrides the jobs' `con: [key, n]`, up or down, `limit: 0` pauses the key, and `nil` clears a setting. An interval is in milliseconds, as tuber reports it everywhere, and an `ActiveSupport::Duration` is converted, so `interval: 2.seconds` is 2000. A plain number is always milliseconds, though ActiveSupport gives every Numeric `in_milliseconds`. `if_limit:` and `if_interval:` make it a compare-and-set against the values in force, `nil` meaning "no setting": it returns a `Tuber::Cons::SetResult` with the limit and interval in force, and `applied?` false when a check failed and nothing changed. `tuber.cons.stats(key)` returns the key's limit, whether it's set, its interval and time left, and its running and ready jobs, or nil for a key with neither settings nor jobs; `tuber.cons.list` lists the keys with settings. A key, limit or interval tuber would refuse raises `ArgumentError` before anything is sent. beanstalkd and older Tubers raise `Tuber::UnknownCommandError`.
* `tuber.cons.default(key, limit:, interval:)` registers an app's settings for a key with the connection, which sends them now and on every new socket, as a `con-set` with `if-limit=-` and `if-interval=-`, which changes nothing if the key has any of the settings given. Tuber 0.22.0 keeps settings in memory only, so a tuber restart, crash or replica promotion clears them, and the app's keys ran with no interval and their jobs' `:N` until the app next set them. A restart drops every connection, so the reconnect now puts them back, after the tube state and before the command that found the connection gone. A value changed by hand stays, and a changed default takes effect only once the key has none, so change settings with `set`. A connection that registers none sends nothing more. A default the server refuses raises and is forgotten, and one it replaced is kept. Refused on a reconnect, as after a rollback to a tuber without `con-set`, it is skipped with a warning on stderr, and the reconnect and the other defaults go on.
* From Tuber 0.22.0 a job's `concurrency_limit`, in `reserve_stats` and `stats`, is its key's limit in force rather than the `n` it was put with, and both carry `concurrency_interval`. The gem passes them through as before.

## 0.14.0 (December 9 2026)

Reserved jobs come with their stats from Tuber 0.20.0, so `process!` and a
worker's `release` and `bury` send no `stats-job`, and
`Tuber::PutBatchFailure.tag` is public. Also fixes three ways `process!` could
block, reserve after `stop!` or die, when a handler settled its own job or a
job it held was gone.

* Reserved jobs come with their stats from Tuber 0.20.0, so a worker sends no `stats-job` to learn a job's tube or ttr or how often it was released, or to release or bury it with the pri and delay it has. Before a socket's first reserve the connection sends `reserve-meta on` (tuberq/tuber#11). From then on, the server puts the job's `stats-job` fields on each `RESERVED` line, `reserve_batch`'s included, and the new `Job#reserve_stats` holds them. `tube` and `ttr` read them, and while the job is held so do the defaults of `release` and `bury`. `process!` takes a job's tube, release count and pri from them, so a job costs the reserve and the delete, release or bury, where it cost one or two `stats-job` more. `Job#stats`, `pri` and `delay` still ask the server, and so does anything that needs a field the server left out. beanstalkd answers `reserve-meta on` with `BAD_FORMAT`, and an older Tuber with `UNKNOWN_COMMAND`. Either way `reserve_stats` is nil, and the job asks `stats-job` as before. A connection that never reserves never sends the command. One that sends `reserve-meta off` itself keeps it off on every socket after, across reconnects, until it sends `reserve-meta on`. The fields are read by key: the server adds them in no fixed order, and the gem keeps any it doesn't know.
* Fix `process!` blocking when a handler released its own job and then raised a `retry_on` error. The loop released the job again for the retry, which raised `JobNotReserved`, so it reserved again without checking whether the handler had called `stop!`, and blocked until a job came, perhaps the one the handler had delayed. It now leaves the job as the handler left it, as it does for a job the handler settled without raising.
* Fix `process!` raising out of the loop when a handler settled its own job and then raised an error not in `retry_on`. The loop buried the job, which raised `JobNotReserved` from inside its rescue. It now leaves the job as the handler left it.
* Fix `process!` reserving again after `stop!` when the loop's own delete or release failed with `NotFoundError` or `JobNotReserved`, as when the job's ttr had run out. The `retry` skipped the check of `stop?`, so the loop blocked in another reserve or took another job. It now stops.
* `Tuber::PutBatchFailure.tag(error, inserted, in_doubt)` is public. A wrapper that sends jobs over more than one `put_batch` call uses it to count what got in from its own first job before raising the last call's error, and a test uses it to make the error a failed `put_batch` would raise. Apps did both while it was marked private. It keeps the error's class, changes the error instead of copying it, and replaces the counts of an error that is already tagged.

## 0.13.0 (December 9 2026)

`put_batch` says which jobs got in when it fails, so a caller can send
again only the ones that never went. And fixes from a review of the
connection: a job the parser couldn't read no longer throws every later
reply out of step, and `close` holds while another thread is reconnecting.

* Add `Tuber::PutBatchFailure`. Every error `put_batch` raises that the server or the connection caused is tagged with it, and keeps its class: `inserted` holds the results of the jobs that got in, as it did for a refusal, and the new `in_doubt` says how many after those may have. A dropped connection raised a bare socket error, or `Tuber::NotConnected` when the reconnect after it failed, with nothing to say that the chunks before the one in flight had got in. A 3000-job call that dropped in its last chunk left the caller to send all 3000 again and duplicate 2000, or none and lose up to 1000. Now only the chunk whose reply was lost is in doubt (the one `put`, where the server has no `put-batch`), and `jobs.drop(e.inserted.size + e.in_doubt)` were never sent. A refusal has nothing in doubt, and neither does a reconnect that failed before anything was sent. `rescue Tuber::PutBatchFailure` catches them all, and `rescue EOFError` and the like still work.
* `UnexpectedResponse#inserted=`, which was private, is gone.
* `reconnect!` says that it waits for a command another thread has in progress on the connection, as it has since 0.12.0: called from another thread, it won't free a worker blocked in a plain `reserve`. Keepalive does that for a server that vanished.
* Fix a job the `job_parser` couldn't parse throwing every later reply out of step. The parser ran before the end of the reply was read, so the CRLF after the body, and for `reserve_batch` every job after the bad one, stayed on the socket. Each later command then read the previous one's leftovers as its reply: a `delete` came back as `{status: nil}`, and its own `DELETED` was read by the command after it. The whole reply is now read before any of it is parsed, so the error is raised and the connection keeps working.
* Fix `close` not holding while another thread was reconnecting. A command that found its socket dead during a shutdown kept retrying its connect, and once the server was back it reconnected, replayed the tube state and sent itself again, on a connection the app had closed. It now raises `Tuber::NotConnected` and the connection stays closed.
* Fix a thread's command failing with `NoMethodError` or a raw `IOError` when another thread on the same connection gave up on a draining server. The socket was dropped from under the command while it waited for its reply. Giving up now waits for that command to finish.
* Fix `put` refusing a body that isn't valid in its own encoding, such as a binary file read as UTF-8 (`ArgumentError: invalid byte sequence in UTF-8`), or one in an encoding ASCII can't mix with, such as UTF-16 (`Encoding::CompatibilityError`). Nothing was sent, while `put_batch` took the same body. Bodies now go as their bytes, as `put_batch`'s always have, and so does any command given to `transmit`.
* Fix a reply status the gem has no error class for raising `NameError` instead of `Tuber::UnexpectedResponse`. A status a newer server added, in reply to `reserve_batch`, `delete_batch`, `schedules.list` or `schedules.stats`, escaped `rescue Tuber::UnexpectedResponse`. It is now a plain `UnexpectedResponse` with that status.
* A reconnect that fails for a reason other than the server being unreachable, such as `Errno::EADDRNOTAVAIL` with the local ports used up, raises `Tuber::NotConnected` naming it, as `Tuber.new` does, instead of the raw error. Since 0.12.0 that reconnect can run before any command on a connection that was lost.

## 0.12.1 (December 9 2026)

* Fix `put_batch` leaving a client dead after it gave up. When the server kept answering `DRAINING`, or answered a `put-batch` with a job count the gem couldn't read past, `put_batch` closed the connection as `close` does, so every later command raised `Tuber::NotConnected` until `reconnect!`. It now drops the socket, as `put` has since 0.12.0, and the next command reconnects.
* `connect_retry_interval` now spaces the connect attempts of a connection that reconnects by itself, as it already did for a cold start and `reconnect!`. Those attempts always waited a second, so with `connect_retries = 15` and `connect_retry_interval = 2` a client already connected rode out about 15 seconds of an outage and a fresh one about 30. Nothing changes at the default of 1. A `retry_interval:` passed to `transmit` still wins, and the wait between `DRAINING` retries is still a second.

## 0.12.0 (December 9 2026)

Values from the server now come back exactly as it sends them. A `process!`
loop no longer buries every job in a tube with a hyphen in its name. A client
whose server was down for longer than its reconnect lasted picks up again when
the server is back, instead of failing every command until the process
restarts.

* Fix `process!` burying every job in a tube whose name has a `-`. `Job#tube` comes from `stats-job`, which came back with the `-` turned into `_`, so no handler matched and the job was buried.
* Fix the values of `stats`, `stats-job`, `stats-tube` and `stats-group`. Every `OK` body went through a workaround inherited from beaneater for Psych 4's `YAML.load`, which turns every `:`, `-` and `~` in every value into `_`, quoted values included, and then let YAML guess each bare value's type. An `idp:` key `book-4` came back as `"book_4"`, a tube `maintenance-x` as `"maintenance_x"`, a key `2026-12-09` as the Integer `20261209`, a key `12345` as an Integer, and `yes`, `no`, `on` and `off` as booleans. The gem now reads bodies line by line: a quoted value is a String, whole numbers are Integers, decimals are Floats, `true` and `false` are booleans, an empty value or `""` is nil, and anything else is the String as sent. Keys and names are always Strings, whatever they look like: `idempotency-key`, `group`, `after-group`, `concurrency-key`, `tube` and `state` in `stats-job`, `id`, `name`, `hostname`, `os`, `platform` and `version` in `stats`, and `name` in `stats-tube` and `stats-group`. That holds against servers that send them bare (tuber up to 0.17, beanstalkd's `id`) and servers that quote them (tuberq/tuber#9). A job put again with the keys read from its `stats-job` now deduplicates against the original.
* Behaviour change: code that matched the underscored values, such as `job.stats.tube == "maintenance_x"`, has to match the real ones. `list-tubes` and `list-tubes-watched` give every name as a String: the raw `transmit('list-tubes')[:body]` gave the Integer `123` for a tube named `123`, `true` for `yes`, nil for `null` and `31` for `0x1F`, and `tubes.all` and `tubes.watched` turned those into `"123"`, `"true"`, `""` and `"31"`. `tubes.watched` also dropped the weight of a tube named like a number, so a reconnect replayed it unweighted.
* `schedules.stats` reads the `\"` and `\\` escapes in a quoted value, as `stats` does.
* Fix a client staying dead after an outage that outlasted its reconnect. Once the reconnect gave up with the server still down, the connection was left closed, and every later command raised `Tuber::NotConnected` ("Connection to beanstalk 'host:port' is closed!", with no cause) until the process restarted, even with the server back. Now each later command first makes one connect attempt: while the server is down it fails fast, naming why the connect failed, and the first command after the server is back reconnects, replays the tube state and goes ahead. The same goes for a connection given up on after the server kept answering `DRAINING`. A connection closed with `close` still raises until `reconnect!`.
* Reconnecting holds the connection's lock until the tube state is replayed, so other threads' commands wait for it. One could go out on the new socket before the replayed `use`, and a put sent then went into the `default` tube. Threads that find the same connection dead make one new connection between them, rather than one each.
* Reconnecting replays the used tube first. A watch the server refused, such as a weighted watch on a server without weights, stopped the replay before the `use`. That error was raised once, and after it every put went to the `default` tube without one.

## 0.11.0 (December 8 2026)

Many jobs in one call. `put_batch` sends them as Tuber's `put-batch`, up to
1000 jobs per command, or one `put` per job on servers without it.

* Add `Tube#put_batch(jobs)`, taking `[body, options]` pairs and returning what `put` returns for each job, `state:` included for an `idp:` duplicate. On a Tuber with `put-batch` (tuberq/tuber#5), a chunk of up to 1000 jobs or 16 MiB is one round trip and, at `--sync-interval 0`, one fsync. On beanstalkd and Tuber up to 0.17 it sends one `put` per job. Results and errors are the same on every server. (#10)
* A refused job stops `put_batch`: the jobs before it got in, and the rest weren't tried. It raises the error `put` would, with the new `UnexpectedResponse#inserted` holding the results of the jobs that got in, so `rescue Tuber::OutOfStorageError` covers `put` and `put_batch` alike. `inserted` is nil on an error from any other call. A body over the server's `max-job-size` raises `JobTooBigError` before any job is sent. A draining server is waited on and the refused job resent, as for `put`. After a dropped connection nothing is resent.
* Add `Connection#batch_limits`: the server's `max-put-batch`, `max-put-batch-bytes`, `max-reserve-batch`, `max-delete-batch` and `max-job-size`, read from `stats` on the first batch call on a socket and again after a reconnect. `put-batch` is sent only to a server that reports `max-put-batch`: beanstalkd would read its jobs as commands.
* `reserve_batch(count)` asks for at most the server's `max-reserve-batch` (1000 when not reported), returning up to `count` jobs as it promises, instead of `BAD_FORMAT` for a count over the limit.
* `delete_batch(ids)` sends ids in chunks of the server's `max-delete-batch` (1000 when not reported) and adds up the counts, instead of `BAD_FORMAT` past 1000 ids. Each chunk is atomic; a call past the limit is several. `delete_batch([])` returns zero counts without sending anything, instead of `BAD_FORMAT`.
* `put_batch` checks each job's options as `put` does (0.10.1), before any job is sent, so a bad key raises `ArgumentError` naming it rather than getting its whole chunk refused.

## 0.10.1 (December 8 2026)

A security fix: `put` checks its options before sending them. Upgrade if any
of `put`'s options can come from user input, such as an `idp:` key built from a
request parameter.

* Fix command injection through `put`'s options. Their values went into the command line unchecked, so a key holding a CRLF ended the put early and the rest of it ran as commands on the connection. For example `idp: "x\r\nAAA\r\ndelete 1"`, an `idp:` key built from user input, deleted job 1. `put` now raises `ArgumentError` before sending anything for an `idp:`, `con:`, `grp:` or `aft:` key that tuber wouldn't take (up to 200 bytes of `A-Za-z0-9-+/;.$_()`, not starting with `-`), an `idp:` TTL or `con:` limit that isn't a whole number (a `con:` limit of at least 1), `grp:` equal to `aft:`, or a `pri`, `delay` or `ttr` that isn't a whole number up to 2^32-1. Every value tuber accepted still passes, including numbers given as Strings or `ActiveSupport::Duration`s. Recurring schedules get the same checks for their tags.
* Fix the README's examples for job dependencies, idempotency and concurrency keys. They used `group:`, `after:`, `idempotency:`, `idempotency_ttl:`, `concurrency:` and `concurrency_limit:`, which `put` has never read: it ignored them, and the job went in without the tag. The options are `grp:`, `aft:`, `idp:` (or `idp: [key, ttl]`) and `con:` (or `con: [key, limit]`).

## 0.10.0 (December 8 2026)

A way to see the server filling up before it starts refusing puts. Nothing
changes for code that doesn't call it.

* Add `Tuber#capacity`: how full the server is against its two put budgets, memory (`--max-jobs-size`) and disk (`--max-storage-bytes`), from one `stats` round trip. It returns a `Tuber::Capacity` with `memory_used`, `memory_limit`, `storage_used` and `storage_limit` in bytes, plus `memory_fraction`, `storage_fraction` and `fraction` (the fuller of the two). Memory counts recurring schedules beside jobs. Storage counts the WAL segment and per-body overhead tuber holds back, so a fraction of 1.0 means puts are refused. An unset limit reads as unlimited (nil limit and fraction). A budget the server doesn't report (beanstalkd, an older Tuber) reads as unknown (all nil, `*_known?` false), not an error. See "Capacity" in the README. (#9)

## 0.9.0 (November 25 2026)

A `process!` loop that respects its handler and talks to the server less. A
handler that released or buried its own job used to have that silently undone,
and the loop asked the server about jobs it had just dealt with.

* Fix `process!` deleting a job its handler had already released, buried or deleted. Tuber and beanstalkd both delete ready, delayed and buried jobs, so a retry the handler scheduled was lost, and a job it buried vanished. A handler that deleted its own job and called `stop!` left the loop blocked in `reserve`. The loop now leaves a job its handler settled alone. Behaviour change: a handler that releases or buries its job keeps that job. (#5)
* `process!` sends only the commands it needs. A successful job takes `reserve`, `stats-job` and `delete`, one fewer than before. A job released for a retry takes four commands instead of eight, and a buried one four instead of six. (#3)
* `Job#release` fetched the job's stats twice, even when given `:pri` and `:delay`. It now fetches them once, and not at all when given both. `Job#bury` no longer fetches them when given `:pri`. (#3)
* Add `Job#settled?`, true once this object has deleted, released or buried the job. It is known locally, without asking the server. (#3)

## 0.8.0 (November 22 2026)

Surviving a server whose host vanishes. A consumer blocked in `reserve` used to
wait forever on a connection whose server had gone without closing it, as after
a host reboot. It now notices in about a minute, reconnects and carries on.

* Turn on TCP keepalive by default, so a consumer blocked in `reserve` notices a server whose host vanished without closing the connection (a reboot that takes the network down first, a power cut, a partition) in about 60 seconds, instead of waiting forever on a half-open socket. Tune it with `keepalive_idle` (30), `keepalive_interval` (10) and `keepalive_count` (3), or turn it off with `keepalive = false`. (#2)
* Heal the connection after `Errno::ETIMEDOUT` (a failed keepalive) and `IO::TimeoutError` (a read or write timeout), as for a dropped socket: an idempotent command such as `reserve` reconnects and is re-sent, and the caller never sees the error. A timeout is re-sent at most once. A second one on a fresh socket means the server is up but not answering, and is raised.
* Fix `read_timeout` and `write_timeout`, which did nothing on Ruby 3.0 and newer: Ruby's sockets are non-blocking from 3.0 on, and ignore `SO_RCVTIMEO`/`SO_SNDTIMEO`. They now use `IO#timeout` on Ruby 3.2 and newer. Older Rubies keep the `setsockopt` fallback. Behaviour change: with `read_timeout` set, a reply that takes longer now raises `IO::TimeoutError` after one re-send. `reserve-with-timeout` and `reserve_batch` with a timeout get their own timeout added to `read_timeout`, and a plain `reserve` has no read deadline.

## 0.7.0 (October 11 2026)

Recurring schedules. A Tuber with the scheduler runs an app's recurring jobs
itself, so the app can drop its scheduler process. This release adds the client
side. Nothing changes for code that doesn't call it.

* Add `Tuber#schedules`: `sync(owner) { |s| s.add ... }` replaces an owner's whole set of entries in one step, and `list` and `stats` show what the server holds. `s.add` takes `cron:` (with `zone:`), `every:` (with `offset:`) or a raw `spec:`, the put options with their usual defaults and value shapes, and `catchup:`. See "Recurring Schedules" in the README.
* `sync` refuses an empty set unless given `allow_empty: true`. An empty sync removes every entry the owner has, and an app that loaded an empty config by mistake shouldn't wipe its schedule.
* `sync` runs on a short-lived connection of its own, closed afterwards. A worker blocked in `reserve` on the client's connection can't hold it up, and an error partway can't leave that connection mid-sync. If the socket drops, the whole sync is re-run from the start, never resumed partway.
* Add `Tuber::ScheduleSyncError` for a sync tuber refuses. It names the owner, the refused entry (`#entry`) and tuber's reply (`#status`). The gem aborts the sync before raising, so the previous schedule keeps running. `#applied?` is true for the one exception: a commit that took effect but couldn't be written to disk.
* `schedules.stats` returns a `StatStruct`, like tube and job stats: `stats.next_fire` or `stats["next-fire"]`. Times come back as `Time` in the entry's own zone, counters as Integers, and empty fields as nil.
* Add `Connection#transmit_raw`, which returns an `OK <bytes>` body unparsed. `transmit`'s YAML handling rewrites `:`, `-` and `~` inside values, and schedule stats are full of them.
* Fix a put refused with `OUT_OF_STORAGE` coming back as a result hash, as though it had succeeded. Tuber sends that reply once a persistent server's `--max-storage-bytes` budget is spent. It now raises the new `Tuber::OutOfStorageError`, as `OUT_OF_MEMORY` raises `OutOfMemoryError`.
* `Tuber::UnexpectedResponse.new` takes an optional message as a third argument.

## 0.6.0 (September 16 2026)

Reconnection release. The gem retried reconnects but not connects, so a
consumer that caught `Tuber::NotConnected` and built a new client — the obvious
thing to write — never reached the retrying path, and a server restart of a few
seconds was enough to kill it. `reconnect!` makes the existing healing
reachable, and `connect_retries` gives a cold start a window wider than the
outage. Existing behaviour is unchanged until `connect_retries` is raised, with
two exceptions noted below: `NotConnected` messages gained a suffix (the
historical text remains a strict prefix), and a connect error other than
`ECONNREFUSED` is now retried and surfaced as `NotConnected` rather than
escaping as a raw `Errno`.

* Add `Tuber#reconnect!` / `Connection#reconnect!`: re-establishes the connection and replays its tube state (watched tubes with their weights, the used tube, the reserve mode). This healing only ever ran when the connection itself noticed a dropped socket, so a consumer that caught `Tuber::NotConnected` had no way to reach it and had to build a new client — which starts with no tube state and has to re-watch and re-weight every tube by hand.
* Add `connect_retries` and `connect_retry_interval` configuration. The initial connect took exactly one attempt with no retry, so a cold start during a server restart — a web boot, a fresh `Tuber.new`, a daemon rebuilding its client after an error — failed where an established connection would have healed. Defaults to the historical single attempt; raising it also lifts the reconnect budget of connections already established, so one knob covers both.
* Retry a connect that fails for any reason the server might be unreachable (`ETIMEDOUT`, `EHOSTUNREACH`, `ENETUNREACH`, DNS failure, connect timeout), not only `ECONNREFUSED`. Those previously escaped as a raw `Errno` from the middle of a reconnect, a class no consumer thinks to rescue.
* `Tuber::NotConnected` now names the underlying error in its message and keeps it as the exception's `cause`. A bare `rescue` collapsed every connect failure into "Connection to beanstalk '...' is closed!", hiding whether the server refused, timed out, or was never resolved — exactly what you need during an outage.
* `Connection#close` no longer raises if the socket cannot be closed cleanly; the connection is gone either way and `reconnect!` must not fail on the way to replacing it.
* Fix a reconnect silently dropping per-tube weights and the connection's reserve mode ([#1](https://github.com/tuberq/tuber-gem/issues/1)). Both are per-connection server state that a fresh socket resets, so a consumer that healed across a brief server restart kept working but quietly fell back to FIFO. `Connection` now remembers the weight each tube was watched with and the mode set by `Tubes#reserve_mode`, and replays them (watch, then `ignore default`, then `reserve-mode`) when re-initialising tubes.
* Fix `_initialize_tubes` sending `ignore default` after a reconnect even when `default` was one of the watched tubes, which dropped it from the watch list.
* `Connection#add_to_watched` now takes an optional weight as a second argument, and `Connection#tube_weights` / `Connection#reserve_mode` expose the replayed state.

## 0.5.1 (August 13 2026)

* Fix empty keyword arguments forwarded through `Tube#transmit`, `Tubes#transmit` and `Jobs#transmit` arriving as an extra positional `{}` on Ruby 2.7
* CI: start the Tuber container with an explicit `server` subcommand, add Ruby 4.0 to the test matrix

## 0.5.0 (August 13 2026)

First functional release under the `tuber` name. Versioning restarts below 1.0
while the Tuber-first API settles; 1.0.0 will follow once it has. Entries below
1.1.4 with earlier version numbers are beaneater history.

* **Renamed from `beaneater` to `tuber`** (briefly `russet` while the gem name was being freed up, though never published under that name). The `Beaneater` class is now `Tuber`, and `require 'beaneater'` becomes `require 'tuber'`. Nothing else changed in the rename — see "Migrating from beaneater" in the README.
* Fix `_with_retry` retransmitting non-idempotent commands (`put`/`delete`/`release`/`bury`/`touch`/`kick` and batch variants) after a reconnect: the first send's fate is unknown, so a re-sent `put` could duplicate a job and a re-sent `delete` could raise `NOT_FOUND` for work that succeeded. These verbs now reconnect (and re-watch tubes) but re-raise the original connection error so the caller decides; idempotent commands keep the transparent retry.
* Add `Jobs#touch_all` (Tuber 0.12.0+): one-command heartbeat for every job the connection holds, returning how many were still held
* Add `Tube#flush_buried` (Tuber only): atomically deletes only the buried jobs in a tube, returning the count
* Add optional long-poll `timeout` to `reserve_batch` (Tuber only): `tubes.reserve_batch(count, timeout)` blocks up to `timeout` seconds for the first job, then drains what's ready
* Add `connect_timeout` (Ruby 3+), `resolv_timeout` (Ruby 3+), `read_timeout`, and `write_timeout` configuration options (@rveznaver)
* Fix fractional timeout handling for `read_timeout` and `write_timeout` socket options
* Add `TUBER_URL` environment variable and `config.tuber_url` as the primary way to point at a server; `BEANSTALKD_URL` and `config.beanstalkd_url` remain as compatible fallbacks/aliases
* Tests can target a specific server via `TUBER_TEST_ADDRESS`, and Tuber-only tests skip automatically against stock beanstalkd; CI runs the full suite against Tuber and the portable subset against beanstalkd
* Fix `StatStruct#[]` raising a `SyntaxError` when looking up hyphenated beanstalkd keys (e.g. `stats['current-jobs-ready']`); keys are now underscored before lookup to match how they are stored

## 1.1.4 (March 6 2026)

* Add frozen string literal comments for Ruby 3.4 compatibility (@nearapogee)
* Update tests for Ruby 3.4.x (@nearapogee)
* Add GitHub Actions CI workflow (@Ifiht)
* Update README.md (@Ifiht)

## 1.1.3 (Oct 14 2022)

* Fixes issue introduced in 1.1.2 re YML parsing (@pond)
* Fix job lookup test so it passes again

## 1.1.2 (Oct 10 2022)

* Fixes beaneater when used with Ruby 3.1 and YAML 4 (@pond)

## 1.1.1 (April 27th 2021)

* Support Ruby 3 keyword arguments (@yahonda)
* Add CI for Ruby 3 (@yahonda)

## 1.1.0 (April 25th 2021)

* 'clear' behavior was failing unexpectedly, swallow issues during delete as well (@bfolkens)
* Fix assigned but unused variables (@utilum)
* Fix last_used tube not stored (@albb0920)
* Fix deprecation warning in ruby 2.7 (@albb0920)
* Fix watched tubes not restored after reconnect (@albb0920)
* Fix keyword arguemnt warning (@albb0920)

## 1.0.0 (April 26th 2015)

* Beginning from version 1.0.0 the support for `Beaneater::Pool` has been dropped (@alup)
* `Jobs#find_all` method has been removed, since it is no longer necessary after removing pool (@alup)
* `Tubes` is now an enumerable allowing `tubes` to be handled as a collection (@Aethelflaed)

## 0.3.3 (August 16th 2014)

* Fix failure when job is not defined and fix exception handling for jobs (@nicholasorenrawlings)
* Add reserve_timeout option to job processing (@nicholasorenrawlings)
* Add travis-ci badge (@tdg5)
* Fix tests to run more reliably (@tdg5)

## 0.3.2 (Sept 15 2013)

* Fix #29 ExpectedCrlfError name and invocation (@tdg5)

## 0.3.1 (Jun 28 2013)

* Fixes issue with "chomp" nil exception when losing connection (Thanks @simao)
* Better handling of unknown or invalid commands during transmit
* Raise proper CRLF exception (Thanks @carlosmoutinho)

## 0.3.0 (Jan 23 2013)

* Replace Telnet with tcpsocket thanks @vidarh

## 0.2.2 (Dec 2 2012)

* Fixes status and ID parsing in a response (Thanks @justincase)

## 0.2.1 (Dec 1 2012)

* Convert command to ASCII_8Bit to avoid gsub issues

## 0.2.0 (Nov 12 2012)
* Fix 1.8.7 compatibility issues
* Add configuration block to beaneater and better job parsing
* BREAKING: json jobs now return as string by default not hashes

## 0.1.2 (Nov 7 2012)

* Add timeout: false to transmit to allow longer reserve

## 0.1.1 (Nov 4 2012)

* Add `Jobs#find_all` to fix #10
* Fixed issue with `tubes-list` by merging results
* Add `Job#ttr`, `Job#pri`, `Job#delay`
* Improved yardocs coverage and accuracy

## 0.1.0 (Nov 1 2012)

* Initial release!
