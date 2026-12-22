# frozen_string_literal: true

class Tuber
  # Exception to stop processing jobs during a `process!` loop.
  # Simply `raise AbortProcessingError` in any job process handler to stop the processing loop.
  class AbortProcessingError < RuntimeError; end

  # Represents collection of job-related commands.
  class Jobs

    # @!attribute processors
    #   @return [Array<Proc>] returns Collection of proc to handle beanstalkd jobs
    # @!attribute client
    #   @return [Tuber] returns the client instance
    # @!attribute current_job
    #   @return [Tuber] returns the currently processing job in the process loop
    attr_reader :processors, :client, :current_job

    # Number of retries to process a job.
    MAX_RETRIES = 3

    # Delay in seconds before to make job ready again.
    RELEASE_DELAY = 1

    # Number of seconds to wait for a job before checking a different server.
    RESERVE_TIMEOUT = nil

    # Creates new jobs instance.
    #
    # @param [Tuber] client The tuber client instance.
    # @example
    #  Tuber::Jobs.new(@client)
    #
    def initialize(client)
      @client = client
    end

    # Delegates transmit to the connection object.
    #
    # @see Tuber::Connection#transmit
    def transmit(command, options={})
      # Empty **options must not be forwarded: on Ruby 2.7 it arrives as an
      # extra positional {} at the receiver.
      return client.connection.transmit(command) if options.empty?
      client.connection.transmit(command, **options)
    end

    # Peek (or find) job by id from beanstalkd.
    #
    # @param [Integer] id Job id to find
    # @return [Tuber::Job] Job matching given id
    # @example
    #   @tuber.jobs[123] # => <Tuber::Job>
    #   @tuber.jobs.find(123) # => <Tuber::Job>
    #   @tuber.jobs.peek(123) # => <Tuber::Job>
    #
    # @api public
    def find(id)
      res = transmit("peek #{id}")
      Job.new(client, res)
    rescue Tuber::NotFoundError
      nil
    end
    alias_method :peek, :find
    alias_method :[], :find

    # Deletes a job whatever its state, even one another worker has reserved
    # (Tuber 0.34.0+). It's for a job that's stuck: its worker hangs but
    # keeps touching it, or went away and left it in a session, so it won't
    # go back to its queue for hours, and other jobs wait behind its +con:+
    # and +idp:+ keys. #find(id).delete only deletes a job no one holds.
    #
    # The work isn't stopped. The worker isn't told, and finds out when it
    # next touches, deletes, releases or buries the job, which raise
    # Tuber::NotFoundError. Its +con:+ key is free at once, so another job
    # with that key can start while the worker still runs this one. To stop
    # the work, stop the worker.
    #
    # The work wasn't finished, so the job's +idp:+ key starts no cooldown,
    # and a put with that key queues a new job. The job leaves its +grp:+
    # groups, and the +aft:+ jobs waiting on one it was last in can run.
    #
    # It isn't sent again if the connection drops before the reply, as that
    # one would be NOT_FOUND for a job the first cancelled: the error is
    # raised instead.
    #
    # @param [Integer, String] id The job's id
    # @return [Boolean] true, or false if there's no such job
    # @raise [ArgumentError] +id+ isn't a job id. Nothing is sent.
    # @raise [Tuber::UnknownCommandError] beanstalkd or a Tuber before 0.34.0
    # @example
    #   @tuber.jobs.cancel(42) # => true
    #   @tuber.jobs.cancel(42) # => false, it's gone
    #
    # @api public
    def cancel(id)
      unless id.is_a?(Integer) ? id >= 0 : id.to_s.match?(/\A\d+\z/)
        raise ArgumentError, "invalid job id: #{id.inspect[0, 100]}"
      end

      transmit("cancel #{id}")
      true
    rescue Tuber::NotFoundError
      false
    end

    # Extends the ttr of every job currently reserved by this connection.
    #
    # A single heartbeat for a whole +reserve_batch+ window: the server already
    # tracks the reserved set per connection, so no ids are sent and jobs that
    # were already deleted, released, buried or lost to a ttr timeout are simply
    # absent. Each job keeps its own ttr; deadlines are extended individually.
    #
    # The returned count is how many jobs the connection *actually* still holds.
    # If it is lower than expected, jobs hit their ttr and went back to the queue
    # while the worker was busy.
    #
    # @return [Integer] Number of held jobs whose deadline was extended
    # @example
    #   @tuber.jobs.touch_all # => 10
    #
    # @api public
    def touch_all
      transmit("touch-all")[:id].to_i
    end

    # Runs the block, and meanwhile touches every job this client holds, so
    # that work can take longer than its job's ttr. The ttr can then be a few
    # minutes whatever the work is, and says only how long a worker may be
    # quiet: the jobs of one that's killed go back to their queues, and their
    # +con:+ keys are free, that soon.
    #
    # The touches come from a thread, every +every+ seconds, on this client's
    # own connection, and are one command however many jobs it holds. They end
    # with the block, whether it returns or raises. A job that's deleted,
    # released or buried meanwhile isn't touched, and one that's reserved is.
    #
    # A touch shows that the process is alive, not that the work is getting
    # anywhere, so a job that hangs would be kept for ever. After +max+ seconds
    # the touches stop, with a warning, and the ttr of each job runs out as it
    # would have. The block is left running, so one that's only slow can have
    # its job run twice.
    #
    # Give the jobs a ttr of at least three times +every+. A touch gives a job
    # its own ttr again, however long. One can be late: it waits for a command
    # the block has in progress on this client, such as a reserve, and for C
    # code that doesn't let other threads run.
    #
    # A touch that fails doesn't stop the block, or the next touch, which
    # reconnects if it has to. A job that's lost all the same has a warning
    # too, as another worker may be running it. Both go to
    # Tuber::Configuration#logger.
    #
    # @param [Numeric] every Seconds between touches
    # @param [Numeric] max Seconds to go on touching for: longer than the work
    #   should ever take
    # @return What the block returns
    # @raise [ArgumentError] +every+ or +max+ isn't a number over 0, or +max+
    #   isn't over +every+. The block isn't run.
    # @example
    #   job = @tuber.tubes.reserve
    #   @tuber.jobs.keep_alive(every: 30, max: 4 * 3600) { import(job.body) }
    #   job.delete
    #
    # @api public
    def keep_alive(every:, max:)
      [[:every, every], [:max, max]].each do |name, seconds|
        next if seconds.is_a?(Numeric) && seconds.real? && seconds.finite? && seconds > 0

        raise ArgumentError, "invalid #{name}: #{seconds.inspect}: a number of seconds over 0"
      end
      raise ArgumentError, "max (#{max}) has to be over every (#{every})" unless max > every

      stop_at = monotonic_now + max.to_f
      lock = Mutex.new
      finished = ConditionVariable.new
      done = false
      toucher = Thread.new do
        until done
          left = stop_at - monotonic_now
          break stopped_keeping(max) if left <= 0

          lock.synchronize { finished.wait(lock, [every.to_f, left].min) unless done }
          keep_held_jobs unless done
        end
      end

      yield
    ensure
      if toucher
        lock.synchronize do
          done = true
          finished.signal
        end
        # Not killed: partway through a touch, that would leave the reply on
        # the socket, to be read as the next command's. Its touches are sent
        # without the lock, so that a Timeout around the block that ends the
        # wait for one comes after +done+, and the thread still ends.
        toucher.join
      end
    end

    # Lists the jobs this connection has reserved, whatever their tubes: a job
    # that isn't there is no longer its own, most often as its ttr ran out.
    # (Tuber after 0.30.0.)
    #
    # Each has the stats Tuber::Job#reserve_stats has, with its +id+,
    # +time_reserved+ and +time_left+.
    #
    # @return [Array<Tuber::StatStruct>]
    # @raise [Tuber::UnknownCommandError] The server has no list-reserved
    # @example
    #   @tuber.jobs.list_reserved.map { |job| [job.id, job.time_left] }
    #     # => [[42, 118], [43, 5]]
    #
    # @api public
    def list_reserved
      ReplyBody.jobs(transmit('list-reserved')[:body])
    end

    # Register a processor to handle beanstalkd job on particular tube.
    #
    # @param [String] tube_name Tube name
    # @param [Hash{String=>RuntimeError}] options settings for processor
    # @param [Proc] block Process beanstalkd job
    # @option options [Integer] max_retries Number of retries to process a job
    # @option options [Array<RuntimeError>] retry_on Collection of errors to rescue and re-run processor
    #
    # @example
    #   @beanstalk.jobs.register('some-tube', :retry_on => [SomeError]) do |job|
    #     do_something(job)
    #   end
    #
    #   @beanstalk.jobs.register('other-tube') do |job|
    #     do_something_else(job)
    #   end
    #
    # @api public
    def register(tube_name, options={}, &block)
      @processors ||= {}
      max_retries = options[:max_retries] || MAX_RETRIES
      retry_on = Array(options[:retry_on])
      @processors[tube_name.to_s] = { :block => block, :retry_on => retry_on, :max_retries => max_retries }
    end

    # Sets flag to indicate that process loop should stop after current job
    def stop!
      @stop = true
    end

    # Returns whether the process loop should stop
    #
    # @return [Boolean] if true the loop should stop after current processing
    def stop?
      !!@stop
    end

    # Watch, reserve, process and delete or bury or release jobs.
    #
    # A handler may release, bury or delete its own job; the loop then leaves
    # the job as the handler left it.
    #
    # From a tuber that sends each job's stats with it (see
    # Tuber::Job#reserve_stats), the loop sends no stats-job to pick a job's
    # handler, or to release or bury it. From beanstalkd or an older tuber,
    # each of those costs one.
    #
    # A job the loop buries has the class of the error that did it as its
    # reason (see Tuber::Job#bury), in its +stats.bury_reason+.
    #
    # @param [Hash{String => Integer}] options Settings for processing
    # @option options [Integer] release_delay Delay in seconds before to make job ready again
    # @option options [Integer] reserve_timeout Number of seconds to wait for a job before checking a different server
    #
    # @api public
    def process!(options={})
      release_delay = options.delete(:release_delay) || RELEASE_DELAY
      reserve_timeout = options.delete(:reserve_timeout) || RESERVE_TIMEOUT
      client.tubes.watch!(*processors.keys)
      failure = nil # the first error since @current_job was reserved
      while !stop? do
        begin
          @current_job = client.tubes.reserve(reserve_timeout)
          failure = nil
          processor = processors[@current_job.tube]
          begin
            Tuber.with_current_job(@current_job) { processor[:block].call(@current_job) }
            # Deleting a job the handler released, buried or deleted would
            # undo what it did.
            @current_job.delete unless @current_job.settled?
          rescue *processor[:retry_on] => e
            failure = e
            # A job the handler settled before raising is left as it left it.
            # One still held has its count of releases in the stats it was
            # reserved with, if the server sent them: only the holder can
            # release it. Its pri is left to Job#release, which asks for it
            # if a duplicate put may have raised it; from stats-job, it's
            # the pri now.
            unless @current_job.settled?
              held = @current_job.reserve_stats
              if held && !held.releases.nil?
                releases, options = releases_since_kick(held), {}
              else
                stats = @current_job.stats
                releases, options = releases_since_kick(stats), { :pri => stats.pri }
              end
              if releases < processor[:max_retries]
                @current_job.release(options.merge(:delay => release_delay))
              end
            end
          end
        rescue AbortProcessingError => e
          failure ||= e
          break
        rescue Tuber::JobNotReserved, Tuber::NotFoundError, Tuber::TimedOutError => e
          failure ||= e
          # The while checks stop? before the next reserve; a retry wouldn't.
          retry unless stop?
        rescue StandardError => e # handles unspecified errors
          failure ||= e
          # Burying a job the handler settled would raise, out of the loop.
          @current_job.bury(:reason => failure) if @current_job && !@current_job.settled?
        rescue Exception => e # NotImplementedError or Interrupt, say: it ends the loop
          failure ||= e
          raise
        ensure # bury if still reserved; a job settled above needs no asking
          if @current_job && !@current_job.settled? && @current_job.exists? && @current_job.reserved?
            @current_job.bury(:reason => failure)
          end
          @current_job = nil
        end
      end
    end # process!

    private

    # How many times a job has been released since it was last kicked, from
    # Tuber 0.34.0, so that a job kicked once its bug is fixed has all its
    # retries again. From beanstalkd or an older Tuber, all its releases.
    def releases_since_kick(stats)
      stats.releases_since_kick || stats.releases
    end

    # One touch of #keep_alive's. A lost connection may be back by the next.
    def keep_held_jobs
      lost = client.connection.touch_held
      return if lost.empty?

      log_warning("keep_alive lost #{lost.size == 1 ? 'job' : 'jobs'} #{lost.join(', ')}, so another worker may " \
                  'run it too: its ttr ran out between touches, or the connection dropped. Or it was cancelled')
    rescue StandardError
      nil
    end

    def stopped_keeping(max)
      log_warning("keep_alive stopped after its max of #{max} seconds, with the block still running. " \
                  "Its jobs go back to their queues when their ttr runs out")
    end

    def log_warning(message)
      Tuber.configuration.log(message)
    end

    def monotonic_now
      Process.clock_gettime(Process::CLOCK_MONOTONIC)
    end
  end # Jobs
end # Tuber
