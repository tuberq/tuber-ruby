# frozen_string_literal: true

require 'tuber/worker/lane'
require 'tuber/worker/runner'

class Tuber
  # Runs jobs on several threads until it's told to stop.
  #
  # Its threads are in lanes, each with the tubes it takes jobs from and a block
  # that's given them: one at a time, or a batch together.
  #
  # - A job whose block returns is deleted, and one whose block raises is
  #   buried, or released to try again in a lane with +retries+. A job the block
  #   deleted, released or buried itself is left as it is.
  # - A job can take longer than its ttr, as Tuber::Jobs#keep_alive touches it.
  # - It waits for a server that's away, from the start or later.
  # - Told to stop, it lets the jobs it's running finish, up to a limit, and
  #   gives back those that don't.
  # - A thread that dies stops the worker, and #run raises what it died of. One
  #   that went on with fewer threads, or none, would look healthy.
  #
  # @example
  #   worker = Tuber::Worker.new
  #   worker.lane(tubes: { "critical" => 6, "default" => 2 }, threads: 4) do |job|
  #     import(job.body)
  #   end
  #   worker.lane(tubes: "search-updates", batch: 1000, retries: 5) do |jobs|
  #     search.push(jobs.map(&:body))
  #   end
  #   worker.on_connect { |client| client.cons.default("shopify", limit: 4) }
  #   worker.on_error { |error, job| ErrorTracker.notify(error) }
  #   worker.run # until TERM or INT
  #
  class Worker
    # Why #run raised, when a thread ended without an error: a job ended it with
    # Thread.exit, say.
    class ThreadLost < RuntimeError; end

    # Seconds that running jobs have to finish once it's told to stop. Docker
    # kills a container 10 seconds after asking it to stop.
    SHUTDOWN_TIMEOUT = 8

    # Seconds that jobs which didn't finish have to be given back, after that.
    GIVE_BACK_TIMEOUT = 1

    # @param [String, nil] address As for Tuber.new
    # @param [String, Boolean, nil] session As for Tuber.new. With a name, such
    #   as "worker-1", each thread's client has its own, "worker-1-1" and on,
    #   and a worker that was killed and started again gives its old jobs back at
    #   once. Only one worker at a time may use a name.
    # @param [Numeric] shutdown_timeout Seconds that running jobs have to finish
    #   once it's told to stop
    def initialize(address = nil, session: nil, shutdown_timeout: SHUTDOWN_TIMEOUT)
      unless shutdown_timeout.is_a?(Numeric) && shutdown_timeout >= 0
        raise ArgumentError, "invalid shutdown_timeout: #{shutdown_timeout.inspect}"
      end

      @address = address
      @session = session
      @shutdown_timeout = shutdown_timeout
      @lanes = []
      @runners = nil
      @on_connect = nil
      @on_error = nil
      @stopping = false
      # A Queue and not a condition variable, as #stop! is called from a trap.
      @events = Queue.new
    end

    # Adds threads that take jobs from +tubes+ and give them to the block.
    #
    # @param [String, Array<String>, Hash{String => Integer}] tubes The tubes.
    #   A Hash gives each a weight, which is its share of the threads' time
    #   (tuber's weighted-fair mode). Otherwise the most urgent job in any of
    #   them comes first. beanstalkd has no weights, so they're ignored there.
    # @param [Integer] threads How many
    # @param [Integer, nil] batch The most jobs to give the block at once, as an
    #   Array. It gets those that are ready, and doesn't wait for more. Tuber
    #   only. nil gives it one job, not in an Array.
    # @param [Integer] retries How often to try a job again when the block
    #   raises, since it was last kicked. It's released each time, with a delay
    #   that starts at about 5 seconds and doubles, up to 5 minutes. Then it's
    #   buried.
    # @param [Numeric] keep_alive Seconds to go on touching a job for, so that
    #   its ttr doesn't run out: longer than one should ever take (see
    #   Tuber::Jobs#keep_alive)
    # @yield [job] The job, or an Array of them with +batch+
    # @return [Tuber::Worker] self
    # @raise [ArgumentError, Tuber::InvalidTubeName] An option is wrong
    def lane(tubes:, threads: 1, batch: nil, retries: 0, keep_alive: Lane::KEEP_ALIVE, &handler)
      raise ArgumentError, "a lane can't be added once the worker has run" if @runners

      @lanes << Lane.new(tubes: tubes, threads: threads, batch: batch, retries: retries,
                         keep_alive: keep_alive, handler: handler)
      self
    end

    # Sets what each thread does with its own client before it takes a job, such
    # as giving `con:` and `rate:` keys their limits. It's called in that
    # thread, so at the same time as in others, once the lane's tubes are
    # watched.
    #
    # It isn't called again when the client reconnects. The client puts back
    # what it was given by itself: Tuber::Cons#default and Tuber::Rates#default,
    # watched tubes and the reserve mode.
    #
    # An error it raises stops the worker, and #run raises it. Only
    # Tuber::NotConnected doesn't: the server is waited for, and it's called
    # again with a new client.
    #
    # @example
    #   worker.on_connect do |client|
    #     client.cons.default("shopify", limit: 4)
    #     client.rates.default("shopify", interval: 500)
    #   end
    #
    # @yield [client] The thread's Tuber
    # @return [Tuber::Worker] self
    def on_connect(&block)
      @on_connect = block
      self
    end

    # Sets what's told of each error a lane's block raises, for an error
    # tracker. It's logged either way, to Tuber::Configuration#logger. It's
    # called in the thread that ran the job, before the job is buried or
    # released. An error of its own is logged.
    #
    # @yield [error, job] What was raised, and what the block was given: a job,
    #   or an Array of them in a lane with +batch+
    # @return [Tuber::Worker] self
    def on_error(&block)
      @on_error = block
      self
    end

    # Runs until #stop! is called, or the process is sent TERM or INT. It
    # returns once every thread has stopped. A worker runs once.
    #
    # @raise [Exception] What a thread died of, or #on_connect's block raised.
    #   Not a job's error, unless it's one that no code should rescue, such as
    #   NoMemoryError.
    # @raise [Tuber::NotConnected] The address isn't a Tuber's or a
    #   beanstalkd's. A server that's away is waited for.
    def run
      raise ArgumentError, 'the worker has no lanes' if @lanes.empty?
      raise ArgumentError, 'a worker runs once' if @runners

      @runners = make_runners
      with_signals do
        begin
          @runners.each(&:start)
          @events.pop
        ensure
          stop!
          finish
        end
      end
      lost = @runners.find(&:lost?)
      raise lost.error || ThreadLost.new('a worker thread ended by itself') if lost
    end

    # Tells the worker to stop, and returns at once. It takes no more jobs, and
    # those running have +shutdown_timeout+ seconds to finish. It can be called
    # from a job, another thread or a signal handler.
    def stop!
      @stopping = true
      @events << :stop
      nil
    end

    # @return [Boolean] Whether it's been told to stop. A job that takes long
    #   can look, and finish early.
    def stopping?
      @stopping
    end

    # A thread's client is ready, but for what the app does with it.
    #
    # @api private
    def connected(client)
      @on_connect.call(client) if @on_connect
    end

    # A thread has ended.
    #
    # @api private
    def ended
      @events << :ended
    end

    # Reports what a lane's block raised.
    #
    # @api private
    def failed(error, given)
      what = given.is_a?(Array) ? "a batch of #{given.size}" : "job #{given.id}"
      where = " at #{error.backtrace.first}" if error.backtrace
      Tuber.configuration.log("#{what} failed: #{Worker.describe(error)}#{where}")
      @on_error.call(error, given) if @on_error
    rescue StandardError => e
      Tuber.configuration.log("the worker's on_error raised #{Worker.describe(e)}")
    end

    # An error on one line, for a log.
    #
    # @api private
    def self.describe(error)
      "#{error.class}: #{error.message.to_s.lines.first.to_s.strip[0, 300]}"
    end

    private

    def make_runners
      lanes = @lanes.flat_map { |lane| [lane] * lane.threads }
      lanes.each.with_index(1).map do |lane, number|
        session = @session.is_a?(String) || @session.is_a?(Symbol) ? "#{@session}-#{number}" : @session
        Runner.new(self, lane, number, address: @address, session: session)
      end
    end

    # Waits for the running jobs, then gives back what's left. The threads are
    # ended only after that, so that their clients are still there to do it.
    def finish
      deadline = now + @shutdown_timeout
      @runners.each { |runner| runner.join(deadline - now) }
      left = @runners.select(&:alive?)
      return if left.empty?

      # Each on a thread, as one can wait for a client that's waiting for the
      # server. #cut_off ends that, and nothing is left running after it.
      giving = left.map { |runner| Thread.new { runner.give_back } }
      join_all(giving)
      left.each(&:cut_off)
      join_all(giving + left)
    end

    # Waits GIVE_BACK_TIMEOUT for all of +threads+.
    def join_all(threads)
      deadline = now + GIVE_BACK_TIMEOUT
      threads.each { |thread| thread.join([deadline - now, 0].max) }
    end

    def with_signals
      previous = %w[TERM INT].map { |name| [name, Signal.trap(name) { stop! }] }
      yield
    ensure
      previous.each { |name, handler| Signal.trap(name, handler || 'DEFAULT') } if previous
    end

    def now
      Process.clock_gettime(Process::CLOCK_MONOTONIC)
    end
  end
end
