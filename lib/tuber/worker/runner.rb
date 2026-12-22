# frozen_string_literal: true

class Tuber
  class Worker
    # One of a worker's threads: its client, and the jobs it has.
    #
    # @api private
    class Runner
      # What a command raises when the server can't be reached.
      CONNECTION_ERRORS = [NotConnected, IOError, SystemCallError].freeze

      # What settling a job raises when it can't be. The job is no longer this
      # client's, or the server can't be told.
      SETTLE_ERRORS = [UnexpectedResponse, JobNotReserved, *CONNECTION_ERRORS].freeze

      # Longest wait, in seconds, between tries at what the server refuses.
      MAX_PAUSE = 10

      # @return [Exception, nil] What the thread died of
      attr_reader :error

      def initialize(worker, lane, number, address:, session:)
        @worker = worker
        @lane = lane
        @number = number
        @address = address
        @session = session
        @jobs = []
        @troubles = 0
        @finished = false
      end

      def start
        @thread = Thread.new { live }
        @thread.name = "tuber-#{@number}"
      end

      def join(seconds)
        @thread.join([seconds, 0].max) if @thread
      end

      def alive?
        !@thread.nil? && @thread.alive?
      end

      # @return [Boolean] Whether the thread ended without being told to
      def lost?
        !@thread.nil? && !@thread.alive? && !@finished
      end

      # Releases the jobs the thread has, for another worker to run now. It's
      # called from another thread, when the block didn't finish in time.
      def give_back(jobs = @jobs)
        given = settle(jobs, 'give back') { |job| job.release(delay: 0) }
        log("stopping: gave back #{count(given)} unfinished") if given > 0
      end

      # Ends the thread, whatever it's doing. Closing its client first ends a
      # wait for the server, and gives back any jobs it still has.
      def cut_off
        @finished = true
        @client.close if @client
        @thread.kill
      end

      private

      def live
        work
        @finished = true
      rescue Exception => e # rubocop:disable Lint/RescueException -- Worker#run raises it
        @error = e
      ensure
        @client.close if @client
        @worker.ended
      end

      def work
        connect
        until @worker.stopping?
          jobs = reserve
          next if jobs.empty?

          @worker.stopping? ? give_back(jobs) : work_on(jobs)
        end
      end

      # Makes the thread's client, however long the server is away, unless told
      # to stop first.
      #
      # @raise [Tuber::NotConnected] It's there, and isn't a queue
      # @raise What Tuber::Worker#on_connect's block raised
      def connect
        until @worker.stopping?
          error = try_to_connect
          return @troubles = 0 unless error

          @client.close if @client
          raise error if wrong_address?(error)

          log("waiting for the server: #{Worker.describe(error)}") if @troubles.zero?
          pause
        end
      end

      # @return [Exception, nil] Why the server couldn't be reached
      def try_to_connect
        @client = nil
        begin
          @client = Tuber.new(@address, session: @session)
          @lane.watch(@client)
        rescue *CONNECTION_ERRORS => e
          return e
        end
        # The app's own code, whose SystemCallError can be a file that isn't
        # there, which waiting won't help. A client whose server is away raises
        # NotConnected.
        @worker.connected(@client)
        nil
      rescue NotConnected => e
        e
      end

      # Whether trying again won't help: something else answers at the address.
      def wrong_address?(error)
        cause = error.cause
        cause.is_a?(NotUpgraded) ? cause.permanent? : cause.is_a?(UnexpectedResponse)
      end

      # @return [Array<Tuber::Job>] Empty if there are none, or the server is
      #   away or refuses
      def reserve
        jobs = @lane.reserve(@client)
        @troubles = 0
        jobs
      rescue DeadlineSoonError # a job that couldn't be settled is about to go back
        pause(0.1)
        []
      rescue UnexpectedResponse, *CONNECTION_ERRORS => e
        # The client logs an outage itself.
        log("can't reserve: #{Worker.describe(e)}") if @troubles.zero? && !e.is_a?(NotConnected)
        pause
        []
      end

      def work_on(jobs)
        @jobs = jobs
        @client.jobs.keep_alive(every: @lane.touch_every(ttr(jobs)), max: @lane.keep_alive) do
          error = error_of(jobs)
          error ? failed(jobs, error) : done(jobs)
        end
      ensure
        @jobs = []
      end

      # The shortest of the jobs' ttrs. It comes with a job, but beanstalkd has
      # to be asked. One second, the least there is, if it can't say.
      def ttr(jobs)
        jobs.map(&:ttr).min
      rescue *SETTLE_ERRORS
        1
      end

      # Runs the block. An error that no code should rescue, such as
      # NoMemoryError, isn't the job's: it ends the thread, and so the worker.
      #
      # @return [Exception, nil]
      def error_of(jobs)
        @lane.call(jobs)
        nil
      rescue StandardError, ScriptError, SystemStackError => e
        e
      end

      def done(jobs)
        return settle(jobs, 'delete', &:delete) if jobs.size == 1

        left = jobs.reject(&:settled?)
        return if left.empty?

        gone = @client.connection.delete_batch(left.map(&:id))[:not_found]
        log("#{count(gone)} of #{left.size} finished, but had already gone, so may have run twice") if gone > 0
      rescue *SETTLE_ERRORS => e
        couldnt('delete', left, e)
      end

      def failed(jobs, error)
        @worker.failed(error, @lane.batch ? jobs : jobs.first)
        settle(jobs, 'bury or release') do |job|
          delay = @lane.retry_delay(job)
          delay ? job.release(delay: delay) : job.bury(reason: error)
        end
      end

      # Gives the block each of +jobs+ that isn't settled, to settle it, and logs
      # those that couldn't be.
      #
      # @return [Integer] How many were
      def settle(jobs, what)
        error = nil
        left = jobs.reject(&:settled?)
        lost = left.select do |job|
          yield job
          false
        rescue *SETTLE_ERRORS => e
          error = e
        end
        couldnt(what, lost, error) if error
        left.size - lost.size
      end

      def couldnt(what, jobs, error)
        log("couldn't #{what} #{jobs.size == 1 ? "job #{jobs.first.id}" : count(jobs.size)}, " \
            "which may run again: #{Worker.describe(error)}")
      end

      # Waits before the next try, longer each time, but not once it's to stop.
      def pause(seconds = [2**@troubles, MAX_PAUSE].min)
        @troubles += 1 if seconds >= 1
        ends = now + seconds
        while (left = ends - now) > 0 && !@worker.stopping?
          sleep([left, 0.25].min)
        end
      end

      def count(number)
        "#{number} #{number == 1 ? 'job' : 'jobs'}"
      end

      def log(message)
        Tuber.configuration.log(message)
      end

      def now
        Process.clock_gettime(Process::CLOCK_MONOTONIC)
      end
    end
  end
end
