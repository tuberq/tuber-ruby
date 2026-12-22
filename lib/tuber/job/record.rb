# frozen_string_literal: true

class Tuber
  # Represents job related commands.
  class Job

    # @!attribute id
    #   @return [Integer] id for the job.
    # @!attribute body
    #   @return [String] the job's body.
    # @!attribute reserved
    #   @return [Boolean] whether the job has been reserved.
    # @!attribute client
    #   @return [Tuber] returns the client instance
    attr_reader :id, :body, :reserved, :client

    # The job's stats as the server sent them with the job when it was
    # reserved: stats-job's fields, but taken as it was reserved, so +age+
    # doesn't change, and without +state+, +time-left+ or +file+. Tuber
    # 0.20.0 and later sends them once the connection has asked, which it
    # does before its first reserve. Use #stats for the job's stats now.
    #
    # Its +time_ready+, from Tuber 0.25.0, is how many seconds the job was
    # ready before it was reserved. In #stats that's 0 for a reserved job.
    #
    # #tube and #ttr return them, since a job keeps both for life, and while
    # this object holds the job #release and #bury take their defaults from
    # them, since only the holder can change a job's pri or delay. None of
    # those then asks the server. A field the server left out is asked for
    # with stats-job, as before.
    #
    # @return [Tuber::StatStruct, nil] nil for a job that wasn't reserved, or
    #   was reserved from beanstalkd or a tuber without reserve-meta
    # @example
    #   job = @tuber.tubes.reserve
    #   job.reserve_stats.releases # => 2
    #   job.reserve_stats.time_ready # => 4, the seconds it was ready
    #   job.reserve_stats.group    # => "import", nil if put without one
    #
    # @api public
    attr_reader :reserve_stats

    # Initializes a new job object.
    #
    # @param [Hash{Symbol => String,Number}] res Result from beanstalkd response
    #
    def initialize(client, res)
      @client     = client
      @id         = res[:id]
      @body       = res[:body]
      @reserved   = res[:status] == 'RESERVED'
      @reserve_stats = StatStruct.from_hash(res[:reserve_stats])
      if @reserve_stats
        # A job keeps its tube and ttr for life.
        @tube = @reserve_stats.tube
        @ttr = @reserve_stats.ttr
      end
    end

    # What tuber takes as a reason for a bury (parse_reason in its
    # src/protocol.rs): what a key can hold (see Tuber::Tube::KEY) and colons,
    # though not one at the end.
    REASON = %r{\A(?!-)[A-Za-z0-9\-+/;.$_():]*[A-Za-z0-9\-+/;.$_()]\z}

    # Longest reason tuber takes, in bytes.
    MAX_REASON_BYTES = 200

    # Sends command to bury a reserved job.
    #
    # A +:reason+ says why, to see which of a tube's buried jobs failed the
    # same way: the job's +stats.bury_reason+ has it until the job is kicked.
    # It's a name, not a message. beanstalkd, and Tuber up to 0.30.0, refuse
    # one and leave the job reserved, so it's then buried without it, which
    # costs a round trip more.
    #
    # @param [Hash{Symbol => Integer, String, Exception}] options Settings to bury job
    # @option options [Integer] pri Assign new priority to job
    # @option options [Exception, String, Class] reason Why, as one word, or
    #   an exception for the name of its class
    # @return [Hash{Symbol => String,Number}] Beanstalkd response for the command.
    # @raise [ArgumentError] A reason tuber would refuse, such as a message.
    #   Nothing is sent, so the job is still reserved.
    #
    # @example
    #   @job.bury({:pri => 100})
    #     # => {:status=>"BURIED", :body=>nil}
    #
    #   rescue Net::ReadTimeout => e
    #     job.bury(:reason => e)
    #     job.stats.bury_reason # => "Net::ReadTimeout"
    #
    # @api public
    def bury(options={})
      reason = self.class.reason(options[:reason]) if options[:reason]
      pri = options.fetch(:pri) { held_stats(:pri).pri }
      command = "bury #{id} #{pri}"
      return settle(command) unless reason

      begin
        settle("#{command} reason=#{reason}")
      rescue BadFormatError
        settle(command)
      end
    end

    # A bury's reason, checked against REASON and MAX_REASON_BYTES, or made
    # to fit them if it's an exception's: one can come from anywhere, and a
    # job that failed has to be buried whatever its class is called. An
    # exception of a class with no name of its own gets its superclass's.
    #
    # @param [Exception, #to_s] value
    # @return [String]
    # @raise [ArgumentError] It isn't a reason tuber would take
    # @api private
    def self.reason(value)
      if value.is_a?(Exception)
        # An unnamed class has nil, and one in an unnamed module "#<Module:0x...>::Name".
        # Not a module's name: did_you_mean prepends one to KeyError.
        classes = value.class.ancestors.grep(Class)
        name = classes.map { |c| c.name.to_s }.find { |n| n.match?(/\A[[:upper:]]/) }
        return name.gsub(/[^A-Za-z0-9_:]/, '_')[0, MAX_REASON_BYTES].sub(/:+\z/, '')
      end

      text = value.to_s
      return text if text.bytesize <= MAX_REASON_BYTES && text.match?(REASON)

      raise ArgumentError, "invalid reason: #{value.inspect[0, 100]}: a name, not a message: up to " \
                           "#{MAX_REASON_BYTES} bytes of letters, digits and - + / ; . $ _ ( ) :, " \
                           "not starting with - or ending in :"
    end

    # Sends command to release a job back to ready state.
    #
    # @param [Hash{String => Integer}] options Settings to release job
    # @option options [Integer] pri Assign new priority to job
    # @option options [Integer] delay Assign new delay to job
    # @return [Hash{Symbol => String,Number}] Beanstalkd response for the command.
    # @raise [Tuber::BuriedError] beanstalkd couldn't queue the job, for want
    #   of memory above all, and buried it: it runs again only once it's
    #   kicked. This object no longer holds it. Tuber never does this.
    # @example
    #   @tuber.jobs.find(123).release(:pri => 10, :delay => 5)
    #     # => {:status=>"RELEASED", :body=>nil}
    #
    # @api public
    def release(options={})
      # The defaults cost a stats-job round trip: one, and only when needed,
      # and none when the job came with its stats and they can't have
      # changed (see #held_stats).
      missing = [:pri, :delay].reject { |name| options.key?(name) }
      unless missing.empty?
        current = held_stats(*missing)
        options = missing.to_h { |name| [name, current[name]] }.merge(options)
      end
      settle("release #{id} #{options[:pri]} #{options[:delay]}")
    end

    # Sends command to touch job which extends the ttr.
    #
    # @return [Hash{Symbol => String,Number}] Beanstalkd response for the command.
    # @example
    #   @tuber.jobs.find(123).touch
    #     # => {:status=>"TOUCHED", :body=>nil}
    #
    # @api public
    def touch
      with_reserved("touch #{id}")
    end

    # Sends command to delete a job.
    #
    # @return [Hash{Symbol => String,Number}] Beanstalkd response for the command.
    # @example
    #   @tuber.jobs.find(123).delete
    #     # => {:status=>"DELETED", :body=>nil}
    #
    # @api public
    def delete
      transmit("delete #{id}") do
        @reserved = false
        @settled = true
      end
    end

    # Sends command to kick a buried job.
    #
    # @return [Hash{Symbol => String,Number}] Beanstalkd response for the command.
    # @example
    #   @tuber.jobs.find(123).kick
    #     # => {:status=>"KICKED", :body=>nil}
    #
    # @api public
    def kick
      transmit("kick-job #{id}")
    end

    # Sends command to get stats about job.
    #
    # @return [Tuber::StatStruct] struct filled with relevant job stats
    # @example
    #   @tuber.jobs.find(123).stats
    #   @job.stats.tube # => "some-tube"
    #
    # @api public
    def stats
      res = transmit("stats-job #{id}")
      StatStruct.from_hash(res[:body])
    end

    # Check if job is currently in a reserved state.
    #
    # @return [Boolean] Returns true if the job is in a reserved state
    # @example
    #   @tuber.jobs.find(123).reserved?
    #
    # @api public
    def reserved?
      @reserved || self.stats.state == "reserved"
    end

    # Check if this object has deleted, released or buried the job.
    #
    # Known locally, without asking the server. False doesn't mean the job is
    # still reserved: it may have been settled elsewhere, or lost to its ttr.
    #
    # @return [Boolean] Returns true once delete, release or bury has succeeded
    # @example
    #   job.delete
    #   job.settled? # => true
    #
    # @api public
    def settled?
      !!@settled
    end

    # Check if the job still exists.
    #
    # @return [Boolean] Returns true if the job still exists
    # @example
    #   @tuber.jobs.find(123).exists?
    #
    # @api public
    def exists?
      !self.stats.nil?
    rescue Tuber::NotFoundError
      false
    end

    # Returns the name of the tube this job is in
    #
    # @return [String] The name of the tube for this job
    # @example
    #   @tuber.jobs.find(123).tube
    #     # => "some-tube"
    #
    # @api public
    def tube
      @tube ||= self.stats.tube
    end

    # Returns the ttr of this job
    #
    # @return [Integer] The ttr of this job
    # @example
    #   @tuber.jobs.find(123).ttr
    #     # => 123
    #
    # @api public
    def ttr
      @ttr ||= self.stats.ttr
    end

    # Returns the pri of this job
    #
    # @return [Integer] The pri of this job
    # @example
    #   @tuber.jobs.find(123).pri
    #     # => 1
    #
    def pri
      self.stats.pri
    end

    # Returns the delay of this job
    #
    # @return [Integer] The delay of this job
    # @example
    #   @tuber.jobs.find(123).delay
    #     # => 5
    #
    def delay
      self.stats.delay
    end

    # Returns string representation of job
    #
    # @return [String] string representation
    # @example
    #   @tuber.jobs.find(123).to_s
    #   @tuber.jobs.find(123).inspect
    #
    def to_s
      "#<Tuber::Job id=#{id} body=#{body.inspect}>"
    end
    alias :inspect :to_s

    protected

    # Transmit command to beanstalkd instance and fetch response.
    #
    # @param [String] cmd Beanstalkd command to send.
    # @return [Hash{Symbol => String,Number}] Beanstalkd response for the command.
    # @example
    #  transmit('stats')
    #  transmit('stats') { 'success' }
    #
    def transmit(cmd, &block)
      res = client.connection.transmit(cmd)
      yield if block_given?
      res
    end

    # Transmits a command which requires the job to be reserved.
    #
    # @param [String] cmd Beanstalkd command to send.
    # @return [Hash{Symbol => String,Number}] Beanstalkd response for the command.
    # @raise [Tuber::JobNotReserved] Command cannot execute since job is not reserved.
    # @example
    #   with_reserved("bury 26") { @reserved = false }
    #
    def with_reserved(cmd, &block)
      raise JobNotReserved unless reserved?
      transmit(cmd, &block)
    end

    # Transmits a release or bury, after which this object no longer holds
    # the job.
    #
    # @param [String] cmd Beanstalkd command to send.
    # @return [Hash{Symbol => String,Number}] Beanstalkd response for the command.
    # @raise [Tuber::JobNotReserved] Command cannot execute since job is not reserved.
    # @raise [Tuber::BuriedError] A release buried the job. This object no
    #   longer holds it then either.
    def settle(cmd)
      with_reserved(cmd) { settled! }
    rescue BuriedError
      settled!
      raise
    end

    # Notes that this object no longer holds the job, having released or
    # buried it.
    def settled!
      @reserved = false
      @settled = true
    end

    # The job's stats for a release or bury of it: those it was reserved
    # with while this object holds it, when they have every one of +names+
    # and nothing but the holder can have changed them. Otherwise a
    # stats-job round trip.
    #
    # Only the holder can change a held job's delay. Its pri can also be
    # raised by a put with the same idp: key, which tuber answers as a
    # duplicate, raising the job's pri to the put's if that's more urgent,
    # reserved or not. So a job with an idempotency key asks for its pri,
    # and a release or bury that defaults it keeps the raise rather than
    # undoing it.
    #
    # A holder whose ttr ran out may get values another worker has since
    # changed, but its release or bury fails anyway: the job isn't its own.
    #
    # @param [Array<Symbol>] names The stats the command needs
    # @return [Tuber::StatStruct]
    def held_stats(*names)
      held = @reserved && @reserve_stats
      return stats unless held && names.all? { |name| !held[name].nil? }
      return stats if names.include?(:pri) && held[:idempotency_key]

      held
    end

  end # Job
end # Tuber
