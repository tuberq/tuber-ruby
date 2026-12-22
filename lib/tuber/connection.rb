# frozen_string_literal: true

require 'yaml'
require 'socket'
require 'timeout'

class Tuber
  # Loads openssl, which only an https:// address needs.
  autoload :TlsSocket, 'tuber/tls_socket'

  # Represents a connection to a beanstalkd instance.
  class Connection

    # Default number of retries to send a command to a connection
    MAX_RETRIES = 3

    # Default retry interval
    DEFAULT_RETRY_INTERVAL = 1

    # @!attribute address
    #   @return [String] returns Beanstalkd server address
    #   @example
    #     @conn.address # => "localhost:11300"
    # @!attribute host
    #   @return [String, nil] returns Beanstalkd server host, nil on a Unix socket
    #   @example
    #     @conn.host # => "localhost"
    # @!attribute port
    #  @return [Integer, nil] returns Beanstalkd server port, nil on a Unix socket
    #  @example
    #    @conn.port # => "11300"
    # @!attribute connection
    #   @return [TCPSocket, UNIXSocket, Tuber::TlsSocket] returns connection object
    attr_reader :address, :host, :port, :connection

    # @!attribute tubes_watched
    #   @returns [Array<String>] returns currently watched tube names
    # @!attribute tube_used
    #   @returns [String] returns currently used tube name
    # @!attribute reserve_mode
    #   @returns [String, Symbol, nil] the reserve mode set on this connection,
    #     nil when it was never set (the server default is fifo)
    attr_accessor :tube_used, :reserve_mode
    attr_reader :tubes_watched

    # @!attribute tube_weights
    #   @returns [Hash{String => Integer}] weight last watched with, per tube.
    #     Tubes watched without a weight are absent: the server resets a tube's
    #     weight to 1 on a plain `watch`, so "no weight" is state worth keeping.
    attr_reader :tube_weights

    # A command sent again after a reconnect that loses its connection within
    # this many seconds has spent one of the reconnect's tries (see
    # #_with_retry). Longer than a Docker port forward takes to drop a
    # connection to a container that isn't there, which can be 3 seconds, and
    # shorter than any sensible limit a proxy puts on an idle connection.
    QUICK_DROP = 5

    # Default port value for beanstalk connection
    DEFAULT_PORT = 11300

    # What an address that's the path of a Unix socket starts with, as in
    # tuber's and beanstalkd's `-l unix:<path>`.
    UNIX_PREFIX = 'unix:'

    # Seconds an http:// or https:// address has, once connected to, to start
    # TLS and answer the upgrade. Without a limit a proxy that takes the
    # connection and never answers would hold the caller for good.
    UPGRADE_TIMEOUT = 10

    # Commands that must not be retransmitted after a dropped connection.
    # The socket dying between write and readline leaves the first send's
    # fate unknown: a re-sent put can insert a duplicate job, and a re-sent
    # delete/release/bury/touch acts on a job whose reservation died with
    # the old socket — the server answers NOT_FOUND for work that actually
    # succeeded, and so does a re-sent cancel. For these verbs the connection
    # is healed but the original error is re-raised so the caller decides.
    # Everything else (reserve, watch, stats, peek, ...) converges to the
    # same state on a re-send and keeps the transparent retry.
    #
    # In a session the reservation outlives the socket, so the server can be
    # asked: one that still has the job reserved for this client never ran a
    # command that would have ended that, and it's sent again (see
    # #_with_retry).
    NON_IDEMPOTENT_COMMANDS = %w[put put-batch delete delete-batch release bury touch touch-all
                                 kick kick-job kick-buried cancel].freeze

    # Commands answered with RESERVED lines. Before a socket's first one the
    # connection asks for the job's stats on them (see #_ask_for_reserve_meta).
    RESERVE_COMMANDS = %w[reserve reserve-with-timeout reserve-job reserve-batch].freeze

    # Commands for a job by its id that end this connection's reservation of
    # it, if it has one.
    SETTLING_COMMANDS = %w[delete release bury].freeze

    # con-set's and rate-set's replies: applied, or not because an `if-` check
    # failed. Each has the key's limit or interval in force after it (see
    # Tuber::Cons#set and Tuber::Rates#set).
    KEY_SET_STATES = %w[CON_SET CON_CHANGED RATE_SET RATE_CHANGED].freeze

    # The replies other than a refusal (UnexpectedResponse::ERROR_STATES) that
    # each command can have, by its verb, from tuber's docs/protocol.md:
    # beanstalkd's are among them. Any other reply is a MalformedReply, as a
    # put answered with a word no reply to it starts with mustn't be reported
    # as a job put. A verb not here, sent with #transmit by a caller who knows
    # a newer server's commands, can have any.
    REPLIES = {
      # BURIED <id>: beanstalkd, out of memory to queue the job
      'put' => %w[INSERTED BURIED],
      # Each job's line in its reply (see #_put_batch_chunk)
      'put-batch' => %w[INSERTED],
      'use' => %w[USING],
      'reserve' => %w[RESERVED],
      'reserve-with-timeout' => %w[RESERVED],
      'reserve-job' => %w[RESERVED],
      'delete' => %w[DELETED],
      'cancel' => %w[CANCELLED],
      'release' => %w[RELEASED],
      'bury' => %w[BURIED],
      'touch' => %w[TOUCHED],
      'touch-all' => %w[TOUCHED_ALL],
      'watch' => %w[WATCHING],
      'ignore' => %w[WATCHING],
      # USING <mode> up to tuber 0.30.0
      'reserve-mode' => %w[RESERVE_MODE USING],
      'reserve-meta' => %w[RESERVE_META],
      'session' => %w[SESSION],
      'con-set' => %w[CON_SET CON_CHANGED],
      'rate-set' => %w[RATE_SET RATE_CHANGED],
      'kick' => %w[KICKED],
      'kick-buried' => %w[KICKED],
      'kick-job' => %w[KICKED],
      'pause-tube' => %w[PAUSED],
      'flush-tube' => %w[FLUSHED],
      'flush-buried' => %w[FLUSHED],
      'list-tube-used' => %w[USING],
      'drain' => %w[DRAINING],
      'undrain' => %w[NOT_DRAINING],
      'schedule-begin' => %w[SYNCING],
      'schedule-put' => %w[STAGED],
      'schedule-commit' => %w[SYNCED],
      'schedule-abort' => %w[ABORTED NOT_SYNCING],
    }.merge(
      %w[peek peek-ready peek-delayed peek-buried peek-reserved].to_h { |verb| [verb, %w[FOUND]] },
      %w[stats stats-job stats-tube stats-group stats-idp stats-con stats-rate stats-schedule
         list-tubes list-tubes-watched list-reserved list-jobs list-groups list-cons list-rates
         list-schedules].to_h { |verb| [verb, %w[OK]] }
    ).freeze

    # Replies that refuse one command, by its verb, and are another's
    # success, so they aren't in UnexpectedResponse::ERROR_STATES.
    REFUSALS = {
      # beanstalkd couldn't queue the job, and buried it: a BuriedError
      'release' => %w[BURIED],
    }.freeze

    # How many of the words after a reply's first are numbers, by the first:
    # those it must have, then those it may. A put's BURIED has the job's id
    # and a bury's none, and kick's KICKED has a count and kick-job's
    # none. The words after those aren't looked at, so a field a later tuber
    # adds isn't malformed: INSERTED gained the job's state, then its pri.
    REPLY_NUMBERS = {
      'INSERTED' => [1, 0],
      'RESERVED' => [2, 0],
      'FOUND' => [2, 0],
      'OK' => [1, 0],
      'WATCHING' => [1, 0],
      'FLUSHED' => [1, 0],
      'TOUCHED_ALL' => [1, 0],
      'BURIED' => [0, 1],
      'KICKED' => [0, 1],
    }.freeze

    # Commands with a body after their line. No other has a line break in
    # it: the rest would be read as a command of its own.
    BODY_COMMANDS = %w[put put-batch schedule-put].freeze

    # Most jobs or ids a batch command takes on a server that doesn't report
    # its own limit in stats: every Tuber with reserve-batch and delete-batch
    # refuses more than 1000.
    DEFAULT_BATCH_LIMIT = 1000

    # The stats fields #batch_limits keeps, by the key it keeps each under.
    BATCH_LIMIT_FIELDS = {
      max_put_batch: 'max-put-batch',
      max_put_batch_bytes: 'max-put-batch-bytes',
      max_reserve_batch: 'max-reserve-batch',
      max_delete_batch: 'max-delete-batch',
      max_job_size: 'max-job-size',
    }.freeze

    # The first Tuber whose puts can name their tube, with a `tube:` tag. Its
    # stats have nothing to say so but the version.
    PUT_TUBE_VERSION = [0, 32].freeze

    # Errno names that mean "the server is not reachable right now" during a
    # connect attempt. Every one of them is worth another try: a host coming
    # back from a restart answers EHOSTUNREACH or ETIMEDOUT as readily as
    # ECONNREFUSED, and a raw Errno escaping the connection is a class no
    # consumer thinks to rescue. The last two are a Unix socket's: ENOENT while
    # a server that removed its file on the way down is restarting, and EAGAIN
    # on Linux when its backlog is full.
    CONNECT_ERROR_NAMES = %w[
      ECONNREFUSED ECONNRESET ECONNABORTED ETIMEDOUT
      EHOSTUNREACH EHOSTDOWN ENETUNREACH ENETDOWN EPIPE
      ENOENT EAGAIN
    ].freeze

    # The resolved exception classes, skipping any Errno the platform lacks.
    # SocketError covers a name that will not resolve (a DNS server restarting
    # alongside the queue), IO::TimeoutError a connect_timeout on Ruby >= 3.2.
    CONNECT_ERRORS = (
      CONNECT_ERROR_NAMES.map { |name| Errno.const_get(name) if Errno.const_defined?(name) }.compact +
      [SocketError] +
      (defined?(IO::TimeoutError) ? [IO::TimeoutError] : [])
    ).freeze

    # What a blocked read or write raises once the server is judged gone
    # without having said so: Errno::ETIMEDOUT when keepalive probes go
    # unanswered, IO::TimeoutError (Ruby >= 3.2) when read_timeout or
    # write_timeout runs out. The socket is useless afterwards either way: a
    # reply still in flight could arrive later and be read as the answer to
    # the next command.
    TIMEOUT_ERRORS = (
      [Errno::ETIMEDOUT] + (defined?(IO::TimeoutError) ? [IO::TimeoutError] : [])
    ).freeze

    # Whether this Ruby has IO#timeout (3.2 and newer), the only read and
    # write timeout its non-blocking sockets honour. SO_RCVTIMEO and
    # SO_SNDTIMEO are kept for older Rubies but have no effect from 3.0 on.
    IO_TIMEOUTS = IO.method_defined?(:timeout=)

    # Initializes new connection.
    #
    # @param [String] address beanstalkd instance address: a host, with or
    #   without a port; `unix:` and the path of a Unix socket, a relative one
    #   being relative to the directory the process is in now; or
    #   `http[s]://host[:port][/path]`, for tuber's --http-port or a proxy in
    #   front of it
    # @param [Boolean, String, Symbol, nil] session Whether to keep the jobs it
    #   has reserved when the connection drops, or a name to do it under, as
    #   for Tuber.new. nil for Tuber::Configuration#sessions.
    # @example
    #   Tuber::Connection.new('127.0.0.1')
    #   Tuber::Connection.new('127.0.0.1:11300')
    #   Tuber::Connection.new('unix:/run/tuber.sock')
    #   Tuber::Connection.new('https://queue.example.com')
    #
    #   ENV['TUBER_URL'] = '127.0.0.1:11300'
    #   @b = Tuber.new
    #   @b.connection.host # => '127.0.0.1'
    #   @b.connection.port # => '11300'
    #
    # @raise [Tuber::NotConnected] Could not connect. The underlying error is
    #   named in the message and kept as the exception's +cause+.
    # @raise [ArgumentError] +session+ is a name tuber wouldn't take
    #
    def initialize(address, session: nil)
      session = config.sessions if session.nil?
      if session
        @session = Session.new(session == true ? nil : session)
        ObjectSpace.define_finalizer(self, Session.finalizer(@session))
      end
      @address = address || _host_from_env || Tuber.configuration.tuber_url
      @mutex = FairLock.new
      @tube_lock = FairLock.new
      @closed = false
      # The ids of the jobs the client was given and hasn't settled, so far as
      # it knows: a Hash for its keys. A Session's are those the server says it
      # has, and only where there are sessions, so a job lost while the
      # connection was down isn't in them (see #touch_held).
      @held = {}
      @tube_used = 'default'
      @tubes_watched = ['default']
      @tube_weights = {}
      @reserve_mode = nil
      @reserve_meta = true
      @reserve_meta_socket = nil
      @key_defaults = {}
      @given_up_on = nil # the last lost socket the tries ran out on (see #_replace_socket)
      @reserves = false # a worker's, once it has sent a reserve
      @outage = nil

      _connect(tries: config.connect_retries.to_i + 1,
               retry_interval: config.connect_retry_interval)
    rescue Tuber::NotConnected, ArgumentError
      raise # already carries its cause; do not wrap it twice. Or a bad session name
    rescue => ex
      _raise_not_connected!(ex)
    end

    # Send commands to beanstalkd server via connection.
    #
    # A reserve's response has :reserve_stats when the server sent the job's
    # stats with it (see #_ask_for_reserve_meta).
    #
    # @param [Hash{String => String, Number}>] options Retained for compatibility
    # @param [String] command Beanstalkd command
    # @return [Array<Hash{String => String, Number}>] Beanstalkd command response
    # @raise [Tuber::UnexpectedResponse] The server refused it
    # @raise [Tuber::MalformedReply] A reply the command can't have (see
    #   REPLIES). What it did is unknown.
    # @raise [ArgumentError] A line break in a command without a body. Nothing
    #   is sent.
    # @example
    #   @conn = Tuber::Connection.new
    #   @conn.transmit('bury 123')
    #   @conn.transmit('stats')
    #
    def transmit(command, **options)
      # Binary before anything reads it: a body that isn't valid in the
      # command's encoding would make the matching below raise.
      command = command.to_s.b
      verb = command[/\A\S+/]
      if !BODY_COMMANDS.include?(verb) && command.match?(/[\r\n]/)
        raise ArgumentError, "refusing to send #{command.inspect[0, 100]}: " \
                             "a line break would end it early, and the rest would run as a command of its own"
      end
      retransmit = !NON_IDEMPOTENT_COMMANDS.include?(verb)
      settles = SETTLING_COMMANDS.include?(verb)
      job_id = command[/\A\S+ (\d+)/, 1] if settles || verb == 'touch'
      jobs = verb == 'touch-all' ? :any : [job_id].compact
      _with_retry(retransmit: retransmit, unless_lost: jobs, patience: _patience_for(command),
                  **options.slice(:retry_interval, :init)) do
        @mutex.synchronize do
          _raise_not_connected! unless connection

          reserves = RESERVE_COMMANDS.include?(verb)
          _prepare_to_reserve if reserves
          _write(command + "\r\n", read_timeout: _read_timeout_for(command))
          res = _read_line
          begin
            response = parse_response(command, res)
          rescue NotFoundError
            @held.delete(job_id) if settles # the caller hears it's not its own
            raise
          end
          # Here, with the reply, so that a reconnect by another thread can't
          # come between the two and put the old tube back.
          @tube_used = response[:id] if verb == 'use'
          _remember_reserve_meta(response) if verb == 'reserve-meta'
          _reserved(response[:id]) if reserves
          _settled(job_id) if settles
          # A job of its own that it cancelled, it no longer holds.
          _settled(command[/\Acancel (\d+)/, 1]) if verb == 'cancel'
          response
        end
      end
    rescue IOError, SystemCallError
      raise unless verb == 'delete' && _delete_got_in?(job_id)

      @mutex.synchronize { @held.delete(job_id) }
      { status: 'DELETED' }
    end

    # Runs the block with the used tube kept as the block leaves it: another
    # thread that wants to use one waits until it ends. A put, peek or kick
    # goes to whichever tube the connection used last, so each is sent in here
    # with the `use` before it (see Tuber::Tube#safe_use). A put that names
    # its tube has no need of it (see #put).
    #
    # It's a lock of its own, as #transmit takes the other for each command,
    # and to reconnect. Take this one first. A thread that has it already goes
    # straight in.
    #
    # @return What the block returns
    # @api private
    def hold_tube(&block)
      return yield if @tube_lock.owned?

      @tube_lock.synchronize(&block)
    end

    # Touches every job the client holds, for Tuber::Jobs#keep_alive, and finds
    # those it has lost: their ttr ran out, or the connection dropped with no
    # session to keep them. Each is returned once.
    #
    # It's one touch-all, unless that counts fewer jobs than the client was
    # given and hasn't settled. Then each is touched by its id, to learn which
    # are gone. beanstalkd and tuber before 0.12 have no touch-all, so there
    # it's always a touch for each.
    #
    # @return [Array<String>] The ids of the jobs lost since the last time
    # @raise As #transmit does. The rest haven't been touched.
    # @api private
    def touch_held
      count =
        begin
          transmit('touch-all')[:id].to_i
        rescue UnknownCommandError
          0
        end
      held = @mutex.synchronize { @held.keys }
      return [] if count >= held.size

      gone = held.select do |id|
        transmit("touch #{id}")
        false
      rescue NotFoundError
        true
      end
      # Not lost if another thread settled it since the ids were read. And only
      # now, so that those found before a touch that raises are found again.
      @mutex.synchronize { gone.select { |id| @held.delete(id) } }
    end

    # Reserves a batch of jobs atomically.
    #
    # Without a +timeout+ (or with +timeout+ of 0) the command is non-blocking:
    # it returns whatever is ready immediately, possibly an empty array. With a
    # positive +timeout+ it long-polls, blocking until the first job arrives (up
    # to +timeout+ seconds) and then draining everything ready, up to +count+.
    #
    # A +count+ over the server's max-reserve-batch (see #batch_limits) asks
    # for that many instead, so the call returns up to +count+ jobs rather
    # than BAD_FORMAT.
    #
    # @param [Integer] count Maximum number of jobs to reserve
    # @param [Integer] timeout Seconds to long-poll for the first job (nil = non-blocking)
    # @return [Array<Hash>] Array of job hashes with :status, :id, :body keys,
    #   and :reserve_stats when the server sent the job's stats
    # @raise [Tuber::DeadlineSoonError] A reserved job's TTR is about to expire
    #
    def reserve_batch(count, timeout = nil)
      count = [count.to_i, _batch_limits(patience: timeout)[:max_reserve_batch] || DEFAULT_BATCH_LIMIT].min
      _with_retry(patience: timeout) do
        @mutex.synchronize do
          _raise_not_connected! unless connection

          cmd = timeout ? "reserve-batch #{count} #{timeout}" : "reserve-batch #{count}"
          _prepare_to_reserve
          _write(cmd + "\r\n", read_timeout: _read_timeout_for(cmd))

          _, count = _expect_reply!(cmd, _read_line.chomp, 'RESERVED_BATCH', 1)

          # Every job is read off the socket before any is parsed: a parser
          # that raises partway would leave the rest of the reply unread, to
          # be read as the replies to later commands.
          frames = Array.new(count.to_i) do
            _, job_id, bytes_str, *fields = _expect_reply!(cmd, _read_line.chomp, 'RESERVED', 2)
            [job_id, _read_body(bytes_str.to_i, cmd), fields]
          end
          jobs = frames.map do |job_id, body, fields|
            res = { status: "RESERVED", id: job_id, body: config.job_parser.call(body) }
            stats = ReplyBody.reserve_fields(fields)
            res[:reserve_stats] = stats if stats
            res
          end
          _reserved(*jobs.map { |job| job[:id] })
          jobs
        end
      end
    end

    # Deletes a batch of jobs.
    #
    # The ids go in chunks of at most the server's max-delete-batch (see
    # #batch_limits), one delete-batch each. A chunk is deleted atomically, but
    # a call with more ids than that is several chunks: if one is refused, or
    # the connection drops, the chunks before it stay deleted.
    #
    # @param [Array<Integer, String>] ids Job IDs to delete
    # @return [Hash] with :deleted and :not_found counts, added up over the chunks
    #
    def delete_batch(ids)
      totals = { deleted: 0, not_found: 0 }
      return totals if ids.empty?

      limits = _batch_limits(patience: Float::INFINITY, jobs: ids.map(&:to_s))
      ids.each_slice(limits[:max_delete_batch] || DEFAULT_BATCH_LIMIT) do |chunk|
        counts = _delete_batch(chunk)
        totals[:deleted] += counts[:deleted]
        totals[:not_found] += counts[:not_found]
      end
      totals
    end

    # Puts a job into +tube+. Tube#put is the way in: it fills in the defaults
    # and serialises the body.
    #
    # From Tuber 0.32.0 the put names its tube, with a `tube:` tag, so it goes
    # there whatever other threads are using, in one round trip. Any other
    # server needs a `use` first, and the two kept together (see #hold_tube).
    # It's never sent the tag: beanstalkd refuses the put and then reads the
    # job's body as commands. So the first put on a socket asks for the
    # server's stats, for its version (see #batch_limits).
    #
    # @param [String] tube The tube's name
    # @param [String] args As a put takes them ("<pri> <delay> <ttr> <bytes>
    #   [tags]"), without a `tube:`
    # @param [String] body The body, serialised
    # @yield To use the tube, when the server needs that
    # @return [Hash] As #transmit returns for a put
    # @api private Use Tube#put
    #
    def put(tube, args, body)
      while _names_tube?(limits = batch_limits, tube)
        response = _put_naming_tube(tube, args, body, limits)
        return response if response
        # The socket changed after the limits were read: read them again.
      end

      hold_tube do
        yield
        transmit(_put_command(args, body))
      end
    end

    # Puts +jobs+ into +tube+, in order. Tube#put_batch is the way in: it fills
    # in the defaults and serialises the bodies.
    #
    # Each job names the tube where the server takes that, and otherwise the
    # tube is used first, as for #put. Callers are in #hold_tube for the second.
    #
    # When the server reports max-put-batch (see #batch_limits), the jobs go
    # as put-batch commands, in chunks under its limits. Otherwise, as on
    # beanstalkd and tuber up to 0.17, they go as one put each. Either way the
    # jobs are tried in order and the first refusal stops the call, so what
    # got in is always the first jobs.
    #
    # Every error raised below is tagged Tuber::PutBatchFailure, with the
    # results of the jobs that got in and how many after them are in doubt.
    #
    # @param [String] tube The tube's name
    # @param [Array<Array(String, String)>] jobs [args, body] pairs, each as
    #   #put takes them
    # @yield To use the tube, when the server needs that
    # @return [Array<Hash>] one result per job, each what #transmit returns for a put
    # @raise [Tuber::UnexpectedResponse] A job, or a whole chunk, was refused:
    #   the error put would raise
    # @raise [Tuber::JobTooBigError] A body is over the server's max-job-size.
    #   No job was sent.
    # @raise [EOFError, SystemCallError, IOError, Tuber::NotConnected] The
    #   connection failed. Nothing was resent.
    # @api private Use Tube#put_batch
    #
    def put_batch(tube, jobs)
      results = []
      in_flight = 0 # jobs sent whose reply hasn't been read
      return results if jobs.empty?

      _refuse_oversized_jobs!(jobs, batch_limits[:max_job_size])
      untagged, tagged = jobs, nil
      draining_tries = MAX_RETRIES
      while results.size < jobs.size
        limits = batch_limits
        if _names_tube?(limits, tube)
          jobs = tagged ||= untagged.map { |args, body| [_name_tube(args, tube), body] }
        else
          jobs = untagged
          yield
        end
        unless limits[:max_put_batch]
          jobs.drop(results.size).each do |args, body|
            in_flight = 1
            results << transmit(_put_command(args, body))
            in_flight = 0
          rescue UnexpectedResponse
            in_flight = 0 # the server answered: it refused the job
            raise
          end
          break
        end

        chunk = jobs[results.size, _put_batch_chunk_size(jobs, results.size, limits)]
        in_flight = chunk.size
        sent = _put_batch_chunk(chunk, limits)
        in_flight = 0
        next unless sent # the socket changed after the limits were read: read them again

        cmd, accepted, refusal = sent
        results.concat(accepted)
        next unless refusal

        status = refusal[/\A\S*/]
        raise UnexpectedResponse.from_status(status, cmd) unless status == 'DRAINING'

        # A server that answers DRAINING took none of the chunk's jobs: the
        # ones before the refusal can only be idp: duplicates. Wait and resend
        # from the refused job, as #_with_retry does for a put.
        draining_tries -= 1
        if draining_tries.zero?
          # Not #close: the next command reconnects. Under the lock, so as
          # not to cut off another thread's command waiting on its reply.
          @mutex.synchronize { _drop_socket }
          raise DrainingError.new(status, cmd)
        end
        sleep(DEFAULT_RETRY_INTERVAL)
      end
      results
    rescue UnexpectedResponse, NotConnected, IOError, SystemCallError => ex
      # A refusal, a reply that couldn't be read, a dropped connection or a
      # failed reconnect. Only a reply left unread leaves jobs in doubt.
      PutBatchFailure.tag(ex, results, in_flight)
      raise
    end

    # The server's limits for batch commands, from its stats: a frozen Hash
    # with :max_put_batch, :max_put_batch_bytes, :max_reserve_batch,
    # :max_delete_batch and :max_job_size, each nil when the server doesn't
    # report it. And :put_tube, whether a put can name its tube (see #put).
    #
    # Read once per socket, on the first call, and read again after a
    # reconnect: the new socket may reach a different server. A server
    # without :max_put_batch has no put-batch (beanstalkd, tuber up to 0.17),
    # and must never be sent one: beanstalkd answers its first line
    # UNKNOWN_COMMAND, then reads each job as a command.
    #
    # @return [Hash{Symbol => Integer, Boolean, nil}]
    # @example
    #   @conn.batch_limits[:max_put_batch] # => 1000, or nil on beanstalkd
    #
    def batch_limits
      _batch_limits
    end

    # Sends a command answered with `OK <bytes>` and returns the body
    # unparsed, for replies #parse_response doesn't read: list-schedules and
    # stats-schedule, whose times, specs and tags Tuber::Schedules reads
    # itself.
    #
    # @param [String] command A command whose success reply is `OK <bytes>`
    # @return [String] The reply body (the YAML document), without its CRLF
    # @raise [Tuber::UnexpectedResponse] A refusal, e.g. NotFoundError
    # @raise [Tuber::MalformedReply] Any other reply
    #
    def transmit_raw(command)
      _with_retry do
        @mutex.synchronize do
          _raise_not_connected! unless connection

          _write(command + "\r\n")
          _, bytes = _expect_reply!(command, _read_line.chomp, 'OK', 1)

          _read_body(bytes.to_i, command).force_encoding(Encoding::UTF_8)
        end
      end
    end

    # Replaces +owner+'s recurring schedule with +entries+ in one exchange:
    # schedule-begin, a schedule-put per entry, schedule-commit. The mutex is
    # held throughout, so no other command interleaves with it on the socket.
    #
    # A dropped socket makes the server discard what was staged, so the whole
    # exchange is re-run on a fresh connection — never resumed partway. That
    # is safe because a sync is idempotent; if the drop came after the commit
    # landed, the re-run reports every entry as unchanged.
    #
    # Run it on a connection of its own, and close that afterwards, as
    # Tuber::Schedules#sync does: any other error partway can leave the server
    # mid-sync on this socket with a reply unread.
    #
    # @param [String] owner The owner whose entries are replaced
    # @param [Array<Tuber::Schedules::Entry>] entries The complete new set
    # @return [Tuber::Schedules::SyncResult]
    # @raise [Tuber::ScheduleSyncError] The server refused the sync
    # @api private Use Tuber::Schedules#sync, which validates the entries
    #
    def schedule_sync(owner, entries)
      _with_retry do
        @mutex.synchronize do
          _raise_not_connected! unless connection

          cmd = "schedule-begin #{owner}"
          reply = _round_trip(cmd)
          raise ScheduleSyncError.new(reply[/\A\S*/], cmd, owner: owner) unless reply == "SYNCING #{owner}"

          entries.each do |entry|
            cmd = "schedule-put #{entry.line}"
            reply = _round_trip(cmd, entry.body)
            next if reply == 'STAGED'

            # The refusal has already doomed the sync; the commit would only
            # say ABORTED. Abort now so the error names the entry, and so the
            # connection leaves sync mode before the caller sees it.
            _round_trip('schedule-abort')
            raise ScheduleSyncError.new(reply, cmd, owner: owner, entry: entry.name)
          end

          status, *counts = _round_trip('schedule-commit').split(' ')
          unless status == 'SYNCED' && counts.size == 4
            raise ScheduleSyncError.new(status.to_s, 'schedule-commit', owner: owner)
          end
          Schedules::SyncResult.new(*counts.map(&:to_i))
        end
      end
    end

    # Close connection with beanstalkd server. Commands sent after it raise
    # Tuber::NotConnected until #reconnect! is called; a connection lost any
    # other way reconnects by itself on the next command.
    #
    # Any jobs it has reserved go back to their queues.
    #
    # From another thread it also ends a command's wait for a server that's
    # away (see Tuber::Configuration#wait_for_server), within half a second.
    # The command raises Tuber::NotConnected, and the jobs, which the server
    # can't be told of, wait out their ttr.
    #
    # @example
    #  @conn.close
    #
    def close
      @closed = true
      if @session
        @session.quit
        @session.start_over
      end
      @held.clear
      @outage = nil
      _drop_socket
    end

    # Re-establishes this connection and replays its tube state onto the new
    # socket: watched tubes with the weights they were watched with, the used
    # tube, and the reserve mode. Safe to call whether the current socket is
    # healthy, dropped, or already closed.
    #
    # This is the same healing the connection performs internally when a
    # command notices the socket has died, exposed for consumers that hold a
    # connection across an outage. Prefer it to building a new Tuber: a fresh
    # Connection makes a single connect attempt by default (see
    # Tuber::Configuration#connect_retries) and starts with no tube state, so
    # the caller has to re-watch and re-weight everything by hand. Nor has it
    # the jobs this one has reserved, which in a session come back too.
    #
    # It waits for a command another thread has in progress on this
    # connection, so that nothing goes out on the new socket before its tube
    # state. A plain reserve is in progress until a job arrives, so calling
    # this from another thread won't free a worker blocked in one. There's
    # no need: a reserve on a server that vanished fails once keepalive
    # gives up on it, about a minute with the defaults (see
    # Tuber::Configuration#keepalive), and the connection reconnects by
    # itself once the server is back.
    #
    # @param [Integer, nil] tries Maximum number of connect attempts, nil for
    #   the configured default (see Tuber::Configuration#connect_retries). A
    #   connect whose socket drops before the tube state is back on it is a
    #   failed attempt, as a refused one is.
    # @param [Numeric, nil] retry_interval Seconds to wait between attempts,
    #   nil for the configured default
    # @return [Tuber::Connection] self
    # @raise [Tuber::NotConnected] Every connect attempt failed
    # @example
    #   begin
    #     job = @conn.transmit("reserve")
    #   rescue Tuber::NotConnected
    #     @conn.reconnect!   # watches, weights and reserve mode come back with it
    #     retry
    #   end
    #
    def reconnect!(tries: nil, retry_interval: nil)
      @mutex.synchronize do
        @closed = false
        _reconnect(tries: tries || _connect_tries,
                   retry_interval: retry_interval || config.connect_retry_interval)
      end
      self
    end

    # Returns string representation of job.
    #
    # @example
    #  @conn.inspect
    #
    def to_s
      return "#<Tuber::Connection address=#{address.inspect}>" if @http || !host

      "#<Tuber::Connection host=#{host.inspect} port=#{port.inspect}>"
    end
    alias :inspect :to_s

    # Records a tube as watched, along with the weight it was watched with.
    #
    # @param [String] tube_name Name of the tube now being watched
    # @param [Integer, nil] weight Weight passed to `watch`, nil for a plain watch
    def add_to_watched(tube_name, weight = nil)
      @tubes_watched << tube_name
      @tubes_watched.uniq!
      if weight
        @tube_weights[tube_name] = weight
      else
        @tube_weights.delete(tube_name)
      end
      @tubes_watched
    end

    def remove_from_watched(tube_name)
      @tube_weights.delete(tube_name)
      @tubes_watched.delete(tube_name)
    end

    # Sends a con: or rate: key's default, and again on every new socket from
    # now on: +command+, a con-set or rate-set with an if- check (see
    # Tuber::Cons#default and Tuber::Rates#default). A later default for the
    # same key replaces the earlier one.
    #
    # If the server refuses it now, the key's earlier default is put back, or
    # with none it's forgotten.
    #
    # @param [String] name The key as a tag, e.g. "con:shopify": con: and
    #   rate: keys of one name are different keys
    # @param [String] command The command to send
    # @return [Hash] The response, as #transmit returns it
    # @raise [Tuber::UnexpectedResponse] The server refused it
    # @api private
    def transmit_default(name, command)
      previous = @mutex.synchronize do
        replaced = @key_defaults[name]
        @key_defaults[name] = command
        replaced
      end
      transmit(command)
    rescue UnexpectedResponse => ex
      # Only a refusal of this command: the transmit can first heal the
      # socket, and a refusal of that replay is another command's.
      _restore_default(name, command, previous) if ex.cmd == command
      raise
    end

    # Replaces the watched tube list, dropping weights for tubes that are no
    # longer watched.
    def tubes_watched=(tube_names)
      @tubes_watched = tube_names
      @tube_weights.keep_if { |name, _| @tubes_watched.include?(name) }
      @tubes_watched
    end

    protected

    # Establish a connection based on beanstalk address.
    #
    # @return [TCPSocket, UNIXSocket, Tuber::TlsSocket] connection for specified address.
    # @raise [Tuber::NotConnected] Could not connect to specified beanstalkd instance.
    # @example
    #  establish_connection('localhost:3005')
    #
    def establish_connection
      @address = address.first if address.is_a?(Array)
      unix = address.start_with?(UNIX_PREFIX)
      socket = if unix
        _open_unix_socket
      elsif HttpAddress.match?(address)
        _open_http_socket
      else
        host, port = address.split(':')
        _open_tcp_socket(host, port || DEFAULT_PORT)
      end

      begin
        # Over a Unix socket there's no network to lose the server to.
        _enable_keepalive(socket) if config.keepalive && !unix
        unless IO_TIMEOUTS # IO#timeout is set per exchange instead, in #_write
          socket.setsockopt(Socket::SOL_SOCKET, Socket::SO_RCVTIMEO, _timeval_for(config.read_timeout)) if config.read_timeout
          socket.setsockopt(Socket::SOL_SOCKET, Socket::SO_SNDTIMEO, _timeval_for(config.write_timeout)) if config.write_timeout
        end
        @connection = socket
      rescue
        socket.close rescue nil
        raise
      end
    end

    # Parses the response and returns the useful beanstalk response.
    # Will read the body if one is indicated by the status.
    #
    # @param [String] cmd Beanstalk command transmitted
    # @param [String] res Telnet command response
    # @return [Array<Hash{String => String, Number}>] Beanstalk response with
    #   `status`, `id`, `body`, and for a RESERVED line with the job's stats
    #   after its byte count, `reserve_stats`
    # @raise [Tuber::UnexpectedResponse] Response from beanstalk command was an error status
    # @raise [Tuber::MalformedReply] A reply +cmd+ can't have (see
    #   #_check_reply!). The socket is dropped.
    # @example
    #  parse_response("delete 56", "DELETED 56\nFOO")
    #   # => { :body => "FOO", :status => "DELETED", :id => 56 }
    #
    def parse_response(cmd, res)
      status = res.chomp
      body_values = status.split(/\s/)
      status = body_values[0]
      if status == "DRAINING" && cmd.strip.start_with?("drain")
        return { status: status }
      end
      if UnexpectedResponse::ERROR_STATES.include?(status) || REFUSALS[cmd[/\A\S*/]]&.include?(status)
        raise UnexpectedResponse.from_status(status, cmd)
      end
      _check_reply!(cmd, res, body_values)
      body = nil
      if status == 'FLUSHED'
        return { status: status, id: body_values[1] }
      end
      if KEY_SET_STATES.include?(status)
        # The reply has the key's settings as key=value words.
        return { status: status, body: ReplyBody.words(body_values.drop(1)) || {} }
      end
      if ['OK','FOUND', 'RESERVED'].include?(status)
        # Read to the end of the reply before parsing it, so a parser that
        # raises leaves nothing of it on the socket. A RESERVED line can have
        # the job's stats after its byte count, so its count is the third
        # word, not the last.
        bytes = status == 'RESERVED' ? body_values[2] : body_values[-1]
        raw_body = _read_body(bytes.to_i, cmd)
        body = if status == 'OK'
          ReplyBody.parse(cmd, raw_body.force_encoding(Encoding::UTF_8))
        else
          config.job_parser.call(raw_body)
        end
      end
      id = body_values[1]
      response = { :status => status }
      response[:id] = id if id
      response[:body] = body if body
      response[:state] = body_values[2] if status == 'INSERTED' && body_values[2]
      if status == 'RESERVED'
        stats = ReplyBody.reserve_fields(body_values.drop(3))
        response[:reserve_stats] = stats if stats
      end
      response
    end

    # Returns configuration options for tuber
    #
    # @return [Tuber::Configuration] configuration object
    def config
      Tuber.configuration
    end

    private

    # Puts back on a freshly established socket what the last one had: the
    # session, so the jobs it has reserved, and with +init+ the tube state.
    # The session goes first, as a refusal of the tube state stops there.
    # Callers hold the mutex.
    #
    # @raise As #_initialize_tubes
    def _restore_state(init)
      _join_session if @session&.joined?
      _initialize_tubes if init
    rescue *TIMEOUT_ERRORS => ex
      _drop_socket
      _raise_not_connected!(ex)
    end

    # Replays this connection's tube state onto a freshly established socket.
    # Weights and reserve mode are per-connection server state that a new socket
    # resets, so a reconnect that only re-watched the tube names would silently
    # drop a weighted consumer back to FIFO. Order matters: the used tube
    # first, then watch, then drop default, then set the mode.
    #
    # The used tube goes first because an error reply stops the replay and
    # keeps the socket (dropping it would make every command reconnect and
    # fail the same way). A watch refused partway, such as a weighted watch on
    # a server without weights, raises, so the caller hears of it. A `use`
    # never sent would send every later put to the default tube, and nobody
    # would hear of that.
    #
    # Last come the con: and rate: keys' defaults (see Tuber::Cons#default
    # and Tuber::Rates#default), each a con-set or rate-set that changes
    # nothing if the key has one set: a tuber that restarted may have lost
    # them, and this puts them back. An answer of CON_CHANGED or RATE_CHANGED
    # means the key had one already. One refused, as by a server rolled back
    # to a tuber without the command, is skipped with a warning and the rest
    # are sent: raised from here, the refusal would stand in for the error
    # that made the connection reconnect, so a put that may have gone in
    # would be reported as refused.
    #
    # Callers hold the mutex from the connect until this returns, so no other
    # command goes out on the new socket before its tube state is back: a put
    # slipped in between would land in the default tube.
    #
    # @raise [IOError, SystemCallError] The socket failed partway. #_connect,
    #   which calls this, drops it and counts a failed connect attempt.
    #   #_restore_state makes a NotConnected of a server that didn't answer
    #   (see TIMEOUT_ERRORS).
    # @raise [Tuber::UnexpectedResponse] The server refused a command. The
    #   socket is kept, with the state replayed before it.
    def _initialize_tubes
      _replay("use #{tube_used}") if @tube_used != 'default'

      if @tubes_watched != ['default'] || @tube_weights.any?
        tubes_watched.each do |t|
          weight = @tube_weights[t]
          _replay(weight ? "watch #{t} #{weight}" : "watch #{t}")
        end

        _replay("ignore default") unless @tubes_watched.include?('default')
      end

      _replay("reserve-mode #{@reserve_mode}") if @reserve_mode && @reserve_mode.to_s != 'fifo'

      @key_defaults.each do |name, command|
        begin
          _replay(command)
        rescue UnexpectedResponse => ex
          warn "tuber: #{ex.status} to #{command.inspect} on reconnect: #{name}'s default wasn't put back"
        end
      end
    end

    # Takes back #transmit_default, if +name+'s default is still +command+:
    # +previous+ is put back, or with none the key is forgotten.
    def _restore_default(name, command, previous)
      @mutex.synchronize do
        next unless @key_defaults[name].equal?(command)

        previous ? @key_defaults[name] = previous : @key_defaults.delete(name)
      end
    end

    # One command of #_initialize_tubes. Callers hold the mutex.
    def _replay(command)
      parse_response(command, _round_trip(command))
    end

    # Writes one command, and a body framed as for put when given, and reads
    # the one-line reply. Callers hold the mutex.
    #
    # @return [String] The reply line without its CRLF
    def _round_trip(command, body = nil)
      frame = "#{command}\r\n".b
      frame << body.b << "\r\n" if body
      _write(frame)
      _read_line.chomp
    end

    # Reads one line of a reply. Every line goes through here, since what comes
    # back isn't always one: an HTTP port's answer is named as that, with what
    # to do, before anything takes it for a reply it can't read (see
    # MalformedReply). Callers hold the mutex.
    #
    # @return [String] The line with its CRLF
    # @raise [EOFError] The connection closed partway through the line, or
    #   before it
    # @raise [Tuber::NotConnected] The server answers in HTTP, as tuber's
    #   --http-port and --metrics-port do. It closes after that, so the socket
    #   is dropped.
    def _read_line
      line = connection.readline
      raise EOFError, "the connection closed partway through a reply" unless line.end_with?("\n")

      @session&.waiting = false
      if line.start_with?('SESSION_TAKEN')
        # Under the same ID the two would go on taking it from each other.
        @session&.give_up_name
        raise SessionTaken, "another client took over this connection's session"
      end
      return line unless line.start_with?('HTTP/')

      _drop_socket
      instead = host ? "give it as http://#{host}:#{port}" : "give the queue's own"
      _raise_not_connected!(UnexpectedResponse.new(line[/\S+/], nil,
        "it answered #{line.chomp.inspect}: that's an HTTP port's address, so #{instead}"))
    end

    # Raises a MalformedReply for a reply +cmd+ can't have: a first word not in
    # its REPLIES, or one whose REPLY_NUMBERS aren't numbers. Callers hold the
    # mutex.
    #
    # @param [String] line The reply's line
    # @param [Array<String>] words Its words
    def _check_reply!(cmd, line, words)
      allowed = REPLIES[cmd[/\A\S*/]]
      must, may = REPLY_NUMBERS[words[0]]
      return if (allowed.nil? || allowed.include?(words[0])) &&
                (must.nil? || (words.size > must && words[1, must + may].all? { |w| w.match?(/\A\d+\z/) }))

      _malformed!(cmd, line)
    end

    # The words of +line+, a reply to +cmd+ read outside #parse_response,
    # which must be +want+ with +numbers+ numbers after it. Callers hold the
    # mutex.
    #
    # @return [Array<String>]
    # @raise [Tuber::UnexpectedResponse] A refusal
    # @raise [Tuber::MalformedReply] Anything else
    def _expect_reply!(cmd, line, want, numbers)
      words = line.split(/\s/)
      if words[0] == want && words.size > numbers && words[1, numbers].all? { |w| w.match?(/\A\d+\z/) }
        return words
      end
      raise UnexpectedResponse.from_status(words[0], cmd) if UnexpectedResponse::ERROR_STATES.include?(words[0])

      _malformed!(cmd, line)
    end

    # Drops the socket and raises a MalformedReply for +line+: where a reply
    # that couldn't be read ends, and the next starts, can't be known.
    # Callers hold the mutex.
    def _malformed!(cmd, line)
      _drop_socket
      raise MalformedReply.new(line, cmd)
    end

    # Reads a reply's body of +bytes+ and the CRLF after it. Callers hold the
    # mutex.
    #
    # @return [String] The body, unparsed and binary
    # @raise [Tuber::ExpectedCrlfError] The body wasn't followed by a CRLF
    def _read_body(bytes, cmd)
      body = connection.read(bytes)
      raise ExpectedCrlfError.new('EXPECTED_CRLF', cmd) unless connection.read(2) == "\r\n"

      body
    end

    # What goes out before a socket's first reserve: the session, which tuber
    # takes only before it, and the request for each job's stats. A connection
    # that only puts sends neither. Callers hold the mutex.
    def _prepare_to_reserve
      @reserves = true
      _join_session if @session && !@session.sent_on?(connection)
      _ask_for_reserve_meta
    end

    # Starts this connection's session, or resumes it on a new socket. Callers
    # hold the mutex.
    #
    # A resumed one is asked which jobs it has, since it may not be the jobs
    # this client had. One whose ttr ran out meanwhile has gone back to its
    # queue. And there can be one the client never saw, if the old socket
    # dropped as the server handed it over: it's released, or it would wait
    # out its ttr, or longer with a #touch_all keeping it.
    #
    # Any other answer means no session, so jobs go back when the socket
    # drops, as they always did: beanstalkd and tuber up to 0.30.0 answer
    # UNKNOWN_COMMAND.
    def _join_session
      @session.give_up_name if @session.forked?
      status, state = _round_trip("session #{@session.id}").split(' ')
      return @session.sent(connection, joined: false) unless status == 'SESSION'
      return @session.sent(connection, joined: true) unless state == 'resumed'
      return _replace_old_session unless @session.ours?

      pris = _replay('list-reserved')[:body].to_h do |line|
        id, *fields = line.split(' ')
        [id, ReplyBody.words(fields)['pri']]
      end
      known, unseen = pris.keys.partition { |id| @session.holds?([id]) }
      unseen.each { |id| _round_trip("release #{id} #{pris[id]} 0") }
      @session.sent(connection, joined: true, jobs: known)
    end

    # A session with a fixed ID that the server already had: an earlier
    # process's, killed with jobs in hand. They go back with `quit`, which
    # counts them as lost: a release would start that count again, and a job
    # that kills its worker every time would never be buried. Then this client
    # connects again, for a session of its own.
    def _replace_old_session
      _write("quit\r\n")
      connection.read # to the end, so the server has done it
      @session.sent(connection, joined: true)
      _reconnect(tries: _connect_tries, retry_interval: config.connect_retry_interval)
    end

    # Records jobs the server gave the client. Callers hold the mutex.
    def _reserved(*ids)
      ids.each { |id| @held[id] = true }
      @session&.reserved(*ids)
    end

    # Records jobs the client deleted, released or buried. Callers hold the
    # mutex.
    def _settled(*ids)
      ids.each { |id| @held.delete(id) }
      @session&.settled(*ids)
    end

    # Whether a delete whose answer was lost had got in, which the server can
    # say once the connection is back in a session: the job isn't there. One
    # that is there is left alone, as it may be another by the same id, on a
    # server that restarted without its queue.
    def _delete_got_in?(job_id)
      return false unless job_id && @connection && @session&.joined?
      return false if @session.holds?([job_id]) # it was sent again, and failed again

      transmit("stats-job #{job_id}")
      false
    rescue NotFoundError
      true
    rescue UnexpectedResponse, NotConnected, IOError, SystemCallError
      false
    end

    # Asks the server to put each job's stats on its RESERVED lines, with
    # tuber's `reserve-meta on`: once per socket, before its first reserve.
    # A worker then needs no stats-job to learn a job's tube, or how often it
    # was tried. A connection that only puts never asks.
    #
    # It's the socket's setting, so a new socket asks again. Any reply but
    # `RESERVE_META on` means jobs come without their stats, and Job asks
    # stats-job for them, as it always did: an older tuber answers
    # UNKNOWN_COMMAND, and beanstalkd BAD_FORMAT, reading the line as a
    # `reserve` with something after it. Nothing is sent once the caller has
    # sent `reserve-meta off` itself (see #_remember_reserve_meta). Callers
    # hold the mutex.
    def _ask_for_reserve_meta
      return if !@reserve_meta || @reserve_meta_socket.equal?(connection)

      _round_trip('reserve-meta on')
      @reserve_meta_socket = connection
    end

    # Keeps the choice of a reserve-meta the caller sent and the server took,
    # for this socket and every later one, as reserve_mode is kept: after
    # `reserve-meta off` no socket asks for the stats, and after `on` each
    # one does again. One the server refused changes nothing. Callers hold
    # the mutex.
    def _remember_reserve_meta(response)
      return unless response[:status] == 'RESERVE_META'

      @reserve_meta = response[:id] == 'on'
      @reserve_meta_socket = connection
    end

    # Reads the server's stats and keeps the BATCH_LIMIT_FIELDS, and whether
    # it's a Tuber whose puts can name their tube. Callers hold the mutex.
    #
    # @return [Hash{Symbol => Integer, Boolean, nil}]
    def _read_batch_limits
      _write("stats\r\n")
      stats = parse_response('stats', _read_line)[:body]
      stats = {} unless stats.is_a?(Hash)
      limits = BATCH_LIMIT_FIELDS.to_h do |key, field|
        value = stats[field]
        [key, value.is_a?(Integer) && value > 0 ? value : nil]
      end
      # beanstalkd's version is a number alone, such as 1.13.
      version = stats['version'].to_s[/\Atuber (\d+\.\d+)/, 1]
      limits[:put_tube] = !version.nil? && (version.split('.').map(&:to_i) <=> PUT_TUBE_VERSION) >= 0
      limits
    end

    # Whether a put into +tube+ can name it, on the server +limits+ came from.
    # Not a name tuber wouldn't take: it could add a tag of its own to the put,
    # or end the line. Used instead, it's refused as it always was.
    def _names_tube?(limits, tube)
      limits[:put_tube] && tube.bytesize <= Tube::MAX_KEY_BYTES && tube.b.match?(Tube::KEY)
    end

    # A put's args with the tag that names its tube.
    def _name_tube(args, tube)
      "#{args} tube:#{tube}"
    end

    # Whether +limits+ are those of the server the socket reaches now. Callers
    # hold the mutex, so that it stays so until what depends on it is sent.
    def _still_on?(limits)
      socket, current = @batch_limits
      socket.equal?(connection) && current.equal?(limits)
    end

    # Sends a put that names its tube. Nothing is resent after a dropped
    # connection, as for any put.
    #
    # @param [Hash] limits The #batch_limits that said the server takes it
    # @return [Hash, nil] As #transmit returns for a put. nil, sending nothing,
    #   when the socket isn't the one +limits+ were read on: it may reach a
    #   server that doesn't take the tag.
    def _put_naming_tube(tube, args, body, limits)
      command = _put_command(_name_tube(args, tube), body)
      _with_retry(retransmit: false) do
        @mutex.synchronize do
          _raise_not_connected! unless connection
          return nil unless _still_on?(limits)

          _write(command + "\r\n")
          parse_response(command, _read_line)
        end
      end
    end

    # One delete-batch of at most max-delete-batch ids.
    #
    # @return [Hash] with :deleted and :not_found counts
    def _delete_batch(ids)
      ids = ids.map(&:to_s)
      _with_retry(retransmit: false, unless_lost: ids, patience: Float::INFINITY) do
        @mutex.synchronize do
          _raise_not_connected! unless connection

          cmd = "delete-batch #{ids.join(' ')}"
          _write(cmd + "\r\n")

          _, deleted, not_found = _expect_reply!(cmd, _read_line.chomp, 'DELETED_BATCH', 2)

          _settled(*ids)
          { deleted: deleted.to_i, not_found: not_found.to_i }
        end
      end
    end

    # Raises before any job is sent when a body is over the server's
    # max-job-size. Sent, it would get its whole put-batch chunk refused,
    # the jobs before it included, and the reply couldn't say which job.
    #
    # @param [Array<Array(String, String)>] jobs [args, body] pairs
    # @param [Integer, nil] max_job_size nil when the server doesn't say
    # @raise [Tuber::JobTooBigError]
    def _refuse_oversized_jobs!(jobs, max_job_size)
      return unless max_job_size

      jobs.each_with_index do |(_, body), index|
        next if body.bytesize <= max_job_size

        raise JobTooBigError.new('JOB_TOO_BIG', 'put-batch',
          "job #{index} of the batch is #{body.bytesize} bytes, over the server's " \
          "max-job-size of #{max_job_size}. No job was sent.")
      end
    end

    # A put command for an [args, body] pair, kept binary so a body that isn't
    # valid in the args' encoding can't break the interpolation.
    def _put_command(args, body)
      "put #{args}\r\n".b << body.b
    end

    # How many jobs from +start+ the next put-batch can take: at most
    # max-put-batch, and at most max-put-batch-bytes of frame. Always at least
    # one, so a job whose frame alone is over the bytes limit goes by itself
    # and its refusal names it.
    #
    # @return [Integer]
    def _put_batch_chunk_size(jobs, start, limits)
      max_jobs = limits[:max_put_batch]
      max_bytes = limits[:max_put_batch_bytes]
      count = bytes = 0
      (start...jobs.size).each do |index|
        args, body = jobs[index]
        job_bytes = _put_batch_job_bytes(args, body)
        break if count == max_jobs || (count > 0 && max_bytes && bytes + job_bytes > max_bytes)

        count += 1
        bytes += job_bytes
      end
      count
    end

    # A job's share of a put-batch frame: its line and body, each with its CRLF.
    def _put_batch_job_bytes(args, body)
      args.bytesize + 2 + body.bytesize + 2
    end

    # Sends one put-batch of +chunk+ and reads its reply. Header and frame go
    # in one write. Nothing is resent after a dropped connection: the server
    # may have applied the chunk, and the reply saying so is gone.
    #
    # @param [Array<Array(String, String)>] chunk [args, body] pairs
    # @param [Hash] limits The #batch_limits the chunk was cut to
    # @return [Array(String, Array<Hash>, String), nil] the command sent, the
    #   results of the jobs that got in, and the reply refusing the next one
    #   (nil when every job got in). nil instead, sending nothing, when the
    #   socket isn't the one +limits+ were read on: it may reach a server
    #   that has no put-batch.
    # @raise [Tuber::MalformedReply] A reply it can't have: how many of the
    #   chunk's jobs got in is unknown
    def _put_batch_chunk(chunk, limits)
      _with_retry(retransmit: false) do
        @mutex.synchronize do
          _raise_not_connected! unless connection
          return nil unless _still_on?(limits)

          frame_bytes = chunk.sum { |args, body| _put_batch_job_bytes(args, body) }
          cmd = "put-batch #{chunk.size} #{frame_bytes}"
          frame = String.new("#{cmd}\r\n", encoding: Encoding::BINARY, capacity: cmd.bytesize + 2 + frame_bytes)
          chunk.each { |args, body| frame << args.b << "\r\n" << body.b << "\r\n" }
          _write(frame)

          header = _read_line.chomp
          status, count = header.split(' ', 2)
          # A refusal instead of INSERTED_BATCH refuses the whole chunk: a
          # BAD_FORMAT or JOB_TOO_BIG frame, or in strict mode an
          # INTERNAL_ERROR for a failed fsync or WAL write, which takes every
          # job in the chunk back. (An INTERNAL_ERROR inside INSERTED_BATCH is
          # one job's, the jobs before it standing.)
          unless status == 'INSERTED_BATCH'
            return [cmd, [], header] if UnexpectedResponse::ERROR_STATES.include?(status)

            _malformed!(cmd, header)
          end

          count = Integer(count.to_s, exception: false)
          # The lines that follow can't be told apart from later replies, so
          # this socket is done with. Not #close: the next command reconnects.
          _malformed!(cmd, header) unless count && count.between?(1, chunk.size)

          # One line per job tried. Every line but the last is INSERTED: the
          # server stops at the first refusal. The last can be a refusal even
          # when count is the chunk's size, so its status decides, not count.
          lines = Array.new(count) { _read_line.chomp }
          refusal = lines.pop unless lines.last.start_with?('INSERTED ')
          _malformed!(cmd, refusal) if refusal && !UnexpectedResponse::ERROR_STATES.include?(refusal[/\A\S*/])
          accepted = lines.map do |line|
            _malformed!(cmd, line) unless line.start_with?('INSERTED ')
            parse_response(cmd, line)
          end
          [cmd, accepted, refusal]
        end
      end
    end

    # Wrapper method for capturing certain failures and retry the payload block
    #
    # @param [Proc] block The command to execute.
    # @param [Numeric, nil] retry_interval Seconds to wait between the connect
    #   attempts of a reconnect, and between the retries of a command the
    #   server answered DRAINING. nil for the defaults: connect attempts wait
    #   config.connect_retry_interval, as a cold start and #reconnect! do, and
    #   DRAINING retries wait DEFAULT_RETRY_INTERVAL.
    # @param [Boolean] retransmit Whether the command is safe to re-send after
    #   a reconnect. When false the connection is still healed (reconnect +
    #   tube re-init) but the original connection error is re-raised.
    # @param [Array<String>, Symbol] unless_lost With +retransmit+ false,
    #   the ids of the jobs the command is for, or :any for whatever the
    #   client holds. It's re-sent if the reconnect resumed the session and
    #   the server still has one of them reserved for it: the command would
    #   have ended that, or for a touch does no harm twice. The old socket's
    #   can't run later: the server refuses it once the session has moved. A
    #   batch is all or nothing, so one job speaks for it.
    # @param [Numeric, nil] patience How long the command waits for a server
    #   that's away, in seconds, rather than for the configured tries (see
    #   #_backoff)
    # @param [Integer] tries The maximum number of tries in draining mode
    # @return [Object] Result of the block passed
    #
    # A timeout (see TIMEOUT_ERRORS) is retransmitted at most once. One fresh
    # socket heals a connection whose server vanished; a second timeout on it
    # means the server is up but not answering, and the caller hears so
    # rather than waiting on a loop that never ends.
    #
    # A command sent again can lose its new connection too. Within
    # QUICK_DROP seconds, that was no connection: something took the connect
    # for a server that isn't there, as a Docker port forward does while its
    # container restarts. It spends one of the tries the connect was made
    # with, and the next waits its turn, as after a refused connect. Without
    # that the command would be sent again at once, thousands of times a
    # second, for as long as the outage lasts. One that held for longer was a
    # real connection, so the next starts on a full set of tries: a worker's
    # reserve outlasts any number of proxies cutting idle connections. One
    # that another thread has already replaced spends nothing: what replaced
    # it may be good.
    #
    # A connection that was lost and couldn't be healed at the time (the
    # server was still down when the reconnect gave up) is healed before the
    # command: one connect attempt, so commands fail fast while the server is
    # down and the first one after it is back picks up where the connection
    # left off. That connect got through, so a command that loses it has the
    # full set of tries: a server can be reached just before it restarts.
    # A connection closed with #close is left closed.
    #
    # A worker's command with +patience+ doesn't fail fast. With no end to it,
    # its reconnects don't run out of tries, whether it found the connection
    # lost or lost it. One that ends only has the connection that was lost
    # already healed for that long: losing it, it has the tries it always had.
    #
    # Callers must not hold the mutex: healing takes it.
    #
    def _with_retry(retry_interval: nil, init: true, tries: MAX_RETRIES, retransmit: true, unless_lost: [],
                    patience: nil, &block)
      connect_interval = retry_interval || config.connect_retry_interval || DEFAULT_RETRY_INTERVAL
      connects_left = reconnected_at = nil
      timed_out = false
      resend = retransmit
      begin
        if _heal_lost_connection(init: init, backoff: _backoff(patience, unless_lost, connect_interval))
          connects_left ||= _connect_tries
          reconnected_at = _now
        end
        socket = @connection
        yield
      rescue EOFError, Errno::ECONNRESET, Errno::EPIPE,
        Errno::ECONNREFUSED, SessionTaken, *TIMEOUT_ERRORS => ex
        timeout = TIMEOUT_ERRORS.any? { |klass| ex.is_a?(klass) }
        quick = resend && !timeout && reconnected_at && _now - reconnected_at < QUICK_DROP
        backoff = nil unless quick
        backoff ||= _backoff(patience, unless_lost, connect_interval) if patience == Float::INFINITY
        if backoff
          connects_left = Float::INFINITY
        elsif !quick
          connects_left = _connect_tries
        end
        left = _replace_socket(socket, init: init, tries: connects_left, retry_interval: backoff || connect_interval,
                               spent_by: quick ? ex : nil)
        connects_left = left if left
        # A command answered SESSION_TAKEN wasn't run.
        resend = retransmit || ex.is_a?(SessionTaken) || @session&.holds?(unless_lost)
        raise ex unless resend
        if timeout
          raise ex if timed_out
          timed_out = true
        end
        reconnected_at = _now
        retry
      rescue Tuber::DrainingError
        tries -= 1
        if tries.zero?
          # Not #close: the next command reconnects. Under the lock, so as
          # not to cut off another thread's command waiting on its reply.
          @mutex.synchronize { _drop_socket }
          raise
        end
        sleep(retry_interval || DEFAULT_RETRY_INTERVAL)
        retry
      end
    end

    # Writes a command, and any body framed with it, then sets how long the
    # reads of its reply may block. Callers hold the mutex.
    #
    # On Ruby >= 3.2 both limits are IO#timeout, swapped between the write and
    # the reads; older Rubies get the SO_*TIMEO set at connect instead.
    #
    # @param [String] data The bytes to send
    # @param [Numeric, nil] read_timeout Seconds each read of the reply may
    #   block, nil for no limit (see #_read_timeout_for)
    def _write(data, read_timeout: config.read_timeout)
      connection.timeout = config.write_timeout if IO_TIMEOUTS
      @session&.waiting = true # until #_read_line has the reply
      connection.write(data)
      connection.timeout = read_timeout if IO_TIMEOUTS
    end

    # @return [TCPSocket] A connection to +host+ and +port+
    def _open_tcp_socket(host, port)
      @host, @port = host, Integer(port)

      tcp_opts = { connect_timeout: config.connect_timeout, resolv_timeout: config.resolv_timeout }.compact

      if RUBY_VERSION >= "3.0" && tcp_opts.any?
        TCPSocket.new(@host, @port, **tcp_opts)
      else
        TCPSocket.new(@host, @port)
      end
    end

    # Connects to an http:// or https:// address, up to where the protocol
    # starts.
    #
    # @return [TCPSocket, Tuber::TlsSocket]
    # @raise [Tuber::NotUpgraded] It answered, but not with the upgrade
    def _open_http_socket
      @http = HttpAddress.new(address)
      socket = _open_tcp_socket(@http.host, @http.port)
      begin
        Timeout.timeout(UPGRADE_TIMEOUT, Errno::ETIMEDOUT, "no answer to the upgrade in #{UPGRADE_TIMEOUT} seconds") do
          socket = TlsSocket.start(socket, @http.host) if @http.tls?
          @http.upgrade(socket)
        end
        upgraded = true
      ensure
        (socket.close rescue nil) unless upgraded
      end
      socket
    end

    # Makes a relative path absolute first, so that a reconnect finds the same
    # socket if the process has since changed directory. Not with
    # File.absolute_path, which resolves a `..` without following symlinks, or
    # File.expand_path, which expands a `~`: the server does neither.
    #
    # @return [UNIXSocket] A connection to the socket at the address's path
    def _open_unix_socket
      path = address.delete_prefix(UNIX_PREFIX)
      raise ArgumentError, "a unix: address needs a path, as in unix:/run/tuber.sock" if path.empty?

      path = File.join(Dir.pwd, path) unless path.start_with?('/')
      @address = UNIX_PREFIX + path
      UNIXSocket.new(path)
    end

    # How long the reply to +command+ may take: read_timeout, plus however
    # long the command asks the server to hold it before answering. A plain
    # reserve waits as long as it takes by design, so it has no deadline;
    # keepalive still notices a server that has vanished under it.
    #
    # @param [String] command The command line sent
    # @return [Numeric, nil] Seconds, or nil for no limit
    def _read_timeout_for(command)
      limit = config.read_timeout
      return limit unless limit

      words = command.to_s[/\A[^\r\n]*/].split
      case words[0]
      when 'reserve'              then nil
      when 'reserve-with-timeout' then limit + words[1].to_i
      when 'reserve-batch'        then limit + words[2].to_i # count, then timeout
      else limit
      end
    end

    # #batch_limits, for a batch command that may wait for the server: what it
    # asks first has to wait as it does (see #_with_retry).
    def _batch_limits(patience: nil, jobs: [])
      socket, limits = @batch_limits
      return limits if socket && socket.equal?(connection)

      _with_retry(patience: patience, unless_lost: jobs) do
        @mutex.synchronize do
          _raise_not_connected! unless connection

          limits = _read_batch_limits.freeze
          @batch_limits = [connection, limits]
          limits
        end
      end
    end

    # How long +command+ waits for a server that's away (see
    # Tuber::Configuration#wait_for_server). A plain reserve waits as long as
    # it takes for a job, so it does for the server. A reserve with a timeout
    # waits that long, so that a loop of them neither spins while the server is
    # away nor is late to see that it should stop. And a job that's done is
    # worth any wait: the server keeps it for its session, and runs it again if
    # it never hears.
    #
    # @param [String] command The command line
    # @return [Numeric, nil] Seconds, or nil for a command that doesn't wait
    def _patience_for(command)
      words = command[/\A[^\r\n]*/].split
      case words[0]
      when 'reserve', *SETTLING_COMMANDS then Float::INFINITY
      when 'reserve-with-timeout'        then words[1].to_i
      end
    end

    # The waits between the connects of a command that waits for the server.
    #
    # @param [Numeric, nil] patience As #_patience_for returns
    # @param [Array<String>] jobs The ids of the jobs the command is for. It
    #   waits only if the session holds one of them: without that the server
    #   has given them back, and there's nothing to wait for.
    # @param [Numeric] interval Seconds to wait first
    # @return [Tuber::Backoff, nil] nil when it doesn't wait
    def _backoff(patience, jobs, interval)
      return unless patience && config.wait_for_server
      return unless jobs.empty? || @session&.holds?(jobs)

      Backoff.new(interval, patience)
    end

    # Turns on TCP keepalive with the configured probe timings, so a read
    # blocked on a server that vanished without closing the connection fails
    # with Errno::ETIMEDOUT (or ECONNRESET, if the host is back and refuses
    # the probe) instead of waiting forever. Each timing is set only where the
    # platform has the option; macOS calls the idle time TCP_KEEPALIVE.
    #
    # @param [TCPSocket] socket A freshly connected socket
    def _enable_keepalive(socket)
      socket.setsockopt(Socket::SOL_SOCKET, Socket::SO_KEEPALIVE, true)
      {
        (Socket.const_defined?(:TCP_KEEPIDLE) ? :TCP_KEEPIDLE : :TCP_KEEPALIVE) => config.keepalive_idle,
        :TCP_KEEPINTVL => config.keepalive_interval,
        :TCP_KEEPCNT => config.keepalive_count,
      }.each do |name, value|
        next unless value && Socket.const_defined?(name)
        socket.setsockopt(Socket::IPPROTO_TCP, Socket.const_get(name), value.ceil)
      end
    end

    # Connect attempts to allow when healing a connection that was already
    # established. Never fewer than MAX_RETRIES, so the transparent retry
    # behaves exactly as it always has by default; raising connect_retries
    # lifts this with it, making one knob answer "how long should a client
    # ride out a server restart" for cold starts and reconnects alike.
    #
    # @return [Integer] maximum number of connect attempts
    def _connect_tries
      [MAX_RETRIES, config.connect_retries.to_i + 1].max
    end

    # Reconnects a connection that was lost and not closed with #close, as
    # when the server was still down at the last reconnect: one connect
    # attempt, or those +backoff+ allows, then the tube state replayed onto it.
    #
    # It holds the mutex throughout, so it is one heal however many threads
    # find the connection lost: the others wait for it, then go on with its
    # socket, and no command goes out on that socket before its tube state.
    #
    # @param [Boolean] init Whether to replay the tube state
    # @param [Tuber::Backoff, nil] backoff For a command that waits
    # @return [Integer, nil] nil when there was nothing to heal
    # @raise [Tuber::NotConnected] The server still refused, naming why
    def _heal_lost_connection(init:, backoff: nil)
      return if @connection || @closed

      @mutex.synchronize do
        return if @connection || @closed

        _reconnect(tries: backoff ? Float::INFINITY : 1, retry_interval: backoff, init: init)
      end
    end

    # Replaces a socket a command found dead, and replays the tube state onto
    # the new one, holding the mutex throughout as #_heal_lost_connection
    # does. Two threads whose commands failed on the same socket make one new
    # socket between them: the second finds it already replaced and uses it.
    # If it couldn't be, they don't each spend a set of tries on it either:
    # once one thread's have run out the others make one connect apiece, as
    # any later command does (see #_heal_lost_connection), or the last would
    # wait for all the rest's. A Backoff has no tries to spend, so a command
    # with one waits as it would have.
    #
    # @param [TCPSocket, nil] socket The socket the command was sent on
    # @param [Boolean] init Whether to replay the tube state
    # @param [Numeric] tries The maximum number of connect attempts
    # @param [Numeric, Tuber::Backoff] retry_interval The time to wait between
    #   connect attempts
    # @param [Exception, nil] spent_by What the socket failed with, when that
    #   spends the try it was connected with: the rest are left, after a wait.
    #   The wait holds the mutex, as the ones between connects do, so that no
    #   other thread sends a command on the dead socket meanwhile.
    # @return [Integer, nil] As #_connect returns, or nil when another thread
    #   had already replaced it
    # @raise [Tuber::NotConnected] Every connect attempt failed
    def _replace_socket(socket, init:, tries:, retry_interval:, spent_by: nil)
      @mutex.synchronize do
        return unless @connection.nil? || @connection.equal?(socket)

        if @connection.nil? && socket && socket.equal?(@given_up_on) && !retry_interval.is_a?(Backoff)
          return _reconnect(tries: 1, retry_interval: retry_interval, init: init)
        end

        _drop_socket
        begin
          if spent_by
            tries -= 1
            _raise_not_connected!(spent_by) unless tries > 0 && _wait_to_retry(retry_interval)
          end
          _reconnect(tries: tries, retry_interval: retry_interval, init: init)
        rescue NotConnected
          @given_up_on = socket
          raise
        end
      end
    end

    # Seconds on a clock that only goes forward.
    def _now
      Process.clock_gettime(Process::CLOCK_MONOTONIC)
    end

    # Drops the current socket, connects again, and replays the tube state
    # onto the new socket. Callers hold the mutex.
    #
    # @param [Integer] tries The maximum number of attempts to reconnect
    # @param [Numeric] retry_interval The time to wait before the next attempt
    # @param [Boolean] init Whether to replay the tube state
    # @return [Integer] As #_connect returns
    # @raise [Tuber::NotConnected] Every attempt failed
    # @raise [Tuber::UnexpectedResponse] The server refused part of the tube
    #   state (see #_initialize_tubes)
    def _reconnect(tries: MAX_RETRIES, retry_interval: DEFAULT_RETRY_INTERVAL, init: true)
      _drop_socket
      _connect(tries: tries, retry_interval: retry_interval, init: init)
    end

    # Closes the socket, if there is one. Unlike #close, the connection
    # isn't marked closed, so the next command reconnects.
    def _drop_socket
      socket = @connection
      @connection = nil
      return unless socket

      begin
        socket.close
      rescue StandardError
        # A socket whose peer has already vanished can fail to close
        # cleanly. It is gone either way, and #reconnect! must not raise
        # on the way to replacing it.
      end
    end

    # Connects, and with +init+ replays the tube state, retrying while the
    # server is refusing or unreachable. Any other failure, such as
    # Errno::EADDRNOTAVAIL with the local ports used up, isn't retried but
    # raises NotConnected all the same, as a failed Connection.new does: a
    # reconnect before a command must not let a raw Errno out to a caller
    # rescuing Tuber::NotConnected.
    #
    # An attempt isn't over until the tube state is back. Something can take
    # the connect for a server that isn't there yet, as a Docker port forward
    # does while its container restarts, and the socket then drops on the
    # first command of the replay. That is a failed attempt like a refused
    # connect, and the next one replays it all again. A replay the server
    # refuses isn't tried again: it's up, and would refuse it every time. Nor
    # is one it doesn't answer: it's up but hung, and each try would hold the
    # mutex for as long as a read may block.
    #
    # A connection closed with #close stays closed, even when that happens in
    # another thread while this waits between attempts or connects: it stops
    # trying, and drops a socket it got. A command that found its socket dead
    # during a shutdown would otherwise reconnect and be sent again.
    #
    # @param [Numeric] tries The maximum number of connect attempts,
    #   Float::INFINITY to leave it to a Backoff
    # @param [Numeric, Tuber::Backoff, nil] retry_interval The time to wait
    #   between attempts
    # @param [Boolean] init Whether to replay the tube state
    # @return [Numeric] The tries left, counting the one that connected:
    #   +tries+ if the first did. It isn't spent unless the connection proves
    #   no good (see #_with_retry).
    # @raise [Tuber::NotConnected] Every attempt failed, naming why, or the
    #   connection was closed
    # @raise [Tuber::UnexpectedResponse] The server refused part of the tube
    #   state (see #_initialize_tubes)
    def _connect(tries: MAX_RETRIES, retry_interval: DEFAULT_RETRY_INTERVAL, init: false)
      until @closed
        begin
          began = _now if @reserves
          establish_connection
          break if @closed

          _restore_state(init)
          _end_outage
          return tries
        rescue UnexpectedResponse, NotConnected
          raise # from the replay: not to be tried again
        rescue *CONNECT_ERRORS, IOError => ex
          _drop_socket
          tries -= 1
          _note_outage(ex, began)
          _raise_not_connected!(ex) if tries <= 0 || (ex.is_a?(NotUpgraded) && ex.permanent?)
          _raise_not_connected!(ex) unless _wait_to_retry(retry_interval)
        rescue StandardError => ex
          _drop_socket
          _raise_not_connected!(ex)
        end
      end

      _drop_socket
      _raise_not_connected!
    end

    # Waits before the next connect attempt, which for a Backoff can be a while:
    # it's slept half a second at a time, so that a #close ends it.
    #
    # @param [Numeric, Tuber::Backoff, nil] interval
    # @return [Boolean] false if there's to be no next one: the Backoff's time
    #   is up
    def _wait_to_retry(interval)
      unless interval.is_a?(Backoff)
        sleep(interval || DEFAULT_RETRY_INTERVAL)
        return true
      end

      left = interval.next
      return false unless left

      while left > 0 && !@closed
        sleep([left, 0.5].min)
        left -= 0.5
      end
      true
    end

    # Records a connect that failed, for a connection that reserves jobs: the
    # rest have raised, so whoever uses them knows. It's logged once an outage,
    # and on_outage is told once it has gone on for outage_after. Callers hold
    # the mutex.
    #
    # @param [Exception] error
    # @param [Float] began When the connect was begun
    def _note_outage(error, began)
      return unless @reserves

      first = @outage.nil?
      @outage ||= Outage.new(_server_name, began)
      @outage.failed(error)
      config.log("can't reach the server at #{_server_name} (#{error.class}: #{error.message})") if first
      return if @outage.reported || @outage.seconds < config.outage_after

      @outage.reported = true
      _tell_of(@outage)
    end

    # The server has been reached. Callers hold the mutex.
    def _end_outage
      return unless @outage

      outage, @outage = @outage, nil
      outage.over!
      config.log("reached the server at #{outage.address} again after #{outage.seconds.round(1)} seconds")
      _tell_of(outage) if outage.reported
    end

    # Calls on_outage. Whatever is wrong with it, the worker still reconnects.
    def _tell_of(outage)
      config.on_outage&.call(outage)
    rescue StandardError => ex
      config.log("on_outage raised #{ex.class}: #{ex.message}")
    end

    # The host provided by the TUBER_URL environment variable (or BEANSTALKD_URL,
    # honoured for compatibility with beanstalkd tooling), if available.
    #
    # @return [String] A server host address
    # @example
    #  ENV['TUBER_URL'] = "localhost:1212"
    #   # => 'localhost:1212'
    #
    def _host_from_env
      url = ENV['TUBER_URL'] || ENV['BEANSTALKD_URL']
      url.respond_to?(:length) && url.length > 0 && url.strip
    end

    # Packs a timeout value (in seconds) into a struct timeval binary string.
    # Supports fractional seconds (e.g., 0.5 => 500000 usec).
    def _timeval_for(timeout)
      sec = timeout.to_i
      usec = ((timeout.to_f - sec) * 1_000_000).to_i
      [sec, usec].pack('l_l_')
    end

    # Raises an error to be triggered when the connection has failed.
    #
    # The underlying error is named in the message as well as kept as the
    # exception's +cause+. A log line reading only "Connection to beanstalk
    # '...' is closed!" hides whether the server refused, timed out, or never
    # resolved — which is exactly what you want to know during an outage.
    #
    # Only callers that have the error pass a cause: those inside a rescue,
    # and #_read_line, whose error is one it makes. Defaulting to +$!+ for the
    # message would be wrong: a command issued from inside someone else's
    # rescue block would name whatever they were handling.
    #
    # @param [Exception, nil] cause The error that stopped the connect
    # @raise [Tuber::NotConnected] Beanstalkd is no longer connected
    def _raise_not_connected!(cause = nil)
      message = "Connection to beanstalk '#{_server_name}' is closed!"
      message += " (#{cause.class}: #{cause.message})" if cause && !cause.is_a?(Tuber::NotConnected)
      # Given, as Ruby sets one only inside a rescue.
      raise Tuber::NotConnected, message, cause: cause if cause

      raise Tuber::NotConnected, message
    end

    # @return [String] The server's address for a message. One that couldn't be
    #   read may have a password in it, which is left out.
    def _server_name
      (@http || (@host ? "#{@host}:#{@port}" : @address.to_s.sub(%r{//.*@}, '//...@'))).to_s
    end

  end # Connection
end # Tuber
