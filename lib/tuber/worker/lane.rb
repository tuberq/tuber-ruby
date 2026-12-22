# frozen_string_literal: true

class Tuber
  class Worker
    # What some of a worker's threads have in common: the tubes they take jobs
    # from, and what they do with them. See Tuber::Worker#lane for its options.
    #
    # @api private
    class Lane
      # Seconds a job is touched for, at most.
      KEEP_ALIVE = 4 * 3600

      # Seconds a reserve waits for a job, and so the longest that a thread
      # with nothing to do takes to notice it should stop.
      RESERVE_TIMEOUT = 2

      # Seconds between touches, for a job whose ttr allows it.
      TOUCH_EVERY = 30

      # Seconds before a job is first tried again, and at most.
      RETRY_DELAY = 5
      MAX_RETRY_DELAY = 300

      attr_reader :threads, :batch, :keep_alive

      def initialize(tubes:, threads:, batch:, retries:, keep_alive:, handler:)
        raise ArgumentError, 'a lane needs a block, to give its jobs to' unless handler

        check(:threads, threads) { |n| n.is_a?(Integer) && n > 0 }
        check(:batch, batch) { |n| n.nil? || (n.is_a?(Integer) && n > 0) }
        check(:retries, retries) { |n| n.is_a?(Integer) && n >= 0 }
        check(:keep_alive, keep_alive) { |n| n.is_a?(Numeric) && n > 0 }
        @threads = threads
        @batch = batch
        @retries = retries
        @keep_alive = keep_alive
        @handler = handler
        @weights = weights(tubes)
      end

      # @param [Array<Tuber::Job>] jobs One, unless the lane has batches
      def call(jobs)
        return @handler.call(jobs) if @batch

        Tuber.with_current_job(jobs.first) { @handler.call(jobs.first) }
      end

      # Watches the lane's tubes, and no other. The client does it again by
      # itself when it reconnects.
      def watch(client)
        weighted = weighted?(client)
        @weights.each do |tube, weight|
          weighted ? client.tubes.watch(tube, weight: weight) : client.tubes.watch(tube)
        end
        client.tubes.ignore('default') unless @weights.key?('default')
      end

      # @return [Array<Tuber::Job>] Empty if none came in time
      # @raise As a reserve does, but for that
      def reserve(client)
        return client.tubes.reserve_batch(@batch, RESERVE_TIMEOUT) if @batch

        [client.tubes.reserve(RESERVE_TIMEOUT)]
      rescue TimedOutError
        []
      end

      # Seconds between touches of jobs whose shortest ttr is +ttr+: a third of
      # it, if that's less than usual, so that one can fail or be late.
      def touch_every(ttr)
        [TOUCH_EVERY, ttr / 3.0, @keep_alive / 2.0].min
      end

      # @return [Integer, nil] Seconds until the job should be tried again, nil
      #   if it's had its tries
      def retry_delay(job)
        return if @retries.zero?

        tried = tries(job)
        return if tried >= @retries

        # Spread out, so that jobs which failed together don't all come back
        # together, to whatever they failed on.
        delay = [RETRY_DELAY * (2**[tried, 10].min), MAX_RETRY_DELAY].min
        (delay * (0.75 + (rand * 0.5))).round
      end

      private

      # How often the job has been released since it was last kicked, or ever,
      # from a server that doesn't count that (see Tuber::Jobs#process!).
      def tries(job)
        stats = job.reserve_stats
        stats = job.stats if stats.nil? || stats.releases.nil?
        stats.releases_since_kick || stats.releases
      end

      def weights(tubes)
        weights = tubes.is_a?(Hash) ? tubes : Array(tubes).to_h { |tube| [tube, nil] }
        raise ArgumentError, 'a lane needs a tube' if weights.empty?

        weights.each_value do |weight|
          check(:weight, weight) { |n| n.nil? || (n.is_a?(Integer) && n > 0) }
        end
        weights.transform_keys { |tube| Tube.tube_name(tube) }
      end

      # Turns weights on, for a lane with any.
      def weighted?(client)
        return false if @weights.size < 2 || @weights.each_value.all?(&:nil?)

        client.tubes.reserve_mode('weighted-fair')
        true
      rescue UnknownCommandError, BadFormatError
        Tuber.configuration.log("the server has no weighted-fair mode, so the weights of #{@weights.keys.join(', ')} are ignored")
        false
      end

      def check(name, value)
        raise ArgumentError, "invalid #{name}: #{value.inspect}" unless yield(value)
      end
    end
  end
end
